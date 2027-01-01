/* =============================================================================
   Migration : 003_drop_command_input_and_utc_time
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : 1. Privacy — stop storing prompt text: drop CommandInput.
               2. Store India Standard Time directly as the only timestamp:
                  drop CreatedAtIst (computed) and CreatedAtUtc, add CreatedAt.
               3. Purge existing rows for a fresh start.
   Created   : 2026-08-19
   Idempotent: Yes — safe to re-run. Rollback notes at the bottom.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\003_drop_command_input_and_utc_time.sql

   ---------------------------------------------------------------------------
   DELIBERATE: CreatedAt STORES INDIA STANDARD TIME
   ---------------------------------------------------------------------------
   dbo.ClaudeTokenUsage.CreatedAt stores India Standard Time wall-clock
   values, and no UTC value is retained. This applies to this table only.

   Known consequences, accepted:
     - The stored value is a naive local wall-clock reading with no offset. Any
       consumer must know out-of-band that it means UTC+05:30.
     - Cross-timezone comparison and correlation with UTC logs/telemetry now
       requires a manual -05:30 adjustment.
     - The original UTC values for existing rows are not preserved. (Moot here:
       all rows are purged below.)
     - 'India Standard Time' observes no DST, so there is no ambiguous or
       skipped local hour. Were this any DST-observing zone, the schema would
       be lossy for one hour per year.

   Why the DEFAULT expression is written the way it is
   ---------------------------------------------------
       DEFAULT (CONVERT(datetime2(7),
                SYSUTCDATETIME() AT TIME ZONE 'UTC'
                                 AT TIME ZONE 'India Standard Time'))
   It reads the clock in UTC and converts to IST explicitly, so the value is
   correct regardless of the host machine's own time zone — unlike
   SYSDATETIME(), which would silently record the server's local zone. The
   CONVERT strips the resulting +05:30 offset down to datetime2(7), which is
   what the column type requires.

   The DEFAULT stays a plain (non-computed, non-persisted) constraint, so the
   INSERT SET-options requirement that applies to persisted/indexed computed
   columns does not apply. The sqlcmd fallback insert path of
   early hook versions, which runs with QUOTED_IDENTIFIER
   OFF, was tested against this default and inserts successfully.

   Insert contract for the hook (unchanged in spirit, narrower in columns)
   ----------------------------------------------------------------------
   Supplied by the app : Username, IpAddress, MachineName, SessionId,
                         CommandType, Model, InputTokens, OutputTokens
   Server-generated    : Id (IDENTITY), CreatedAt (DEFAULT, IST),
                         TotalTokens (computed)
   Never insert CommandInput / CreatedAtUtc / CreatedAtIst — they no longer
   exist.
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

IF OBJECT_ID(N'dbo.ClaudeTokenUsage', N'U') IS NULL
BEGIN
    RAISERROR (N'dbo.ClaudeTokenUsage does not exist. Run 001_create_claude_token_usage.sql first.', 16, 1);
END;
GO

/* -----------------------------------------------------------------------------
   Step 1. Drop the five reporting indexes keyed on CreatedAtUtc.
   They are rebuilt on CreatedAt in step 6 with identical shapes.
   ----------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE name = N'IX_ClaudeTokenUsage_Username_CreatedAtUtc'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    DROP INDEX IX_ClaudeTokenUsage_Username_CreatedAtUtc ON dbo.ClaudeTokenUsage;
GO

IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE name = N'IX_ClaudeTokenUsage_CommandType_CreatedAtUtc'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    DROP INDEX IX_ClaudeTokenUsage_CommandType_CreatedAtUtc ON dbo.ClaudeTokenUsage;
GO

IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE name = N'IX_ClaudeTokenUsage_IpAddress_CreatedAtUtc'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    DROP INDEX IX_ClaudeTokenUsage_IpAddress_CreatedAtUtc ON dbo.ClaudeTokenUsage;
GO

IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE name = N'IX_ClaudeTokenUsage_CreatedAtUtc'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    DROP INDEX IX_ClaudeTokenUsage_CreatedAtUtc ON dbo.ClaudeTokenUsage;
GO

IF EXISTS (SELECT 1 FROM sys.indexes
           WHERE name = N'IX_ClaudeTokenUsage_SessionId_CreatedAtUtc'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    DROP INDEX IX_ClaudeTokenUsage_SessionId_CreatedAtUtc ON dbo.ClaudeTokenUsage;
GO

/* -----------------------------------------------------------------------------
   Step 2. Drop CreatedAtIst first. It is a computed column whose expression
   reads CreatedAtUtc; SQL Server refuses to drop a column that another
   computed column references.
   ----------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.columns
           WHERE name = N'CreatedAtIst'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CreatedAtIst;
GO

/* -----------------------------------------------------------------------------
   Step 3. Purge existing rows, then drop CreatedAtUtc and its DEFAULT.

   TRUNCATE, not DELETE: this is a clean slate, and TRUNCATE also
   resets the IDENTITY seed so the new data starts at Id = 1.

   *** DESTRUCTIVE — all telemetry history is discarded. ***
   Guarded by the CreatedAtUtc existence check so that re-running
   this migration after it has been applied does NOT wipe rows collected since.
   Do not lift this guard, and do not run this script against any shared or
   production instance.
   ----------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.columns
           WHERE name = N'CreatedAtUtc'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    TRUNCATE TABLE dbo.ClaudeTokenUsage;

    IF EXISTS (SELECT 1 FROM sys.default_constraints
               WHERE name = N'DF_ClaudeTokenUsage_CreatedAtUtc'
                 AND parent_object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
        ALTER TABLE dbo.ClaudeTokenUsage DROP CONSTRAINT DF_ClaudeTokenUsage_CreatedAtUtc;

    ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CreatedAtUtc;
END;
GO

/* -----------------------------------------------------------------------------
   Step 4. Drop CommandInput — no prompt text is stored any more.
   CommandType alone is retained as the classification of the turn.
   Not referenced by any index or constraint, so this is a plain drop.
   ----------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.columns
           WHERE name = N'CommandInput'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CommandInput;
GO

/* -----------------------------------------------------------------------------
   Step 5. Add CreatedAt — the single timestamp column, holding IST wall clock.
   NOT NULL with a server-side DEFAULT; the application never supplies it.
   See the deviation notice in the header for why this is not UTC.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'CreatedAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD CreatedAt DATETIME2(7) NOT NULL
            CONSTRAINT DF_ClaudeTokenUsage_CreatedAt
            DEFAULT (CONVERT(datetime2(7),
                     SYSUTCDATETIME() AT TIME ZONE 'UTC'
                                      AT TIME ZONE 'India Standard Time'));
END;
GO

/* -----------------------------------------------------------------------------
   Step 6. Rebuild the reporting indexes on CreatedAt.
   Same shapes as migration 001: grouping/equality column first, date DESC
   last (Rule 13), same INCLUDE lists — those never referenced CommandInput
   or CreatedAtUtc, so nothing else changes.
   ----------------------------------------------------------------------------- */

