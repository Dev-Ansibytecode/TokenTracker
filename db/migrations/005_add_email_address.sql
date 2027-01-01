/* =============================================================================
   Migration : 005_add_email_address
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Capture the developer's Claude account email on every tracked
               turn, so usage can be attributed to a specific person rather
               than just an OS username (which can differ from the account
               identity, e.g. shared machines or generic local logins).
   Created   : 2026-08-19
   Idempotent: Yes — safe to re-run. Rollback script at the bottom.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\005_add_email_address.sql

   Why NULLable, no default
   -------------------------
   Read from the developer's local Claude account config at hook run time.
   Some environments have no such file (CI, fresh machines, API-key-only
   setups). Token tracking must never fail or block a turn because this
   metadata is unavailable, so the column accepts NULL and has no DEFAULT.

   Why no index
   ------------
   Not part of any current reporting query shape (Username, CommandType,
   IpAddress, SessionId, CreatedAt range already cover reporting via the
   migration 003 indexes). If per-person reporting by email becomes a
   query pattern later, the right move is a composite index at that point,
   not a speculative one now.

   Privacy note
   ------------
   This column stores a real person's email address — personal data under
   GDPR. Scope access to this table accordingly; this is the most directly
   identifying field in the table (more so than Username/IpAddress).

   Sizing
   ------
   NVARCHAR(320) — RFC 5321 maximum email address length.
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
   Column: dbo.ClaudeTokenUsage.EmailAddress
   Claude account email for the turn. NULL when the local account config was
   absent or unreadable at hook run time.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'EmailAddress'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD EmailAddress NVARCHAR(320) NULL;
END;
GO

/* -----------------------------------------------------------------------------
   Insert contract after this migration
   ------------------------------------
   Supplied by the app (11 columns):
       Username, IpAddress, MachineName, SessionId, CommandType, Model,
       InputTokens, OutputTokens, SubscriptionType, OrganizationUuid,
       EmailAddress
   Server-generated (never inserted):
       Id (IDENTITY), TotalTokens (computed), CreatedAt (DEFAULT, IST)

   Existing 10-column INSERT statements remain valid — the new column is
   NULLable, so an older hook build keeps working and simply records NULL.
   ----------------------------------------------------------------------------- */

/* =============================================================================
   ROLLBACK (Down) — run manually only.
   Drops the column and the email data captured in it. No other column,
   index, or row is affected.

   IF EXISTS (SELECT 1 FROM sys.columns
              WHERE name = N'EmailAddress'
                AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
       ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN EmailAddress;
   ============================================================================= */
