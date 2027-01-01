/* =============================================================================
   Migration : 011_create_session_grouping_view
   Database  : TokenUsageTracker
   Purpose   : dbo.vw_ClaudeTokenUsageSessions — groups
               dbo.vw_ClaudeTokenUsageWeighted rows into rolling 5-hour
               sessions per (OrganizationUuid, EmailAddress), matching the
               exact usage-limit semantics already described in migration
               008's header and mirrored by the hook's FiveHourResetsAt
               value: a session's anchor is the CreatedAt of the first
               request seen for that identity; the session stays open until
               5 hours after that anchor; the first request after the
               anchor+5h boundary starts a brand-new anchor (its own new
               5-hour window). Sessions chain forward — they do NOT slide
               per row the way a simple "gap since previous row" island
               query would.
   Created   : 2026-08-21
   Idempotent: Yes — CREATE OR ALTER VIEW. Rollback script at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\011_create_session_grouping_view.sql

   Apply (server, SQL auth — needs db_ddladmin, see
   admin_grant_and_apply_011.sql for the grant/apply/revoke pattern):
     sqlcmd -S <server>,<port> -d TokenUsageTracker -U TokenTrackerUsr -P <password> ^
            -i db\migrations\011_create_session_grouping_view.sql

   Why a recursive CTE, not LAG()/window functions
   --------------------------------------------------
   A single LAG/window-function pass only ever compares a row to the row
   immediately before it. This problem requires comparing every row to its
   SESSION's anchor, which itself only changes when a boundary is crossed —
   that anchor value has to be carried forward across an arbitrary number of
   rows. That is inherently sequential/stateful, which is exactly what a
   recursive CTE (walking one row at a time per partition, carrying
   SessionAnchor/SessionSeq forward) expresses and a single windowed
   aggregate cannot.

   Why (OrganizationUuid, EmailAddress) and not Username
   --------------------------------------------------------
   Per the task's own grouping identity: OrganizationUuid/EmailAddress
   identify the billed Claude account the 5-hour usage-limit window
   actually applies to (see migration 004/005), whereas Username is only
   the OS/AD identity of the machine the hook ran on and can differ from
   the Claude account (shared machines, generic local logins).

   Rows with a NULL OrganizationUuid or NULL EmailAddress are excluded from
   this view. SQL Server's PARTITION BY treats NULL as a single matching
   group, which would incorrectly bucket every row with unresolved account
   metadata (CI runs, fresh machines — see migrations 004/005's "why
   nullable" notes) into one fake shared session. Excluding them here is
   the opposite tradeoff from vw_ClaudeTokenUsageWeighted's LEFT JOIN
   fallback: there the goal was "never lose a row from a token-count
   report", but a NULL-identity row genuinely cannot be assigned to a real
   person's 5-hour window, so silently merging it into an arbitrary group
   would be actively wrong, not just conservative.

   MAXRECURSION — cannot be embedded in this view
   -------------------------------------------------
   SQL Server does not allow an OPTION clause (query hints, including
   MAXRECURSION) inside a CREATE VIEW definition. The recursive CTE below
   therefore has NO MAXRECURSION override in the view itself, which means
   it inherits the engine default of 100 recursion levels UNLESS the
   query that selects FROM this view supplies OPTION (MAXRECURSION 0) (or
   another explicit limit) on its own outer SELECT — that hint does apply
   to the recursive CTE inlined from the view, because the view is expanded
   into the caller's query at compile time. Every query against this view
   that could plausibly see more than ~100 requests for one identity
   (a heavy user across many days) MUST add OPTION (MAXRECURSION 0)
   itself.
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
        -- Exclude unresolved-identity rows (see header) — cannot be
        -- assigned a real 5-hour session.
        WHERE w.OrganizationUuid IS NOT NULL
          AND w.EmailAddress IS NOT NULL
    ),
    SessionChain AS
    (
        -- Anchor member: the first request per (OrganizationUuid,
        -- EmailAddress) opens SessionSeq 1, anchored on its own CreatedAt.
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

        -- Recursive member: walk one row forward at a time. Carry the
        -- SAME SessionAnchor/SessionSeq forward while this row still falls
        -- within [anchor, anchor + 5h]; otherwise this row becomes the new
        -- anchor and opens the next SessionSeq. The comparison is always
        -- against the session's anchor (s.SessionAnchor), never against the
        -- previous row's CreatedAt — that is what makes this a chained
        -- sequence of fixed 5-hour windows rather than a sliding gap-based
        -- island query.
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

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the view; no data is affected,
   dbo.ClaudeTokenUsage, dbo.RateConfig, and dbo.vw_ClaudeTokenUsageWeighted
   are untouched.

   IF OBJECT_ID(N'dbo.vw_ClaudeTokenUsageSessions', N'V') IS NOT NULL
       DROP VIEW dbo.vw_ClaudeTokenUsageSessions;
   ============================================================================= */
