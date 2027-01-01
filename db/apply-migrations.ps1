<#
.SYNOPSIS
  Creates the TokenUsageTracker database and applies every migration in order.

.DESCRIPTION
  For new installations only. It stops if the usage table already exists,
  because migration 003 clears data on a half-migrated database. To upgrade an
  existing installation, apply just the newer files yourself.

  Uses your Windows login, or -Username with the password in the SQLCMDPASSWORD
  environment variable. That login must be able to create databases and logins.

.PARAMETER ReaderPassword
  Password for the SELECT-only TokenTrackerReader login the dashboard uses.

.PARAMETER WriterPassword
  Optional. Also creates TokenTrackerWriter, the read/write login for the API.

.EXAMPLE
  .\apply-migrations.ps1 -Server '(localdb)\MSSQLLocalDB'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $Server,
    [Parameter(Mandatory = $true)] [securestring] $ReaderPassword,
    [securestring] $WriterPassword,
    [string] $Username,
    [switch] $TrustServerCertificate
)

$ErrorActionPreference = 'Stop'
$database = 'TokenUsageTracker'

if (-not (Get-Command sqlcmd -ErrorAction SilentlyContinue)) {
    throw 'sqlcmd was not found in PATH. Install the SQL Server command-line tools first.'
}

$connection = @('-S', $Server, '-b')
if ($Username) { $connection += @('-U', $Username) } else { $connection += '-E' }
if ($TrustServerCertificate) { $connection += '-C' }

# SQL string literal: doubles any single quote in the password.
function ConvertTo-SqlLiteral([securestring] $Value) {
    $plain = [System.Net.NetworkCredential]::new('', $Value).Password
    return "N'" + $plain.Replace("'", "''") + "'"
}

# Passwords go through stdin, so they never reach a file or a process list.
function Invoke-Sql([string] $Sql, [string] $Db, [string] $Step) {
    $output = $Sql | & sqlcmd @connection -d $Db
    if ($LASTEXITCODE -ne 0) { throw "$Step failed:`n$($output -join "`n")" }
    return $output
}

Invoke-Sql "IF DB_ID(N'$database') IS NULL CREATE DATABASE [$database];`nGO" 'master' 'Create database' | Out-Null

$exists = Invoke-Sql "SET NOCOUNT ON; IF OBJECT_ID(N'dbo.ClaudeTokenUsage') IS NOT NULL PRINT 'ALREADY_INSTALLED';`nGO" $database 'Check database'
if ($exists -match 'ALREADY_INSTALLED') {
    throw "$database already contains the usage table. This script is for new installations only."
}

Get-ChildItem (Join-Path $PSScriptRoot 'migrations') -Filter '0*.sql' | Sort-Object Name | ForEach-Object {
    if ($_.Name -like '013_*') {
        $sql = [System.IO.File]::ReadAllText($_.FullName).Replace("N'CHANGE_ME_STRONG_PASSWORD'", (ConvertTo-SqlLiteral $ReaderPassword))
        Invoke-Sql $sql $database $_.Name | Out-Null
    } else {
        $output = & sqlcmd @connection -d $database -i $_.FullName
        if ($LASTEXITCODE -ne 0) { throw "$($_.Name) failed:`n$($output -join "`n")" }
    }
    Write-Host "Applied $($_.Name)"
}

if ($WriterPassword) {
    Invoke-Sql @"
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'TokenTrackerWriter')
    CREATE LOGIN TokenTrackerWriter WITH PASSWORD = $(ConvertTo-SqlLiteral $WriterPassword), CHECK_POLICY = ON;
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'TokenTrackerWriter')
    CREATE USER TokenTrackerWriter FOR LOGIN TokenTrackerWriter;
ALTER ROLE db_datareader ADD MEMBER TokenTrackerWriter;
ALTER ROLE db_datawriter ADD MEMBER TokenTrackerWriter;
GO
"@ $database 'Create TokenTrackerWriter' | Out-Null
    Write-Host 'Created TokenTrackerWriter'
}

Write-Host "Done. $database is ready on $Server." -ForegroundColor Green
