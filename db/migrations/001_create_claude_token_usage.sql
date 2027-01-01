/* =============================================================================
   Migration : 001_create_claude_token_usage
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Per-turn Claude Code token usage log for a team.
               One row is inserted by the Node.js "Stop" hook for
               every completed Claude Code turn.
   Created   : 2026-08-19
   Idempotent: Yes — safe to re-run. Rollback script at the bottom.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\001_create_claude_token_usage.sql

   Design notes:
     - No audit or soft-delete columns: this is an append-only
       telemetry log. Rows are never updated or deleted, so CreatedBy /
       UpdatedAt / UpdatedBy / DeletedAt / DeletedBy carry no information.
       Username + CreatedAtUtc are the audit trail.
   ============================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
-- ANSI defaults, kept explicit so the script behaves identically under
-- sqlcmd, SSMS, and any client driver.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF DB_NAME() <> N'TokenUsageTracker'
BEGIN
    RAISERROR (N'This migration must be run against the TokenUsageTracker database.', 16, 1);
END;
GO

/* -----------------------------------------------------------------------------
   Table: dbo.ClaudeTokenUsage
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ClaudeTokenUsage', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ClaudeTokenUsage
    (
        -- Surrogate key. BIGINT IDENTITY: single database, high insert rate,
        -- no distributed key generation required.
        Id BIGINT IDENTITY(1,1) NOT NULL,

        -- OS / Active Directory username of the developer who ran the turn.
        -- May arrive as DOMAIN\user or user@domain.
        Username NVARCHAR(256) NOT NULL,

        -- Local IPv4 or IPv6 address of the developer machine.
        -- 45 chars covers the longest IPv6 form, including IPv4-mapped.
        IpAddress NVARCHAR(45) NULL,

        -- Host name of the developer machine. NetBIOS/DNS host max is 255.
        MachineName NVARCHAR(255) NULL,

        -- Claude Code session identifier (GUID-like string) for grouping
        -- all turns of a single CLI session.
        SessionId NVARCHAR(100) NULL,

        -- Slash command name (for example '/new-project'), or 'custom'
        -- when the turn was a freeform prompt.
        CommandType NVARCHAR(100) NOT NULL,

        -- NVARCHAR(MAX) justified: stores the raw prompt or command text,
        -- which is unbounded user input. Truncate-safe by design — the hook
        -- may truncate before insert without hitting a length error.
        CommandInput NVARCHAR(MAX) NULL,

        -- Model identifier, for example 'claude-opus-5' or 'claude-sonnet-4-5'.
        Model NVARCHAR(100) NULL,

        -- Token counters. Default 0 so a partial hook payload still inserts.
        InputTokens INT NOT NULL CONSTRAINT DF_ClaudeTokenUsage_InputTokens DEFAULT 0,
        OutputTokens INT NOT NULL CONSTRAINT DF_ClaudeTokenUsage_OutputTokens DEFAULT 0,

        -- Derived, always consistent. The hook must NOT insert this column.
        -- Deliberately NOT PERSISTED and never used as an index key or
        -- INCLUDE column: a persisted/indexed computed column forces every
        -- INSERT to run with QUOTED_IDENTIFIER ON and ANSI_NULLS ON, which
        -- silently breaks clients that do not set those options (sqlcmd
        -- defaults them OFF). Aggregations stay index-covered because the
        -- optimizer expands this expression from InputTokens/OutputTokens,
        -- both of which are INCLUDE columns on every reporting index.
        TotalTokens AS (InputTokens + OutputTokens),

        -- UTC only.
        -- Never write local time to this column.
        CreatedAtUtc DATETIME2(7) NOT NULL
            CONSTRAINT DF_ClaudeTokenUsage_CreatedAtUtc DEFAULT SYSUTCDATETIME(),

        CONSTRAINT PK_ClaudeTokenUsage PRIMARY KEY CLUSTERED (Id),
        CONSTRAINT CK_ClaudeTokenUsage_Username CHECK (LEN(Username) > 0),
        CONSTRAINT CK_ClaudeTokenUsage_CommandType CHECK (LEN(CommandType) > 0),
        CONSTRAINT CK_ClaudeTokenUsage_InputTokens CHECK (InputTokens >= 0),
        CONSTRAINT CK_ClaudeTokenUsage_OutputTokens CHECK (OutputTokens >= 0)
    );
END;
GO

/* -----------------------------------------------------------------------------
   Indexes
   Reporting shapes served:
     A. SUM(tokens) GROUP BY Username    [+ optional date range]
     B. SUM(tokens) GROUP BY CommandType [+ optional date range]
     C. SUM(tokens) GROUP BY IpAddress   [+ optional date range]
     D. Date-range filter, grouped by any dimension, or raw listing

   Composite order follows Rule 13: equality/grouping column first,
   range column (CreatedAtUtc) last. INCLUDE columns make each index
   covering, so aggregation never triggers a key lookup.
   ----------------------------------------------------------------------------- */

-- A. Per-user totals, optionally bounded by date.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_Username_CreatedAtUtc'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_Username_CreatedAtUtc
    ON dbo.ClaudeTokenUsage (Username, CreatedAtUtc DESC)
    INCLUDE (InputTokens, OutputTokens);
END;
GO

-- B. Per-command totals, optionally bounded by date.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_CommandType_CreatedAtUtc'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_CommandType_CreatedAtUtc
    ON dbo.ClaudeTokenUsage (CommandType, CreatedAtUtc DESC)
    INCLUDE (InputTokens, OutputTokens);
END;
GO

-- C. Per-machine/IP totals, optionally bounded by date.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_IpAddress_CreatedAtUtc'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_IpAddress_CreatedAtUtc
    ON dbo.ClaudeTokenUsage (IpAddress, CreatedAtUtc DESC)
    INCLUDE (InputTokens, OutputTokens);
END;
GO

-- D. Pure date-range reporting. Covering for every grouping dimension,
--    so "last 30 days by model / by user / by command" needs no lookup.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_CreatedAtUtc'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_CreatedAtUtc
    ON dbo.ClaudeTokenUsage (CreatedAtUtc DESC)
    INCLUDE (Username, CommandType, IpAddress, Model, InputTokens, OutputTokens);
END;
GO

-- E. Session drill-down: all turns of one CLI session, in order.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_SessionId_CreatedAtUtc'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_SessionId_CreatedAtUtc
    ON dbo.ClaudeTokenUsage (SessionId, CreatedAtUtc DESC)
    INCLUDE (Username, CommandType, InputTokens, OutputTokens);
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the table and all its data.

   IF OBJECT_ID(N'dbo.ClaudeTokenUsage', N'U') IS NOT NULL
       DROP TABLE dbo.ClaudeTokenUsage;
   ============================================================================= */
