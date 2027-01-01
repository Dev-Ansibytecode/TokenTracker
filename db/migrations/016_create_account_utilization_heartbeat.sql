/* =============================================================================
   Migration : 016_create_account_utilization_heartbeat
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : dbo.ClaudeAccountUtilization - one row PER CLAUDE ACCOUNT
               (keyed by EmailAddress) holding the freshest known 5-hour
               rate-limit utilization reading for that account, upserted in
               place rather than appended.

   Why this exists
   ----------------
   Until now, FiveHourUtilizationPercent only ever arrived attached to a
   dbo.ClaudeTokenUsage row (one per completed Claude Code turn - a Stop
   hook). A long turn, or a quiet stretch between turns, left the dashboard
   showing whatever value happened to be cached the last time a turn
   finished - which can trail the real Account & Usage panel by a wide
   margin (confirmed: 49% shown vs. 74% actual for the same account at the
   same moment). A same-day attempt to fix this by posting an extra
   ClaudeTokenUsage row at the START of every turn too (UserPromptSubmit)
   was reverted because a zero-token/null-model row
   per prompt polluted Raw Usage listings and request-count KPIs, which read
   that table directly.

   This table is the fix that avoids that trade-off entirely: it is written
   by the SAME UserPromptSubmit hook, but is a completely separate object
   from dbo.ClaudeTokenUsage. It carries no token counts and is never
   grouped/summed into Raw Usage, Weighted Consumption, Sessions, or the KPI
   cards - so a heartbeat can be captured as often as every prompt without
   ever inflating a request count or a token total anywhere in the app.

   Why upsert-by-EmailAddress and not an append-only log
   -------------------------------------------------------
   The only thing any reader needs from this table is "what's the latest
   utilization reading we have for this account, and as of when" - there is
   no trend/history use case for the heartbeat itself (the existing
   FiveHourUtilizationPercent column on ClaudeTokenUsage rows already gives
   the "how did it climb across real turns" trend the Sessions grid grouped
   by SessionLabel wants). One row per account, updated in place, keeps this
   table's size bounded by headcount, not by prompt volume, and makes every
   read a plain point lookup instead of a "latest per group" query.

   A row is written ONLY when the hook has both a resolvable EmailAddress
   AND a non-null cached percent to report (see track-token-usage.js's
   postAccountUtilizationHeartbeat) - a heartbeat that would carry no new
   information is simply not sent, so this table never accumulates
   meaningless rows either.
   Idempotent: Yes - safe to re-run. Rollback script at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\016_create_account_utilization_heartbeat.sql

   Apply (server, SQL auth - needs db_ddladmin, see
   admin_grant_and_apply_011.sql for the grant/apply/revoke pattern to reuse
   if the write-capable login lacks CREATE TABLE rights):
     sqlcmd -S <server>,<port> -d TokenUsageTracker -U TokenTrackerUsr -P <password> ^
            -i db\migrations\016_create_account_utilization_heartbeat.sql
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
   Table: dbo.ClaudeAccountUtilization
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ClaudeAccountUtilization', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ClaudeAccountUtilization
    (
        -- Natural key: the Claude account this reading belongs to. Same
        -- identity choice as migration 011's session grouping (EmailAddress
        -- is what the 5-hour usage-limit window actually applies to).
        EmailAddress NVARCHAR(320) NOT NULL,

        -- Whoever's machine most recently reported this reading - display/
        -- debug only, not part of the key (several usernames can share one
        -- Claude account, same as ClaudeTokenUsage).
        Username NVARCHAR(256) NOT NULL,
        MachineName NVARCHAR(255) NULL,

        -- Anthropic's own cached utilization for this account's CURRENT
        -- 5-hour window, and when that window resets - the exact same two
        -- fields as ClaudeTokenUsage.FiveHourUtilizationPercent /
        -- FiveHourResetsAt (see migration 008), just refreshed on a tighter
        -- cadence (every prompt, not every completed turn) and without
        -- riding along on a usage row.
        FiveHourUtilizationPercent TINYINT NOT NULL,
        FiveHourResetsAt DATETIME2(7) NULL,

        -- Always 'cli' today (only the CLI hook has access to the local
        -- ~/.claude.json cache this reads) - kept for consistency with the
        -- Source column elsewhere and in case another collector gains the
        -- same capability later.
        Source NVARCHAR(40) NOT NULL
            CONSTRAINT DF_ClaudeAccountUtilization_Source DEFAULT (N'cli'),

        -- IST wall-clock, matching dbo.ClaudeTokenUsage.CreatedAt's
        -- deliberate (migration 003) deviation from the UTC-only standard -
        -- consistency with the column every existing dashboard timestamp
        -- comparison already assumes. Re-stamped on every upsert, not just
        -- insert, so this is always "as of when we last heard from this
        -- account", not "when we first saw it".
        CapturedAt DATETIME2(7) NOT NULL
            CONSTRAINT DF_ClaudeAccountUtilization_CapturedAt
            DEFAULT (CONVERT(datetime2(7),
                     SYSUTCDATETIME() AT TIME ZONE 'UTC'
                                      AT TIME ZONE 'India Standard Time')),

        CONSTRAINT PK_ClaudeAccountUtilization PRIMARY KEY CLUSTERED (EmailAddress),
        CONSTRAINT CK_ClaudeAccountUtilization_Username CHECK (LEN(Username) > 0),
        CONSTRAINT CK_ClaudeAccountUtilization_Percent
            CHECK (FiveHourUtilizationPercent BETWEEN 0 AND 100)
    );
END;
GO

-- Extend 013's read-only login to this new table.
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'TokenTrackerReader')
BEGIN
    GRANT SELECT ON dbo.ClaudeAccountUtilization TO TokenTrackerReader;
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the table and all its data;
   dbo.ClaudeTokenUsage and every other object are untouched, and the app
   keeps working exactly as it did before this migration (falls back to the
   pre-existing per-row FiveHourUtilizationPercent behavior).

   IF OBJECT_ID(N'dbo.ClaudeAccountUtilization', N'U') IS NOT NULL
       DROP TABLE dbo.ClaudeAccountUtilization;
   ============================================================================= */
