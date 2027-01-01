/* =============================================================================
   Migration : 014_add_source_to_views
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Passes dbo.ClaudeTokenUsage.Source (added in 012) through
               vw_ClaudeTokenUsageWeighted and vw_ClaudeTokenUsageSessions, so
               reports can filter/group by CLI vs browser origin.
   Idempotent: Yes — CREATE OR ALTER is safe to re-run.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\014_add_source_to_views.sql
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
   dbo.vw_ClaudeTokenUsageWeighted - identical to 010's definition, + Source.
   ----------------------------------------------------------------------------- */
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
        u.Source,
        (u.InputTokens             * COALESCE(rc.InputMultiplier, 1.0))
      + (u.OutputTokens            * COALESCE(rc.OutputMultiplier, 1.0))
      + (u.CacheCreationInputTokens * COALESCE(rc.CacheCreationMultiplier, 1.0))
      + (u.CacheReadInputTokens    * COALESCE(rc.CacheReadMultiplier, 1.0))
          AS WeightedConsumption
    FROM dbo.ClaudeTokenUsage u
    LEFT JOIN dbo.RateConfig rc ON rc.Model = u.Model;
GO

/* -----------------------------------------------------------------------------
   dbo.vw_ClaudeTokenUsageSessions - identical to 011's definition, + Source
   passed through at every stage (Numbered, SessionChain, final SELECT).
   ----------------------------------------------------------------------------- */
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
            w.FiveHourResetsAt, w.Source, w.WeightedConsumption,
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
            n.FiveHourResetsAt, n.Source, n.WeightedConsumption, n.Rn,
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
            n.FiveHourResetsAt, n.Source, n.WeightedConsumption, n.Rn,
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
        FiveHourUtilizationPercent, FiveHourResetsAt, Source, WeightedConsumption
    FROM SessionChain;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Reverts both views to their pre-014
   (010/011) definitions, i.e. drop the Source column from each SELECT list.
   Not scripted here since that means restoring 010/011's exact view bodies.
   ============================================================================= */
