/* =============================================================================
   Migration : 017_add_seven_day_utilization
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Adds the weekly (7-day) rate-limit reading to
               dbo.ClaudeAccountUtilization, alongside the existing 5-hour
               columns - same account, same heartbeat, same source file
               (~/.claude.json's cachedUsageUtilization), just a second
               window Anthropic reports alongside five_hour. Mirrors the
               real Account & Usage panel's "Weekly (7 day)" bar.

   Both columns are NULLable, same reasoning as the 5-hour columns in
   migration 016/008: not every machine's cache has this populated, and a
   missing weekly reading must never block the 5-hour heartbeat from being
   upserted.
   Idempotent: Yes - safe to re-run. Rollback script at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\017_add_seven_day_utilization.sql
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

IF OBJECT_ID(N'dbo.ClaudeAccountUtilization', N'U') IS NULL
BEGIN
    RAISERROR (N'dbo.ClaudeAccountUtilization does not exist. Run 016_create_account_utilization_heartbeat.sql first.', 16, 1);
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'SevenDayUtilizationPercent'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeAccountUtilization'))
BEGIN
    ALTER TABLE dbo.ClaudeAccountUtilization
        ADD SevenDayUtilizationPercent TINYINT NULL
            CONSTRAINT CK_ClaudeAccountUtilization_SevenDayPercent
            CHECK (SevenDayUtilizationPercent IS NULL OR SevenDayUtilizationPercent BETWEEN 0 AND 100);
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'SevenDayResetsAt'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeAccountUtilization'))
BEGIN
    ALTER TABLE dbo.ClaudeAccountUtilization
        ADD SevenDayResetsAt DATETIME2(7) NULL;
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops both columns; the 5-hour
   heartbeat and everything else on this table keeps working unchanged.

   ALTER TABLE dbo.ClaudeAccountUtilization DROP CONSTRAINT CK_ClaudeAccountUtilization_SevenDayPercent;
   ALTER TABLE dbo.ClaudeAccountUtilization DROP COLUMN SevenDayUtilizationPercent;
   ALTER TABLE dbo.ClaudeAccountUtilization DROP COLUMN SevenDayResetsAt;
   ============================================================================= */
