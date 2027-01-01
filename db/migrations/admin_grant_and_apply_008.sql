/* =============================================================================
   Admin script : admin_grant_and_apply_008
   Database     : TokenUsageTracker
   Run as       : an ADMIN login (sysadmin or db_owner on TokenUsageTracker) -
                  NOT TokenTrackerUsr, which cannot grant its own roles.

   What this does, in order:
     1. Temporarily grants db_ddladmin to TokenTrackerUsr.
     2. Applies migration 008: adds ActiveProjectName,
        FiveHourUtilizationPercent, FiveHourResetsAt, and a reporting index
        (see 008_add_project_and_session_utilization.sql for rationale).
     3. Revokes db_ddladmin from TokenTrackerUsr again.

   Safe to run more than once (every step is guarded).
   ============================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

IF DB_NAME() <> N'TokenUsageTracker'
BEGIN
    RAISERROR (N'This script must be run against the TokenUsageTracker database.', 16, 1);
END;
GO

/* Step 1. Grant db_ddladmin, temporarily. */
IF NOT EXISTS (
    SELECT 1 FROM sys.database_role_members drm
    JOIN sys.database_principals dp ON drm.role_principal_id = dp.principal_id
    JOIN sys.database_principals mp ON drm.member_principal_id = mp.principal_id
    WHERE dp.name = N'db_ddladmin' AND mp.name = N'TokenTrackerUsr'
)
BEGIN
    ALTER ROLE db_ddladmin ADD MEMBER TokenTrackerUsr;
END;
GO

/* Step 2. Apply migration 008. */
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

/* Step 3. Revoke db_ddladmin again. */
IF EXISTS (
    SELECT 1 FROM sys.database_role_members drm
    JOIN sys.database_principals dp ON drm.role_principal_id = dp.principal_id
    JOIN sys.database_principals mp ON drm.member_principal_id = mp.principal_id
    WHERE dp.name = N'db_ddladmin' AND mp.name = N'TokenTrackerUsr'
)
BEGIN
    ALTER ROLE db_ddladmin DROP MEMBER TokenTrackerUsr;
END;
GO

/* Verify. */
SELECT name, TYPE_NAME(system_type_id) AS DataType, is_nullable
FROM sys.columns
WHERE object_id = OBJECT_ID('dbo.ClaudeTokenUsage')
ORDER BY column_id;
GO

SELECT dp.name AS RoleName
FROM sys.database_role_members drm
JOIN sys.database_principals dp ON drm.role_principal_id = dp.principal_id
JOIN sys.database_principals mp ON drm.member_principal_id = mp.principal_id
WHERE mp.name = 'TokenTrackerUsr';
GO
