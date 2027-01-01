/* =============================================================================
   Migration : 002_add_created_at_ist
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Add a read-time display convenience column, CreatedAtIst, that
               renders the existing UTC CreatedAtUtc value in India Standard
               Time. Storage stays UTC-only.
   Created   : 2026-08-19
   Idempotent: Yes — safe to re-run. Rollback script at the bottom.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\002_add_created_at_ist.sql

   Why a computed column and not a stored IST column
   -------------------------------------------------
   Every persisted timestamp is UTC at this point. CreatedAtUtc remains the single source of
   truth and the only value ever written. CreatedAtIst stores nothing — it is
   evaluated from CreatedAtUtc at read time, so it can never drift, can never
   be inserted into, and can never become a second, conflicting "truth".
   All filtering, sorting, and aggregation must continue to use CreatedAtUtc.

   Why NOT PERSISTED and not indexed
   ---------------------------------
   Same reason as the existing TotalTokens computed column in migration 001:
   a PERSISTED or indexed computed column forces every INSERT to run with
   QUOTED_IDENTIFIER ON and ANSI_NULLS ON. sqlcmd defaults those OFF, which
   silently breaks the sqlcmd fallback insert path of
   early hook versions. Non-persisted keeps that contract
   intact. AT TIME ZONE is also non-deterministic with respect to the OS time
   zone registry, so it is not a valid persistence/index key anyway.

   Why DATETIMEOFFSET and not DATETIME2
   ------------------------------------
   AT TIME ZONE yields DATETIMEOFFSET(7), which carries the +05:30 offset in
   the displayed value. Left uncast, the column is self-labelling: a reader
   sees "+05:30" and cannot mistake it for another UTC column. Casting it down
   to DATETIME2 would produce a bare local wall-clock value indistinguishable
   from CreatedAtUtc at a glance — the exact confusion this column exists to
   remove.

   Handling of the source column
   -----------------------------
   CreatedAtUtc is DATETIME2(7), which is time-zone-unaware, so it is first
   anchored with AT TIME ZONE 'UTC' (this only labels it, it shifts nothing)
   and then converted with a second AT TIME ZONE to 'India Standard Time'.
   The 'India Standard Time' Windows zone observes no DST, so the offset is a
   constant +05:30.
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
   Column: dbo.ClaudeTokenUsage.CreatedAtIst
   Display-only projection of CreatedAtUtc into India Standard Time (UTC+05:30).
   Derived, never stored, never written by any client.
   ----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE name = N'CreatedAtIst'
                 AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
        ADD CreatedAtIst AS (CreatedAtUtc AT TIME ZONE 'UTC' AT TIME ZONE 'India Standard Time');
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only. Drops the computed column.
   No data is lost: the column stores nothing, CreatedAtUtc is untouched.

   IF EXISTS (SELECT 1 FROM sys.columns
              WHERE name = N'CreatedAtIst'
                AND object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage'))
       ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN CreatedAtIst;
   ============================================================================= */
