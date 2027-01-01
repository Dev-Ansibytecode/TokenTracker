/* =============================================================================
   Migration : 010_create_weighted_consumption_view
   Database  : TokenUsageTracker
   Purpose   : dbo.vw_ClaudeTokenUsageWeighted — every column of
               dbo.ClaudeTokenUsage, unchanged, plus a computed
               WeightedConsumption column that turns the four raw token
               counters into a single cost-weighted figure using the
               per-model multipliers in dbo.RateConfig (migration 009).
               Additive only: no existing column, index, or row is touched.
   Created   : 2026-08-21
   Idempotent: Yes — CREATE OR ALTER VIEW. Rollback script at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\010_create_weighted_consumption_view.sql

   Apply (server, SQL auth — needs db_ddladmin, see
   admin_grant_and_apply_010.sql for the grant/apply/revoke pattern):
     sqlcmd -S <server>,<port> -d TokenUsageTracker -U TokenTrackerUsr -P <password> ^
            -i db\migrations\010_create_weighted_consumption_view.sql

   WeightedConsumption formula
   ----------------------------
     InputTokens              * InputMultiplier
   + OutputTokens              * OutputMultiplier
   + CacheCreationInputTokens  * CacheCreationMultiplier
   + CacheReadInputTokens      * CacheReadMultiplier

   LEFT JOIN + fallback, not INNER JOIN
   --------------------------------------
   dbo.RateConfig is joined with LEFT JOIN, and every multiplier is wrapped
   in COALESCE(..., 1.0). This is the fallback decision documented in
   migration 009's header: a ClaudeTokenUsage row whose Model has no
   matching RateConfig row (brand-new model logged before an admin has
   added its rate row, or Model is NULL) still surfaces in this view with
   WeightedConsumption == TotalTokens (all multipliers effectively 1x) —
   a conservative under-estimate, not a disappearance. An INNER JOIN would
   silently drop that row from every report built on this view, which is
   exactly the failure mode this repo's telemetry has consistently avoided
   for other optional/missing metadata (see migrations 004 and 008).

   Why a view and not a persisted/indexed computed column on the base table
   --------------------------------------------------------------------------
   WeightedConsumption depends on a join to a second table whose rows
   admins edit over time (RateConfig.OutputMultiplier can change after a
   repricing event) — a persisted column would freeze the value at insert
   time and go stale the moment a multiplier is edited. A view always
   reflects the current RateConfig contents. Also keeps this purely
   additive: dbo.ClaudeTokenUsage itself is untouched, so every existing
   query/report/index against it keeps working exactly as before.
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
        -- Fallback per migration 009's header: no RateConfig match still
        -- surfaces the row, weighted as if every multiplier were 1x.
        (u.InputTokens             * COALESCE(rc.InputMultiplier, 1.0))
      + (u.OutputTokens            * COALESCE(rc.OutputMultiplier, 1.0))
      + (u.CacheCreationInputTokens * COALESCE(rc.CacheCreationMultiplier, 1.0))
      + (u.CacheReadInputTokens    * COALESCE(rc.CacheReadMultiplier, 1.0))
          AS WeightedConsumption
    FROM dbo.ClaudeTokenUsage u
    LEFT JOIN dbo.RateConfig rc ON rc.Model = u.Model;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the view; no data is affected,
   dbo.ClaudeTokenUsage and dbo.RateConfig are untouched.

   IF OBJECT_ID(N'dbo.vw_ClaudeTokenUsageWeighted', N'V') IS NOT NULL
       DROP VIEW dbo.vw_ClaudeTokenUsageWeighted;
   ============================================================================= */
