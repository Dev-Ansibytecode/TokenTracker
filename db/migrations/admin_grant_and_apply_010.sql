/* =============================================================================
   Admin script : admin_grant_and_apply_010
   Database     : TokenUsageTracker
   Run as       : an ADMIN login (sysadmin or db_owner on TokenUsageTracker) —
                  NOT TokenTrackerUsr, which cannot grant its own roles.

   What this does, in order:
     1. Temporarily grants db_ddladmin to TokenTrackerUsr (CREATE VIEW
        requires ALTER on the schema, same as the table DDL in prior
        admin scripts).
     2. Applies migration 010: creates/replaces
        dbo.vw_ClaudeTokenUsageWeighted (see
        010_create_weighted_consumption_view.sql for the full rationale on
        the LEFT JOIN + COALESCE fallback).
     3. Revokes db_ddladmin from TokenTrackerUsr again.

   Safe to run more than once (every step is guarded; CREATE OR ALTER VIEW
   is itself idempotent).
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
   Step 2. Create/replace dbo.vw_ClaudeTokenUsageWeighted.
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ClaudeTokenUsage', N'U') IS NULL
BEGIN
    RAISERROR (N'dbo.ClaudeTokenUsage does not exist. Run 001_create_claude_token_usage.sql first.', 16, 1);
END;
GO

IF OBJECT_ID(N'dbo.RateConfig', N'U') IS NULL
BEGIN
    RAISERROR (N'dbo.RateConfig does not exist. Run 009_create_rate_config.sql first.', 16, 1);
END;
GO

CREATE OR ALTER VIEW dbo.vw_ClaudeTokenUsageWeighted
AS
    SELECT
        u.Id,
        u.Username,
        u.IpAddress,
        u.MachineName,
        u.SessionId,
        u.CommandType,
        u.Model,
        u.InputTokens,
        u.OutputTokens,
        u.CacheCreationInputTokens,
        u.CacheReadInputTokens,
        u.TotalTokens,
        u.CreatedAt,
        u.OrganizationUuid,
        u.EmailAddress,
        u.ActiveProjectName,
        u.FiveHourUtilizationPercent,
        u.FiveHourResetsAt,
        (u.InputTokens             * COALESCE(rc.InputMultiplier, 1.0))
      + (u.OutputTokens            * COALESCE(rc.OutputMultiplier, 1.0))
      + (u.CacheCreationInputTokens * COALESCE(rc.CacheCreationMultiplier, 1.0))
      + (u.CacheReadInputTokens    * COALESCE(rc.CacheReadMultiplier, 1.0))
          AS WeightedConsumption
    FROM dbo.ClaudeTokenUsage u
    LEFT JOIN dbo.RateConfig rc ON rc.Model = u.Model;
GO

/* -----------------------------------------------------------------------------
   Step 3. Revoke db_ddladmin again.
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
   Verify — view exists and TokenTrackerUsr's roles.
   ----------------------------------------------------------------------------- */
SELECT TOP (5) Id, Model, TotalTokens, WeightedConsumption
FROM dbo.vw_ClaudeTokenUsageWeighted
ORDER BY Id DESC;
GO

SELECT dp.name AS RoleName
FROM sys.database_role_members drm
JOIN sys.database_principals dp ON drm.role_principal_id = dp.principal_id
JOIN sys.database_principals mp ON drm.member_principal_id = mp.principal_id
WHERE mp.name = 'TokenTrackerUsr';
GO