-- A. Per-user totals, optionally bounded by date.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_Username_CreatedAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_Username_CreatedAt
    ON dbo.ClaudeTokenUsage (Username, CreatedAt DESC)
    INCLUDE (InputTokens, OutputTokens);
END;
GO

-- B. Per-command totals, optionally bounded by date.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_CommandType_CreatedAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_CommandType_CreatedAt
    ON dbo.ClaudeTokenUsage (CommandType, CreatedAt DESC)
    INCLUDE (InputTokens, OutputTokens);
END;
GO

-- C. Per-machine/IP totals, optionally bounded by date.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_IpAddress_CreatedAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_IpAddress_CreatedAt
    ON dbo.ClaudeTokenUsage (IpAddress, CreatedAt DESC)
    INCLUDE (InputTokens, OutputTokens);
END;
GO

-- D. Pure date-range reporting, covering for every grouping dimension.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_CreatedAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_CreatedAt
    ON dbo.ClaudeTokenUsage (CreatedAt DESC)
    INCLUDE (Username, CommandType, IpAddress, Model, InputTokens, OutputTokens);
END;
GO

-- E. Session drill-down: all turns of one CLI session, in order.
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_SessionId_CreatedAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_SessionId_CreatedAt
    ON dbo.ClaudeTokenUsage (SessionId, CreatedAt DESC)
    INCLUDE (Username, CommandType, InputTokens, OutputTokens);
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only.

   Reverses the schema only. It CANNOT restore the purged rows, the dropped
   CommandInput values, or the original UTC timestamps — those are gone. Rows
   created after this migration keep their IST value in CreatedAtUtc, which
   would then be mislabelled; treat post-003 rows as unrecoverable for a
   UTC-correct rollback.

   DROP INDEX IX_ClaudeTokenUsage_Username_CreatedAt    ON dbo.ClaudeTokenUsage;
   DROP INDEX IX_ClaudeTokenUsage_CommandType_CreatedAt ON dbo.ClaudeTokenUsage;
   DROP INDEX IX_ClaudeTokenUsage_IpAddress_CreatedAt   ON dbo.ClaudeTokenUsage;
   DROP INDEX IX_ClaudeTokenUsage_CreatedAt             ON dbo.ClaudeTokenUsage;
   DROP INDEX IX_ClaudeTokenUsage_SessionId_CreatedAt   ON dbo.ClaudeTokenUsage;

   ALTER TABLE dbo.ClaudeTokenUsage DROP CONSTRAINT DF_ClaudeTokenUsage_CreatedAt;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CreatedAt;

   ALTER TABLE dbo.ClaudeTokenUsage ADD CommandInput NVARCHAR(MAX) NULL;
   ALTER TABLE dbo.ClaudeTokenUsage ADD CreatedAtUtc DATETIME2(7) NOT NULL
       CONSTRAINT DF_ClaudeTokenUsage_CreatedAtUtc DEFAULT SYSUTCDATETIME();

   -- then re-run the index section of 001 and the column add of 002.
   ============================================================================= */
