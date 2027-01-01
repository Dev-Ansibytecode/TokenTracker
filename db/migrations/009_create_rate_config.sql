/* =============================================================================
   Migration : 009_create_rate_config
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Admin-editable per-model pricing multipliers, so raw token
               counts on dbo.ClaudeTokenUsage can be converted into a single
               weighted "consumption" figure that reflects real cost instead
               of a flat token count (input/output/cache-write/cache-read all
               price differently per Anthropic's model). Consumed by the
               dbo.vw_ClaudeTokenUsageWeighted view added in migration 010.
   Created   : 2026-08-21
   Idempotent: Yes — safe to re-run. Rollback script at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\009_create_rate_config.sql

   Apply (server, SQL auth — needs db_ddladmin, see
   admin_grant_and_apply_009.sql for the grant/apply/revoke pattern):
     sqlcmd -S <server>,<port> -d TokenUsageTracker -U TokenTrackerUsr -P <password> ^
            -i db\migrations\009_create_rate_config.sql

   Why Model is the primary key (not a surrogate Id)
   --------------------------------------------------
   Model is already the natural join key against dbo.ClaudeTokenUsage.Model
   and is unique by definition — one rate row per model, ever. A surrogate
   key would add an indirection with no benefit and would let two rows for
   the same model exist simultaneously, which is exactly what this table
   must prevent. Type/width (NVARCHAR(100)) matches
   dbo.ClaudeTokenUsage.Model exactly so the join in migration 010 needs no
   implicit conversion. The natural
   key is clearer here than a manufactured one.

   Why this table has an audit trail and ClaudeTokenUsage does not
   -----------------------------------------------------------------
   ClaudeTokenUsage is an append-only telemetry log — rows are never
   updated, so CreatedAt is the whole story. RateConfig is the opposite:
   admins are expected to open it and edit OutputMultiplier (and, later,
   CacheCreationMultiplier when a row's cache writes used the 1-hour TTL
   instead of the 5-minute default) as Anthropic repricing happens. CreatedAt
   and UpdatedAt track that history. CreatedBy/UpdatedBy are intentionally
   NOT included in this first cut — no admin-identity capture exists in this
   workflow yet (rows are seeded by migration, then hand-edited via SSMS/
   sqlcmd by whoever has db_ddladmin) — add them later if/when edits start
   going through a tracked admin tool instead of direct SQL.

   Unlike ClaudeTokenUsage.CreatedAt (which deliberately stores India
   Standard Time wall-clock — see migration 002/CreatedAt history, do not
   "fix" that), RateConfig.CreatedAt/UpdatedAt store UTC via SYSUTCDATETIME().
   The IST
   deviation on ClaudeTokenUsage is tied to that specific hook-writer
   contract; this is a fresh table with no such history to preserve.

   Multiplier precision and defaults
   ----------------------------------
   DECIMAL(9,4) on every multiplier: enough headroom for the 2.0x 1-hour
   cache-TTL rate an admin may enter later, and for any fractional multiplier
   Anthropic introduces, without the rounding error FLOAT would introduce
   (schema-design Rule 8 — never FLOAT, even outside pure money columns,
   when the value feeds directly into a cost figure).
     - InputMultiplier          DEFAULT 1.0  — input tokens are the pricing
       baseline every other multiplier is expressed against.
     - OutputMultiplier         NOT NULL, NO DEFAULT — the one multiplier
       that genuinely differs per model/repricing event; must be set
       explicitly per row so a forgotten row is loud (INSERT fails) rather
       than silently wrong.
     - CacheCreationMultiplier  DEFAULT 1.25 — Anthropic's standard 5-minute
       cache-TTL write rate. The 1-hour TTL prices at 2.0x instead, but
       ClaudeTokenUsage has no column recording which TTL a given row's
       cache write used, so there is no automatic way to pick between them.
       Left as a plain admin-editable value per model/row rather than adding
       a TTL-detection mechanism the source data cannot support.
     - CacheReadMultiplier      DEFAULT 0.1  — Anthropic's flat cache-read
       rate, identical across every current model.

   Fallback strategy for a Model with no RateConfig row (decision, used by
   the dbo.vw_ClaudeTokenUsageWeighted view in migration 010)
   -----------------------------------------------------------------------
   DECISION: COALESCE to 1.0 for all four multipliers (raw-token-equivalent,
   conservative under-weighting) rather than excluding the row.
   Rationale: this repo's whole telemetry design already refuses to let rows
   disappear or block on missing optional metadata (see migration 004's
   SubscriptionType/OrganizationUuid reasoning, and migration 008's cwd/
   cachedUsageUtilization reasoning) — the same principle applies here. A
   newly-released model will always be logged by the hook before an admin
   has had a chance to add its RateConfig row; excluding it from the
   weighted view would make a brand-new model's usage vanish from reports
   during exactly the window an admin most needs visibility to go add the
   row. Falling back to 1.0 makes WeightedConsumption equal to TotalTokens
   for that row — a known-conservative under-estimate (it ignores the real
   output/cache multiplier) rather than a missing number, and it is
   trivially visible in the view's Model column so it does not get mistaken
   for an intentional 1x-priced model going forward.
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
   Table: dbo.RateConfig
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.RateConfig', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.RateConfig
    (
        -- Natural key. Matches dbo.ClaudeTokenUsage.Model exactly
        -- (NVARCHAR(100)) so the join in vw_ClaudeTokenUsageWeighted
        -- needs no implicit conversion.
        Model NVARCHAR(100) NOT NULL,

        InputMultiplier DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_RateConfig_InputMultiplier DEFAULT (1.0),

        -- No default: the one multiplier that genuinely varies per model
        -- and per repricing event. Must be set explicitly on every INSERT.
        OutputMultiplier DECIMAL(9,4) NOT NULL,

        -- Standard 5-minute cache-TTL write rate. See header for why the
        -- 1-hour TTL's 2.0x rate is not auto-detected.
        CacheCreationMultiplier DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_RateConfig_CacheCreationMultiplier DEFAULT (1.25),

        -- Flat cache-read rate, same across every current model.
        CacheReadMultiplier DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_RateConfig_CacheReadMultiplier DEFAULT (0.1),

        -- Audit trail. UTC (see header) — do not default to a local-time
        -- function here even though ClaudeTokenUsage.CreatedAt is IST.
        CreatedAt DATETIME2(7) NOT NULL
            CONSTRAINT DF_RateConfig_CreatedAt DEFAULT (SYSUTCDATETIME()),
        UpdatedAt DATETIME2(7) NULL,

        CONSTRAINT PK_RateConfig PRIMARY KEY CLUSTERED (Model),
        CONSTRAINT CK_RateConfig_Model CHECK (LEN(Model) > 0),
        CONSTRAINT CK_RateConfig_InputMultiplier CHECK (InputMultiplier >= 0),
        CONSTRAINT CK_RateConfig_OutputMultiplier CHECK (OutputMultiplier >= 0),
        CONSTRAINT CK_RateConfig_CacheCreationMultiplier CHECK (CacheCreationMultiplier >= 0),
        CONSTRAINT CK_RateConfig_CacheReadMultiplier CHECK (CacheReadMultiplier >= 0)
    );
END;
GO

/* -----------------------------------------------------------------------------
   Seed data — one row per model currently seen in dbo.ClaudeTokenUsage.Model.
   All current models price output at exactly 5x input today (verified
   against Anthropic's live pricing table on 2026-08-21), so OutputMultiplier
   is 5.0 across every seed row below — but the column stays per-model/
   editable, not a constant, since Anthropic can reprice any one model
   independently later.

   Guarded per-row so re-running this migration never overwrites an admin's
   manual edits to an existing row, and never duplicates a row.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-5')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-opus-5', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-4-8')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-opus-4-8', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-4-7')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-opus-4-7', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-4-6')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-opus-4-6', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-sonnet-5')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-sonnet-5', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-sonnet-4-6')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-sonnet-4-6', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-haiku-4-5')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-haiku-4-5', 5.0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-fable-5')
BEGIN
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier)
    VALUES (N'claude-fable-5', 5.0);
END;
GO

/* -----------------------------------------------------------------------------
   Insert contract
   ----------------
   Admin-supplied per row: Model, OutputMultiplier (mandatory), optionally
   InputMultiplier / CacheCreationMultiplier / CacheReadMultiplier to
   override the defaults.
   Server-generated (never inserted): CreatedAt (DEFAULT, UTC).
   UpdatedAt: admins should set this explicitly on every manual UPDATE —
   no trigger auto-populates it, consistent with this table having no
   application write path.
   ----------------------------------------------------------------------------- */

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the table and all rate
   configuration; dbo.vw_ClaudeTokenUsageWeighted (migration 010) will fail
   to resolve until that view is also rolled back or RateConfig is restored.

   IF OBJECT_ID(N'dbo.RateConfig', N'U') IS NOT NULL
       DROP TABLE dbo.RateConfig;
   ============================================================================= */
