# Loads this job's settings from environment variables set LOCALLY on the self-hosted runner machine,
# instead of from GitHub repository secrets/variables - so a fresh clone or fork of the repo needs no
# secrets copied into it. This is the GitHub equivalent of linking the ADO Library Variable Groups
# ("ChinookGlobal" and "SqlServer_Build" / "SqlServer_Test" / "SqlServer_Prod").
#
# Global variables (same name on the machine as in the job):
#   FLYWAY_EMAIL / FLYWAY_TOKEN  - Redgate PAT used by `flyway auth` (not needed if FLYWAY_AUTH_DISABLED=true)
#   FLYWAY_AUTH_DISABLED         - "true" to skip `flyway auth` (runner account already authenticated)
#   FLYWAY_CLI_INSTALL           - "true" to run the Flyway CLI install check step
#
# Per-environment variables (machine name = <PREFIX>_<NAME>, exported to the job as just <NAME>):
#   e.g. SQLSERVER_TEST_TARGET_DATABASE_PASSWORD -> TARGET_DATABASE_PASSWORD
#   TARGET_DATABASE_USERNAME / TARGET_DATABASE_PASSWORD - blank for Windows Integrated Security
#   REPORT_DATABASE_USERNAME / REPORT_DATABASE_PASSWORD - blank for Windows Integrated Security
#   CUSTOM_PARAMS                                       - optional extra Flyway parameters (e.g. -X)
#
# Each variable is looked up in the runner process first, then the Machine and User scopes of the
# registry - so a variable set with set-local-env.ps1 is picked up without restarting the runner service.
# Anything containing PASSWORD or TOKEN is masked in the log before it's exported.

param(
  [Parameter(Mandatory=$true)] [string]$Prefix # e.g. "SQLSERVER_BUILD" - normally "<DATABASETYPE>_<STAGE>"
)

$Prefix = $Prefix.ToUpper()
$globalNames = @("FLYWAY_EMAIL", "FLYWAY_TOKEN", "FLYWAY_AUTH_DISABLED", "FLYWAY_CLI_INSTALL")
$scopedNames = @("TARGET_DATABASE_USERNAME", "TARGET_DATABASE_PASSWORD", "REPORT_DATABASE_USERNAME", "REPORT_DATABASE_PASSWORD", "CUSTOM_PARAMS")

function Get-LocalValue($name) {
  foreach ($scope in "Process", "Machine", "User") {
    $value = [Environment]::GetEnvironmentVariable($name, $scope)
    if (-not [string]::IsNullOrEmpty($value)) { return $value }
  }
  return $null
}

function Export-JobVariable($name, $value) {
  if ($value -and $name -match 'PASSWORD|TOKEN') { Write-Host "::add-mask::$value" }
  # Delimiter syntax, so a value containing "=" or odd characters is still written safely.
  $delimiter = "EOF_$([guid]::NewGuid().ToString('N'))"
  Add-Content -Path $env:GITHUB_ENV -Encoding utf8 -Value "$name<<$delimiter`n$value`n$delimiter"
}

$report = New-Object System.Collections.Generic.List[string]

foreach ($name in $globalNames) {
  $value = Get-LocalValue $name
  if ($value) { Export-JobVariable $name $value }
  $report.Add(("  {0,-45} {1}" -f $name, $(if ($value) { "set" } else { "(not set)" })))
}

foreach ($name in $scopedNames) {
  $machineName = "${Prefix}_$name"
  $value = Get-LocalValue $machineName
  # Always export, even empty, so a value can't leak in from a different stage earlier in the job.
  Export-JobVariable $name $(if ($value) { $value } else { "" })
  $report.Add(("  {0,-45} {1}" -f $machineName, $(if ($value) { "set -> $name" } else { "(not set - blank)" })))
}

Write-Host "Local environment variables for this job (values are never printed):"
$report | ForEach-Object { Write-Host $_ }

if ((Get-LocalValue "FLYWAY_AUTH_DISABLED") -ne "true") {
  $missing = @("FLYWAY_EMAIL", "FLYWAY_TOKEN") | Where-Object { -not (Get-LocalValue $_) }
  if ($missing) {
    Write-Host "::error::$($missing -join ' and ') not set on the runner machine. Set them (see Shared_Files/GitHub/scripts/set-local-env.ps1), or set FLYWAY_AUTH_DISABLED=true if the runner account is already authenticated with Flyway."
    exit 1
  }
}
