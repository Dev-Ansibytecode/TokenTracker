/* =============================================================================
   Migration : 008_add_project_and_session_utilization
   Database  : TokenUsageTracker
   Purpose   : 1. ActiveProjectName - which project/folder the turn ran in,
                  derived from the hook payload's cwd.
               2. FiveHourUtilizationPercent / FiveHourResetsAt - the
                  developer's current 5-hour Claude usage-limit window,
                  read from ~/.claude.json's cachedUsageUtilization. Rows
                  sharing the same FiveHourResetsAt are in the same 5-hour
                  session; FiveHourUtilizationPercent climbing across those
                  rows is the "how full is this session" trend the user
                  asked for.
   Created   : 2026-08-20
   Idempotent: Yes - safe to re-run. Rollback note at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\008_add_project_and_session_utilization.sql

   Apply (server, SQL auth - needs db_ddladmin, see
   admin_grant_and_apply_007.sql for the grant/revoke pattern to reuse):
     sqlcmd -S <server>,<port> -d TokenUsageTracker -U TokenTrackerUsr -P <password> ^
            -i db\migrations\008_add_project_and_session_utilization.sql

   All three new columns are NULLable: cwd can be absent from a hook
   payload, and cachedUsageUtilization may not exist yet on a fresh
   machine that hasn't opened the Account & Usage panel. Tracking must
   never fail because this metadata is unavailable.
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

IF OBJECT_ID(N'dbo.ClaudeTokenUsage', N'U') IS NULL
BEGIN
    RAISERROR (N'dbo.ClaudeTokenUsage does not exist. Run 001_create_claude_token_usage.sql first.', 16, 1);
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'ActiveProjectName'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD ActiveProjectName NVARCHAR(200) NULL;
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'FiveHourUtilizationPercent'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD FiveHourUtilizationPercent TINYINT NULL;
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'FiveHourResetsAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD FiveHourResetsAt DATETIME2(7) NULL;
END;
GO

/* -----------------------------------------------------------------------------
   Reporting index: "how did utilization climb within one 5-hour window,
   per user" - groups by the window boundary and the user, ordered by time.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.indexes
               WHERE name = N'IX_ClaudeTokenUsage_FiveHourResetsAt_Username'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    CREATE NONCLUSTERED INDEX IX_ClaudeTokenUsage_FiveHourResetsAt_Username
    ON dbo.ClaudeTokenUsage (FiveHourResetsAt, Username, CreatedAt)
    INCLUDE (FiveHourUtilizationPercent, InputTokens, OutputTokens,
             CacheCreationInputTokens, CacheReadInputTokens);
END;
GO

/* -----------------------------------------------------------------------------
   Insert contract after this migration
   ------------------------------------
   Supplied by the app (15 columns):
       Username, IpAddress, MachineName, SessionId, CommandType, Model,
       InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
       OrganizationUuid, EmailAddress, ActiveProjectName,
       FiveHourUtilizationPercent, FiveHourResetsAt
   Server-generated (never inserted):
       Id (IDENTITY), TotalTokens (computed), CreatedAt (DEFAULT, IST)
   ----------------------------------------------------------------------------- */

/* =============================================================================
   ROLLBACK (Down) - run manually only.

   DROP INDEX IX_ClaudeTokenUsage_FiveHourResetsAt_Username ON dbo.ClaudeTokenUsage;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN ActiveProjectName;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN FiveHourUtilizationPercent;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN FiveHourResetsAt;
   ============================================================================= */
