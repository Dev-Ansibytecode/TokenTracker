/* =============================================================================
   Migration : 015_create_otel_usage_table
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Stores per-series OTLP metric snapshots exported by Claude
               Code's built-in OpenTelemetry exporter, collected by
               ingestion-api's POST /v1/metrics. One row per metric series
               (SessionId, MetricName, TokenType, Model, QuerySource,
               SeriesStartUnixNano), upserted on every export rather than
               inserted, since Claude Code ships a cumulative counter
               snapshot each export interval — see ingestion-api/README.md
               for why an insert-per-snapshot model would over-count.
   Idempotent: Yes — safe to re-run.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\015_create_otel_usage_table.sql
   ============================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF DB_NAME() <> N'TokenUsageTracker'
BEGIN
    RAISERROR (N'This migration must be run against the TokenUsageTracker database.', 16, 1);
END;
GO

/* -----------------------------------------------------------------------------
   Table: dbo.ClaudeCodeOtelUsage
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ClaudeCodeOtelUsage', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ClaudeCodeOtelUsage
    (
        Id BIGINT IDENTITY(1,1) NOT NULL,

        -- OTel session.id - required; a datapoint without one is dropped
        -- by the mapper before it reaches this table.
        SessionId NVARCHAR(200) NOT NULL,

        -- 'claude_code.token.usage' or 'claude_code.cost.usage'.
        MetricName NVARCHAR(200) NOT NULL,

        -- 'input' / 'output' / 'cacheRead' / 'cacheCreation', or '' for the
        -- cost metric, which carries no token type.
        TokenType NVARCHAR(40) NOT NULL
            CONSTRAINT DF_ClaudeCodeOtelUsage_TokenType DEFAULT (N''),

        Model NVARCHAR(200) NOT NULL
            CONSTRAINT DF_ClaudeCodeOtelUsage_Model DEFAULT (N''),

        -- OTel query_source attribute: 'main' / 'subagent' / 'auxiliary'.
        QuerySource NVARCHAR(100) NOT NULL
            CONSTRAINT DF_ClaudeCodeOtelUsage_QuerySource DEFAULT (N''),

        -- Part of the series key: OTel signals a counter reset by changing
        -- this rather than the total appearing to jump backwards.
        SeriesStartUnixNano DECIMAL(20,0) NOT NULL,

        -- The cumulative counter's latest value. This row is an upsert
        -- target, not an append-only log - see the header note above.
        CumulativeValue DECIMAL(38,6) NOT NULL
            CONSTRAINT CK_ClaudeCodeOtelUsage_CumulativeValue CHECK (CumulativeValue >= 0),

        -- Attribution, datapoint attributes winning over resource attributes.
        EmailAddress NVARCHAR(320) NULL,
        OrganizationUuid NVARCHAR(200) NULL,
        UserAccountUuid NVARCHAR(200) NULL,
        MachineName NVARCHAR(255) NULL,
        TerminalType NVARCHAR(200) NULL,
        ActiveProjectName NVARCHAR(400) NULL,
        IpAddress NVARCHAR(45) NULL,

        -- Always 'otel' - distinguishes rows from this collector's other
        -- source ('browser') on dbo.ClaudeTokenUsage, even though the two
        -- tables are separate; kept for consistency with that column.
        Source NVARCHAR(40) NOT NULL
            CONSTRAINT DF_ClaudeCodeOtelUsage_Source DEFAULT (N'otel'),

        FirstSeenAt DATETIME2(3) NOT NULL
            CONSTRAINT DF_ClaudeCodeOtelUsage_FirstSeenAt DEFAULT (SYSUTCDATETIME()),
        LastSeenAt DATETIME2(3) NOT NULL
            CONSTRAINT DF_ClaudeCodeOtelUsage_LastSeenAt DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT PK_ClaudeCodeOtelUsage PRIMARY KEY CLUSTERED (Id),
        CONSTRAINT CK_ClaudeCodeOtelUsage_MetricName
            CHECK (MetricName = N'claude_code.token.usage' OR MetricName = N'claude_code.cost.usage'),
        CONSTRAINT CK_ClaudeCodeOtelUsage_TokenType
            CHECK (TokenType IN (N'input', N'output', N'cacheRead', N'cacheCreation', N''))
    );
END;
GO

-- One row per metric series; re-sending the same series updates it in place.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'UX_ClaudeCodeOtelUsage_Series'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeCodeOtelUsage'))
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX UX_ClaudeCodeOtelUsage_Series
    ON dbo.ClaudeCodeOtelUsage (SessionId, MetricName, TokenType, Model, QuerySource, SeriesStartUnixNano)
    INCLUDE (CumulativeValue);
END;
GO

-- Per-project reporting.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeCodeOtelUsage_ActiveProjectName_LastSeenAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeCodeOtelUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeCodeOtelUsage_ActiveProjectName_LastSeenAt
    ON dbo.ClaudeCodeOtelUsage (ActiveProjectName, LastSeenAt)
    INCLUDE (MetricName, TokenType, Model, CumulativeValue);
END;
GO

-- Per-developer reporting.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeCodeOtelUsage_EmailAddress_LastSeenAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeCodeOtelUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeCodeOtelUsage_EmailAddress_LastSeenAt
    ON dbo.ClaudeCodeOtelUsage (EmailAddress, LastSeenAt)
    INCLUDE (MetricName, TokenType, Model, CumulativeValue);
END;
GO

/* -----------------------------------------------------------------------------
   Step 4. Session-grain summary view.

   Pivots the per-series rows back into one row per (session, model) with the
   four token types as columns and cost alongside - the shape reports actually
   want, and close enough to dbo.ClaudeTokenUsage's column names that existing
   queries need little rewriting.

   SUM over each token type rather than MAX: a single (session, model, type)
   can legitimately hold several rows, one per QuerySource ('main',
   'subagent', 'auxiliary') and one per counter reset. Each of those rows
   already holds its own series total, so summing them is correct and MAX
   would silently discard subagent usage.
   ----------------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_ClaudeCodeOtelUsageSummary
AS
    SELECT
        u.SessionId,
        u.Model,
        u.EmailAddress,
        u.OrganizationUuid,
        u.MachineName,
        u.TerminalType,
        u.ActiveProjectName,
        u.Source,
        MIN(u.FirstSeenAt) AS FirstSeenAt,
        MAX(u.LastSeenAt)  AS LastSeenAt,
        CAST(SUM(CASE WHEN u.MetricName = N'claude_code.token.usage' AND u.TokenType = N'input'         THEN u.CumulativeValue ELSE 0 END) AS BIGINT) AS InputTokens,
        CAST(SUM(CASE WHEN u.MetricName = N'claude_code.token.usage' AND u.TokenType = N'output'        THEN u.CumulativeValue ELSE 0 END) AS BIGINT) AS OutputTokens,
        CAST(SUM(CASE WHEN u.MetricName = N'claude_code.token.usage' AND u.TokenType = N'cacheCreation' THEN u.CumulativeValue ELSE 0 END) AS BIGINT) AS CacheCreationInputTokens,
        CAST(SUM(CASE WHEN u.MetricName = N'claude_code.token.usage' AND u.TokenType = N'cacheRead'     THEN u.CumulativeValue ELSE 0 END) AS BIGINT) AS CacheReadInputTokens,
        CAST(SUM(CASE WHEN u.MetricName = N'claude_code.token.usage'                                    THEN u.CumulativeValue ELSE 0 END) AS BIGINT) AS TotalTokens,
        -- claude_code.cost.usage is already USD, and it is Anthropic's own
        -- estimate. Unlike dbo.vw_ClaudeTokenUsageWeighted this needs no
        -- dbo.RateConfig join and no hand-maintained multipliers.
        SUM(CASE WHEN u.MetricName = N'claude_code.cost.usage' THEN u.CumulativeValue ELSE 0 END) AS EstimatedCostUsd
    FROM dbo.ClaudeCodeOtelUsage u
    GROUP BY
        u.SessionId,
        u.Model,
        u.EmailAddress,
        u.OrganizationUuid,
        u.MachineName,
        u.TerminalType,
        u.ActiveProjectName,
        u.Source;
GO

-- Extend 013's read-only login to the objects this migration just created.
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'TokenTrackerReader')
BEGIN
    GRANT SELECT ON dbo.ClaudeCodeOtelUsage TO TokenTrackerReader;
    GRANT SELECT ON dbo.vw_ClaudeCodeOtelUsageSummary TO TokenTrackerReader;
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the table, view, and all data.

   DROP VIEW IF EXISTS dbo.vw_ClaudeCodeOtelUsageSummary;
   IF OBJECT_ID(N'dbo.ClaudeCodeOtelUsage', N'U') IS NOT NULL
       DROP TABLE dbo.ClaudeCodeOtelUsage;
   ============================================================================= */
