/* =============================================================================
   Migration : 012_add_source_column
   Database  : TokenUsageTracker
   Target    : SQL Server / LocalDB
   Purpose   : Adds dbo.ClaudeTokenUsage.Source, so a CLI-hook row can be told
               apart from a browser row in the same table.
   Idempotent: Yes — safe to re-run.

   Apply:
     sqlcmd -S "(localdb)\MSSQLLocalDB" -d TokenUsageTracker -E ^
            -i db\migrations\012_add_source_column.sql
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

IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID(N'dbo.ClaudeTokenUsage') AND name = N'Source')
BEGIN
    ALTER TABLE dbo.ClaudeTokenUsage
    ADD Source NVARCHAR(40) NOT NULL
        CONSTRAINT DF_ClaudeTokenUsage_Source DEFAULT (N'cli'),
        CONSTRAINT CK_ClaudeTokenUsage_Source CHECK (Source = N'browser' OR Source = N'cli');
END;
GO

/* =============================================================================
   ROLLBACK (Down) — run manually only.

   ALTER TABLE dbo.ClaudeTokenUsage DROP CONSTRAINT CK_ClaudeTokenUsage_Source;
   ALTER TABLE dbo.ClaudeTokenUsage DROP CONSTRAINT DF_ClaudeTokenUsage_Source;
   ALTER TABLE dbo.ClaudeTokenUsage DROP COLUMN Source;
   ============================================================================= */
