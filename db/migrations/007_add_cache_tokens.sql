/* =============================================================================
   Migration : 007_add_cache_tokens
   Database  : TokenUsageTracker
   Purpose   : Capture real token consumption, not just the "fresh" input
               delta. Claude Code caches most of the conversation context
               (system prompt, tools, prior turns), so the API's plain
               InputTokens field is usually tiny (often single digits) even
               on turns that consumed hundreds of thousands of tokens via
               the cache. The true cost-relevant fields are:
                 - CacheCreationInputTokens : new content written to cache
                                              (priced higher than a plain
                                              input token)
                 - CacheReadInputTokens     : previously cached content read
                                              back (priced much lower)
               Kept as separate columns rather than folded into InputTokens
               because they have different per-token pricing - collapsing
               them would make cost analysis impossible later.
   Created   : 2026-08-20
   Idempotent: Yes - safe to re-run. Rollback note at the bottom.

   Apply (local):
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\007_add_cache_tokens.sql

   Apply (server, SQL auth):
     sqlcmd -S <server>,<port> -d TokenUsageTracker -U TokenTrackerUsr -P <password> ^
            -i db\migrations\007_add_cache_tokens.sql

   Both new columns are NOT NULL DEFAULT 0: the usage object always carries
   these fields (0 when caching wasn't used for that turn), so there is no
   "not determinable" state to represent, unlike SubscriptionType/EmailAddress
   which depend on an optional local file.

   TotalTokens is dropped and recreated to sum all four token fields, so it
   now reflects real consumption instead of just InputTokens + OutputTokens.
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

/* -----------------------------------------------------------------------------
   Step 1. Drop TotalTokens - it must be recreated with the new formula, and
   SQL Server won't let you add columns it would need to reference while the
   old computed definition still exists in place of the new one.
   ----------------------------------------------------------------------------- */
IF EXISTS (SELECT 1 FROM sys.columns
           WHERE name = N'TotalTokens'
             AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
    ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN TotalTokens;
GO

/* -----------------------------------------------------------------------------
   Step 2. Add the two cache-token columns.
   ----------------------------------------------------------------------------- */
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

/* -----------------------------------------------------------------------------
   Step 3. Recreate TotalTokens summing all four token fields.
   Non-persisted, same reasoning as before: a persisted/indexed computed
   column forces QUOTED_IDENTIFIER/ANSI_NULLS ON for every DML client, which
   broke the sqlcmd fallback insert path previously.
   ----------------------------------------------------------------------------- */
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
   Insert contract after this migration
   ------------------------------------
   Supplied by the app (12 columns):
       Username, IpAddress, MachineName, SessionId, CommandType, Model,
       InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
       OrganizationUuid, EmailAddress
   Server-generated (never inserted):
       Id (IDENTITY), TotalTokens (computed), CreatedAt (DEFAULT, IST)
   ----------------------------------------------------------------------------- */

/* =============================================================================
   ROLLBACK (Down) - run manually only. Restores the old TotalTokens formula
   and drops the two new columns; historical cache-token data is lost.

   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN TotalTokens;
   ALTER TABLE dbo.ClaudeTokenUsage DROP CONSTRAINT DF_ClaudeTokenUsage_CacheCreationInputTokens;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CacheCreationInputTokens;
   ALTER TABLE dbo.ClaudeTokenUsage DROP CONSTRAINT DF_ClaudeTokenUsage_CacheReadInputTokens;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CacheReadInputTokens;
   ALTER TABLE dbo.ClaudeTokenUsage ADD TotalTokens AS (InputTokens + OutputTokens);
   ============================================================================= */
