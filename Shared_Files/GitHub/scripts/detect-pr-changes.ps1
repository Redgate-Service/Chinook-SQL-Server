# Works out, with plain git (no AI), what this pull request has changed and therefore which path
# the pipeline should take. Compares the PR's source branch to the point it branched from the
# target branch (three-dot diff), so changes already on the target branch are never counted.
#
#   generate       - the PR changes schema-model/. The AI diffs migrations against the schema model:
#                    anything missing gets a generated script, anything already covered is just reviewed.
#   migration_only - the PR adds/edits migration scripts but leaves schema-model/ alone. We do NOT
#                    generate here (a diff would try to "undo" the hand-written script) - review only,
#                    plus a warning that the schema model wasn't updated.
#   nothing        - neither folder changed, nothing for this pipeline to do.
#
# Everything is written to one JSON file (same approach as facts.json) so later steps can read it
# back safely, plus PR_SCENARIO as an env variable (GITHUB_ENV) because step if: conditions can only see variables.

$target = $env:PR_TARGET_BRANCH -replace '^refs/heads/', ''
if (-not $target) {
  Write-Host "::error::PR_TARGET_BRANCH is empty - this workflow must be started by a pull_request event, not run manually."
  exit 1
}

# Re-run guard: a push made with the workflow's own GITHUB_TOKEN doesn't start a new run, but a push
# made with any other credential (e.g. a PAT) runs the workflow again on that new commit. If the branch's latest commit is the bot's own, the previous run already
# reviewed and shadow-tested exactly these files and posted the summary - repeating the AI steps would
# add nothing. A later push by the author makes THEIR commit the latest, so it runs normally again.
$lastAuthor = (git log -1 --format=%ae 2>$null)
if ($env:BOT_EMAIL -and $lastAuthor -eq $env:BOT_EMAIL) {
  Write-Host "Latest commit on this branch is the Flyway AI bot's own ($lastAuthor) - the previous run already reviewed and tested it. Skipping."
  Add-Content -Path $env:GITHUB_ENV -Value "PR_SCENARIO=nothing" -Encoding utf8
  exit 0
}

# Parses `git diff --name-status` output into @{ Status; Path } (rename lines use the new path).
# --relative keeps paths relative to the project folder (migrations/..., not SqlServer/migrations/...).
function Get-ChangedFiles($range, $pathspec) {
  $lines = git diff --name-status --relative $range -- $pathspec 2>$null
  foreach ($line in $lines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $cols = $line -split "`t"
    [PSCustomObject]@{ Status = $cols[0].Substring(0, 1); Path = $cols[-1] }
  }
}
$statusWords = @{ A = "Added"; M = "Modified"; D = "Deleted"; R = "Renamed"; C = "Copied" }

$schemaChanges = @(Get-ChangedFiles "origin/$target...HEAD" "schema-model")
# Only real migration scripts - ignores Chinook.bak, afterClean.sql and similar files in the folder.
$migrationChanges = @(Get-ChangedFiles "origin/$target...HEAD" "migrations" | Where-Object {
  $_.Status -ne "D" -and $_.Path -match '^migrations/[VURB][^/]*\.sql$'
})

$scenario = if ($schemaChanges.Count -gt 0) { "generate" }
            elseif ($migrationChanges.Count -gt 0) { "migration_only" }
            else { "nothing" }

$warnings = New-Object System.Collections.Generic.List[string]

if ($scenario -eq "migration_only") {
  $warnings.Add("This PR changes migration scripts but not schema-model/. The schema model should be updated alongside every migration or it will drift - no script was generated.")
}

# Version collision check: a migration added on the target branch since this branch was cut may
# already own the version number this PR uses. Flyway would only catch that at deploy time.
$targetMigrations = @(Get-ChangedFiles "HEAD...origin/$target" "migrations" | Where-Object { $_.Status -eq "A" -and $_.Path -match '^migrations/[VU]' })
if ($targetMigrations.Count -gt 0) {
  $targetVersions = $targetMigrations | ForEach-Object { if ((Split-Path $_.Path -Leaf) -match '^[VU]([\d.]+)__') { $Matches[1] } }
  $prVersions = $migrationChanges | Where-Object { $_.Status -eq "A" } | ForEach-Object { if ((Split-Path $_.Path -Leaf) -match '^[VU]([\d.]+)__') { $Matches[1] } }
  $clash = @($prVersions | Where-Object { $targetVersions -contains $_ } | Select-Object -Unique)
  if ($clash.Count -gt 0) {
    $warnings.Add("Migration version(s) $($clash -join ', ') already exist on $target - update this branch from $target and regenerate to get the next free version number.")
  } else {
    $warnings.Add("$target has $($targetMigrations.Count) newer migration script(s) than this branch. No version clash yet, but merge $target into this branch before completing the PR.")
  }
}

$changes = [PSCustomObject]@{
  scenario           = $scenario
  targetBranch       = $target
  schemaModelChanges = @($schemaChanges | ForEach-Object { "$($statusWords[$_.Status]) $($_.Path -replace '^schema-model/', '')" })
  migrationFiles     = @($migrationChanges | ForEach-Object { $_.Path })
  warnings           = @($warnings)
}
$changesFile = "$env:RUNNER_TEMP\pr-changes.json"
$changes | ConvertTo-Json -Depth 4 | Set-Content -Path $changesFile -Encoding utf8

Write-Host "Scenario: $scenario"
Write-Host "Schema model files changed in this PR: $($schemaChanges.Count)"
$schemaChanges | ForEach-Object { Write-Host "  $($statusWords[$_.Status]) $($_.Path)" }
Write-Host "Migration scripts added/changed in this PR: $($migrationChanges.Count)"
$migrationChanges | ForEach-Object { Write-Host "  $($_.Path)" }
foreach ($w in $warnings) { Write-Host "::warning::$w" }

Add-Content -Path $env:GITHUB_ENV -Value "PR_SCENARIO=$scenario" -Encoding utf8
Add-Content -Path $env:GITHUB_ENV -Value "PR_CHANGES_FILE=$changesFile" -Encoding utf8
# Migration file names for the AI prompt (review_code takes one script at a time, so it needs them named).
Add-Content -Path $env:GITHUB_ENV -Encoding utf8 -Value "PR_MIGRATION_FILES=$(($migrationChanges | ForEach-Object { $_.Path }) -join ', ')"
