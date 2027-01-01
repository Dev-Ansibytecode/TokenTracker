/* =============================================================================
   Migration : 004_add_subscription_columns
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Capture the developer's Claude subscription context on every
               tracked turn, so usage can be broken down by plan and by
               organization:
                 - SubscriptionType : plan tier, e.g. 'pro', 'max'
                 - OrganizationUuid : org identifier (UUID string)
   Created   : 2026-08-19
   Idempotent: Yes — safe to re-run. Rollback script at the bottom.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\004_add_subscription_columns.sql

   Why both columns are NULLable
   -----------------------------
   The values are read from the developer's local Claude credentials at hook
   run time. Some environments (CI, fresh machines, API-key-only setups) have
   no such file. Token tracking is telemetry and must never fail or block a
   turn because subscription metadata is unavailable, so both columns accept
   NULL and neither has a DEFAULT. NULL means "not determinable at insert
   time", which is a meaningful distinct state from any placeholder string.

   Adding them as NULL with no default is also metadata-only in SQL Server —
   no table rewrite, no blocking scan, regardless of row count.

   Why no index on either column
   -----------------------------
   Both are descriptive attributes, not query predicates. Every current
   reporting shape groups or filters on Username, CommandType, IpAddress,
   SessionId, or the CreatedAt range — all already covered by the five
   indexes from migration 003. Cardinality here is very low (a handful of
   plans, a handful of orgs), so a nonclustered index on either would not be
   selective enough for the optimizer to seek anyway. Indexes cost write
   throughput on an append-only, insert-heavy telemetry table
   (database-indexing-queries.md: remove/avoid unused indexes).

   If a "usage by plan over time" report is added later, the right move is a
   composite (SubscriptionType, CreatedAt DESC) INCLUDE (InputTokens,
   OutputTokens) index at that point — not a speculative one now.

   Privacy note
   ------------
   Only the plan tier and the organization identifier are stored. The hook
   must NOT read, log, or insert the OAuth token, API key, refresh token, or
   any other secret from the credentials file. Those never belong in this
   table or in any log line.

   Sizing
   ------
   SubscriptionType NVARCHAR(50)  — plan slugs are short; 50 leaves ample room
                                    for future tiers without NVARCHAR(MAX).
   OrganizationUuid NVARCHAR(100) — a canonical UUID is 36 chars; 100 absorbs
                                    prefixed or braced variants. Kept as a
                                    string (not UNIQUEIDENTIFIER) so a
                                    non-canonical value from the credentials
                                    file is stored as-is instead of throwing
                                    a conversion error and failing the insert.
   ============================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
-- ANSI defaults, kept explicit so the script behaves identically under
-- sqlcmd, SSMS, and any client driver.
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
   Column: dbo.ClaudeTokenUsage.SubscriptionType
   Claude plan tier in effect for the turn, e.g. 'pro', 'max'. NULL when the
   local credentials file was absent or unreadable at hook run time.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'SubscriptionType'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD SubscriptionType NVARCHAR(50) NULL;
END;
GO

/* -----------------------------------------------------------------------------
   Column: dbo.ClaudeTokenUsage.OrganizationUuid
   Claude organization identifier (UUID string) the turn was billed against.
   NULL when the local credentials file was absent or unreadable.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'OrganizationUuid'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD OrganizationUuid NVARCHAR(100) NULL;
END;
GO

/* -----------------------------------------------------------------------------
   Insert contract after this migration
   ------------------------------------
   Supplied by the app (10 columns):
       Username, IpAddress, MachineName, SessionId, CommandType, Model,
       InputTokens, OutputTokens, SubscriptionType, OrganizationUuid
   Server-generated (never inserted):
       Id (IDENTITY), TotalTokens (computed), CreatedAt (DEFAULT, IST)

   Existing 8-column INSERT statements remain valid — both new columns are
   NULLable, so an older hook build keeps working and simply records NULLs.
   ----------------------------------------------------------------------------- */

/* =============================================================================
   ROLLBACK (Down) — run manually only.
   Drops both columns and the subscription data captured in them. No other
   column, index, or row is affected.

   IF EXISTS (SELECT 1 FROM sys.columns
              WHERE name = N'SubscriptionType'
                AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
       ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN SubscriptionType;

   IF EXISTS (SELECT 1 FROM sys.columns
              WHERE name = N'OrganizationUuid'
                AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
       ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN OrganizationUuid;
   ============================================================================= */
