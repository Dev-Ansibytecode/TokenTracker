/* =============================================================================
   Migration : 013_create_readonly_reporting_login
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Read-only login for the web dashboard, so it never uses the
               write-capable login shared by the CLI hook / ingestion API.
   Idempotent: Yes — safe to re-run.

   The password below is a placeholder: replace it before running this
   against any real server, and never commit a filled-in copy of this file.

   Apply:
     sqlcmd -S "<server>,<port>" -d TokenUsageTracker -E ^
            -i db\migrations\013_create_readonly_reporting_login.sql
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

-- Server-level login. CHANGE_ME_STRONG_PASSWORD must be replaced with a real,
-- randomly generated password before this script is run for real.
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'TokenTrackerReader')
BEGIN
    CREATE LOGIN TokenTrackerReader
        WITH PASSWORD = N'CHANGE_ME_STRONG_PASSWORD',
             CHECK_POLICY = ON;
END;
GO

-- Database user mapped to that login.
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'TokenTrackerReader')
BEGIN
    CREATE USER TokenTrackerReader FOR LOGIN TokenTrackerReader;
END;
GO

-- Read-only grants. Re-running GRANT is a no-op if already granted.
GRANT CONNECT TO TokenTrackerReader;
GRANT SELECT ON dbo.ClaudeTokenUsage TO TokenTrackerReader;
GRANT SELECT ON dbo.RateConfig TO TokenTrackerReader;
GRANT SELECT ON dbo.vw_ClaudeTokenUsageWeighted TO TokenTrackerReader;
GRANT SELECT ON dbo.vw_ClaudeTokenUsageSessions TO TokenTrackerReader;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only.

   DROP USER IF EXISTS TokenTrackerReader;
   DROP LOGIN TokenTrackerReader;
   ============================================================================= */
