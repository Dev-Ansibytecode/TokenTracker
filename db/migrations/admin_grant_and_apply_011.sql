/* =============================================================================
   Admin script : admin_grant_and_apply_011
   Database     : TokenUsageTracker
   Run as       : an ADMIN login (sysadmin or db_owner on TokenUsageTracker) —
                  NOT TokenTrackerUsr, which cannot grant its own roles.

   What this does, in order:
     1. Temporarily grants db_ddladmin to TokenTrackerUsr (CREATE VIEW
        requires ALTER on the schema).
     2. Applies migration 011: creates/replaces
        dbo.vw_ClaudeTokenUsageSessions (see
        011_create_session_grouping_view.sql for the full rationale on the
        recursive-CTE session-anchor logic and the MAXRECURSION caveat).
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
   Step 2. Create/replace dbo.vw_ClaudeTokenUsageSessions.
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.vw_ClaudeTokenUsageWeighted', N'V') IS NULL
BEGIN
    RAISERROR (N'dbo.vw_ClaudeTokenUsageWeighted does not exist. Run 010_create_weighted_consumption_view.sql first.', 16, 1);
END;
GO

CREATE OR ALTER VIEW dbo.vw_ClaudeTokenUsageSessions
AS
    WITH Numbered AS
    (
        SELECT
            w.Id, w.Username, w.IpAddress, w.MachineName, w.SessionId,
            w.CommandType, w.Model, w.InputTokens, w.OutputTokens,
            w.CacheCreationInputTokens, w.CacheReadInputTokens, w.TotalTokens,
            w.CreatedAt, w.OrganizationUuid, w.EmailAddress,
            w.ActiveProjectName, w.FiveHourUtilizationPercent,
            w.FiveHourResetsAt, w.WeightedConsumption,
            ROW_NUMBER() OVER (
                PARTITION BY w.OrganizationUuid, w.EmailAddress
                ORDER BY w.CreatedAt, w.Id
            ) AS Rn
        FROM dbo.vw_ClaudeTokenUsageWeighted w
        WHERE w.OrganizationUuid IS NOT NULL
          AND w.EmailAddress IS NOT NULL
    ),
    SessionChain AS
    (
        SELECT
            n.Id, n.Username, n.IpAddress, n.MachineName, n.SessionId,
            n.CommandType, n.Model, n.InputTokens, n.OutputTokens,
            n.CacheCreationInputTokens, n.CacheReadInputTokens, n.TotalTokens,
            n.CreatedAt, n.OrganizationUuid, n.EmailAddress,
            n.ActiveProjectName, n.FiveHourUtilizationPercent,
            n.FiveHourResetsAt, n.WeightedConsumption, n.Rn,
            n.CreatedAt AS SessionAnchor,
            CAST(1 AS INT) AS SessionSeq
        FROM Numbered n
        WHERE n.Rn = 1

        UNION ALL

        SELECT
            n.Id, n.Username, n.IpAddress, n.MachineName, n.SessionId,
            n.CommandType, n.Model, n.InputTokens, n.OutputTokens,
            n.CacheCreationInputTokens, n.CacheReadInputTokens, n.TotalTokens,
            n.CreatedAt, n.OrganizationUuid, n.EmailAddress,
            n.ActiveProjectName, n.FiveHourUtilizationPercent,
            n.FiveHourResetsAt, n.WeightedConsumption, n.Rn,
            CASE
                WHEN n.CreatedAt <= DATEADD(HOUR, 5, s.SessionAnchor)
                    THEN s.SessionAnchor
                ELSE n.CreatedAt
            END AS SessionAnchor,
            CASE
                WHEN n.CreatedAt <= DATEADD(HOUR, 5, s.SessionAnchor)
                    THEN s.SessionSeq
                ELSE s.SessionSeq + 1
            END AS SessionSeq
        FROM SessionChain s
        JOIN Numbered n
            ON n.OrganizationUuid = s.OrganizationUuid
           AND n.EmailAddress = s.EmailAddress
           AND n.Rn = s.Rn + 1
    )
    SELECT
        OrganizationUuid,
        EmailAddress,
        SessionSeq,
        SessionAnchor AS SessionStart,
        DATEADD(HOUR, 5, SessionAnchor) AS SessionEnd,
        Id, Username, IpAddress, MachineName, SessionId, CommandType, Model,
        InputTokens, OutputTokens, CacheCreationInputTokens,
        CacheReadInputTokens, TotalTokens, CreatedAt, ActiveProjectName,
        FiveHourUtilizationPercent, FiveHourResetsAt, WeightedConsumption
    FROM SessionChain;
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
   Verify — view exists. MAXRECURSION 0 required here too, same as any
   other caller (see migration 011 header).
   ----------------------------------------------------------------------------- */
SELECT TOP (5) OrganizationUuid, EmailAddress, SessionSeq, SessionStart, SessionEnd, Id
FROM dbo.vw_ClaudeTokenUsageSessions
ORDER BY SessionStart DESC
OPTION (MAXRECURSION 0);
GO

SELECT dp.name AS RoleName
FROM sys.database_role_members drm
JOIN sys.database_principals dp ON drm.role_principal_id = dp.principal_id
JOIN sys.database_principals mp ON drm.member_principal_id = mp.principal_id
WHERE mp.name = 'TokenTrackerUsr';
GO
