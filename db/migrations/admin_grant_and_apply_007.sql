/* =============================================================================
   Admin script : 007_admin_apply_cache_tokens
   Database     : TokenUsageTracker
   Run as       : an ADMIN login (sysadmin or db_owner on TokenUsageTracker) -
                  NOT TokenTrackerUsr, which cannot grant its own roles.

   What this does, in order:
     1. Temporarily grants db_ddladmin to TokenTrackerUsr (needed to alter
        the table - it normally only has db_datareader/db_datawriter).
     2. Applies migration 007: adds CacheCreationInputTokens and
        CacheReadInputTokens, and redefines TotalTokens to sum all four
        token fields so it reflects real consumption (see
        007_add_cache_tokens.sql for the full rationale).
     3. Revokes db_ddladmin from TokenTrackerUsr again - same as after the
        initial 001-006 setup, it only needs read/write for normal
        operation, never schema-change rights.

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

/* -----------------------------------------------------------------------------
   Step 1. Grant db_ddladmin to TokenTrackerUsr, temporarily.
   ----------------------------------------------------------------------------- */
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

/* -----------------------------------------------------------------------------
   Step 2. Drop and recreate TotalTokens, add the two cache-token columns.
   ----------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.columns
           WHERE name = N'TotalTokens'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN TotalTokens;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'CacheCreationInputTokens'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD CacheCreationInputTokens INT NOT NULL
            CONSTRAINT DF_ClaudeTokenUsage_CacheCreationInputTokens DEFAULT (0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'CacheReadInputTokens'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD CacheReadInputTokens INT NOT NULL
            CONSTRAINT DF_ClaudeTokenUsage_CacheReadInputTokens DEFAULT (0);
END;
GO

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'TotalTokens'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD TotalTokens AS
            (InputTokens + OutputTokens + CacheCreationInputTokens + CacheReadInputTokens);
END;
GO

/* -----------------------------------------------------------------------------
   Step 3. Revoke db_ddladmin again - back to read/write only.
   ----------------------------------------------------------------------------- */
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

/* -----------------------------------------------------------------------------
   Verify - final column list and TokenTrackerUsr's roles.
   ----------------------------------------------------------------------------- */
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
