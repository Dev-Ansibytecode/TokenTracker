/* =============================================================================
   Migration : 006_drop_subscription_type
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Remove SubscriptionType — user decided plan tier is not
               needed for reporting; OrganizationUuid and EmailAddress
               already identify who/which org a row belongs to.
   Created   : 2026-08-19
   Idempotent: Yes — safe to re-run. Rollback note at the bottom.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\006_drop_subscription_type.sql

   Only the column is dropped. No rows are deleted — existing data for every
   other column is preserved.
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

IF EXISTS (SELECT 1 FROM sys.columns
           WHERE name = N'SubscriptionType'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN SubscriptionType;
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Restores the column, not its old data.

   ALTER TABLE dbo.ClaudeTokenUsage ADD SubscriptionType NVARCHAR(50) NULL;
   ============================================================================= */
