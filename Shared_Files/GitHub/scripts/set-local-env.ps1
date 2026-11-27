# One-time setup: stores the workflow settings as environment variables on THIS machine (the
# self-hosted runner), so nothing sensitive ever needs to be added to GitHub as a repository secret.
# Run it from an elevated PowerShell prompt (Machine scope needs admin), e.g.
#
#   .\set-local-env.ps1                                  # global + SqlServer Build/Test/Prod
#   .\set-local-env.ps1 -DatabaseType SqlServer -Stages Build
#   .\set-local-env.ps1 -Scope User                      # no admin - but must be run AS the runner's service account
#
# Press Enter at any prompt to leave that value unchanged. Enter a single "-" to clear it.
# Usernames/passwords can stay blank for Windows Integrated Security (the default in flyway.toml).
# Workflows read these through import-local-env.ps1 - see that file for the full list.

param(
  [string]$DatabaseType = "SqlServer",
  [string[]]$Stages = @("Build", "Test", "Prod"),
  [ValidateSet("Machine", "User")] [string]$Scope = "Machine",
  [switch]$SkipGlobal
)

if ($Scope -eq "Machine") {
  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  if (-not $isAdmin) { throw "Machine scope needs an elevated (Run as administrator) PowerShell prompt - or use -Scope User while logged in as the runner's service account." }
}

function Read-Setting($name, [switch]$Secret) {
  $current = [Environment]::GetEnvironmentVariable($name, $Scope)
  $state = if ($current) { "currently set" } else { "not set" }
  if ($Secret) {
    $secure = Read-Host -AsSecureString "$name [$state]"
    $value = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
  } else {
    $shown = if ($current) { "current: $current" } else { $state }
    $value = Read-Host "$name [$shown]"
  }
  if ($value -eq "-") {
    [Environment]::SetEnvironmentVariable($name, $null, $Scope)
    Write-Host "  cleared"
  } elseif ($value) {
    [Environment]::SetEnvironmentVariable($name, $value, $Scope)
    Write-Host "  saved"
  }
}

if (-not $SkipGlobal) {
  Write-Host "`n--- Global (equivalent of the ADO 'ChinookGlobal' variable group) ---"
  Read-Setting "FLYWAY_EMAIL"
  Read-Setting "FLYWAY_TOKEN" -Secret
  Read-Setting "FLYWAY_AUTH_DISABLED"
  Read-Setting "FLYWAY_CLI_INSTALL"
}

foreach ($stage in $Stages) {
  $prefix = "$($DatabaseType)_$($stage)".ToUpper()
  Write-Host "`n--- $prefix (equivalent of the ADO '$($DatabaseType)_$stage' variable group) ---"
  Read-Setting "${prefix}_TARGET_DATABASE_USERNAME"
  Read-Setting "${prefix}_TARGET_DATABASE_PASSWORD" -Secret
  if ($stage -ne "Build" -or $DatabaseType -eq "SqlServer") { # The SqlServer build workflow's tSQLt steps use the REPORT_* login too
    Read-Setting "${prefix}_REPORT_DATABASE_USERNAME"
    Read-Setting "${prefix}_REPORT_DATABASE_PASSWORD" -Secret
  }
  Read-Setting "${prefix}_CUSTOM_PARAMS"
}

Write-Host "`nDone. Workflows read the $Scope scope directly, so the runner service doesn't need restarting."
