/* =============================================================================
   Admin script : admin_grant_and_apply_009
   Database     : TokenUsageTracker
   Run as       : an ADMIN login (sysadmin or db_owner on TokenUsageTracker) —
                  NOT TokenTrackerUsr, which cannot grant its own roles.

   What this does, in order:
     1. Temporarily grants db_ddladmin to TokenTrackerUsr (needed to create
        the table — it normally only has db_datareader/db_datawriter).
     2. Applies migration 009: creates dbo.RateConfig and seeds one row per
        current model (see 009_create_rate_config.sql for the full
        rationale on multipliers, defaults, and the missing-row fallback
        decision).
     3. Revokes db_ddladmin from TokenTrackerUsr again.

   Safe to run more than once (every step is guarded).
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
   Step 2. Create dbo.RateConfig and seed it.
   ----------------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.RateConfig', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.RateConfig
    (
        Model NVARCHAR(100) NOT NULL,
        InputMultiplier DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_RateConfig_InputMultiplier DEFAULT (1.0),
        OutputMultiplier DECIMAL(9,4) NOT NULL,
        CacheCreationMultiplier DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_RateConfig_CacheCreationMultiplier DEFAULT (1.25),
        CacheReadMultiplier DECIMAL(9,4) NOT NULL
            CONSTRAINT DF_RateConfig_CacheReadMultiplier DEFAULT (0.1),
        CreatedAt DATETIME2(7) NOT NULL
            CONSTRAINT DF_RateConfig_CreatedAt DEFAULT (SYSUTCDATETIME()),
        UpdatedAt DATETIME2(7) NULL,

        CONSTRAINT PK_RateConfig PRIMARY KEY CLUSTERED (Model),
        CONSTRAINT CK_RateConfig_Model CHECK (LEN(Model) > 0),
        CONSTRAINT CK_RateConfig_InputMultiplier CHECK (InputMultiplier >= 0),
        CONSTRAINT CK_RateConfig_OutputMultiplier CHECK (OutputMultiplier >= 0),
        CONSTRAINT CK_RateConfig_CacheCreationMultiplier CHECK (CacheCreationMultiplier >= 0),
        CONSTRAINT CK_RateConfig_CacheReadMultiplier CHECK (CacheReadMultiplier >= 0)
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-5')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-opus-5', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-4-8')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-opus-4-8', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-4-7')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-opus-4-7', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-opus-4-6')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-opus-4-6', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-sonnet-5')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-sonnet-5', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-sonnet-4-6')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-sonnet-4-6', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-haiku-4-5')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-haiku-4-5', 5.0);
GO
IF NOT EXISTS (SELECT 1 FROM dbo.RateConfig WHERE Model = N'claude-fable-5')
    INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'claude-fable-5', 5.0);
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
   Verify — seeded rows and TokenTrackerUsr's roles.
   ----------------------------------------------------------------------------- */
SELECT Model, InputMultiplier, OutputMultiplier, CacheCreationMultiplier,
       CacheReadMultiplier, CreatedAt, UpdatedAt
FROM dbo.RateConfig
ORDER BY Model;
GO

SELECT dp.name AS RoleName
FROM sys.database_role_members drm
JOIN sys.database_principals dp ON drm.role_principal_id = dp.principal_id
JOIN sys.database_principals mp ON drm.member_principal_id = mp.principal_id
WHERE mp.name = 'TokenTrackerUsr';
GO
