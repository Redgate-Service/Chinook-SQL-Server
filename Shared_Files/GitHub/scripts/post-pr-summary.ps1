# Posts the migration summary onto the pull request that triggered this run, as a PR comment.
# If an earlier run already posted one (found by the hidden marker below), that comment is
# UPDATED in place - so a PR that gets several pushes still ends up with a single, current summary
# rather than a pile of stale ones.
#
# A comment is used rather than the PR description because the description is the author's own text.
#
# GitHub PR comments have no "active/closed" status like Azure DevOps threads, so the summary
# instead opens with a status line ("Needs attention" / "Clean").
#
# Needs GITHUB_TOKEN (passed in as GH_TOKEN) with "pull-requests: write" permission - granted in the
# workflow's permissions block. PR_NUMBER, GITHUB_API_URL and GITHUB_REPOSITORY come from the workflow.

param(
  [Parameter(Mandatory=$true)] [string]$FactsFile,
  [string]$ChangesFile,
  [string]$PushNote # e.g. "A migration script was generated and committed to this branch (abc1234)."
)

$marker = "<!-- flyway-ai-pr-summary -->"
$facts = Get-Content -Raw -Path $FactsFile | ConvertFrom-Json
$changes = if ($ChangesFile -and (Test-Path $ChangesFile)) { Get-Content -Raw -Path $ChangesFile | ConvertFrom-Json } else { $null }

function ConvertTo-Bullets($items, $emptyText) {
  if ($items -and @($items).Count -gt 0) { return ((@($items) | ForEach-Object { "- $_" }) -join "`n") }
  return $emptyText
}

# --- Build the comment body: AI opinion first, then what Flyway itself verified ---
$modeLine = switch ($facts.mode) {
  "generated" { "**What happened:** your schema model change had no migration script yet, so one was generated from it. $PushNote" }
  "existing"  { "**What happened:** a migration script for this change was already in the branch, so nothing was generated - it was reviewed and shadow-tested as written." }
  default     { "" }
}
$shadowLine = if ($null -eq $facts.shadowTestPassed) { "Shadow database test: not run" }
              elseif ($facts.shadowTestPassed) { "Shadow database test: **passed** - all migrations apply cleanly to a rebuilt shadow database." }
              else { "Shadow database test: **FAILED** - see the issues below." }

$sections = New-Object System.Collections.Generic.List[string]
$sections.Add($marker)
$sections.Add("## Flyway AI migration review")
$needsAttention = ($facts.status -eq "issues_found" -or $facts.hasDestructiveChanges)
$sections.Add($(if ($needsAttention) { "**Status: :warning: Needs attention** - resolve or acknowledge the items below before merging." } else { "**Status: :white_check_mark: Clean**" }))
$sections.Add("**Quick summary:** $($facts.quickSummary)")
if ($modeLine) { $sections.Add($modeLine) }
if ($facts.prWarnings -and @($facts.prWarnings).Count -gt 0) {
  $sections.Add("**:warning: Branch warnings:**`n$(ConvertTo-Bullets $facts.prWarnings '')")
}
if ($facts.hasDestructiveChanges) {
  $sections.Add("**:warning: Contains a destructive change (drop):**`n$(ConvertTo-Bullets $facts.destructiveChanges '')")
}
$sections.Add("---`n**AI viability assessment** (professional opinion, not a fact - weigh it, don't just trust it):`n`n$($facts.viabilityAssessment)")
$sections.Add("---`n**Verified by Flyway** (unbiased - straight from the Flyway MCP tool calls, not the AI's own narration):`n`n**Objects added/changed/dropped:**`n$(ConvertTo-Bullets $facts.changes '- (none)')`n`n$shadowLine`n`n**Code review ($($facts.rulesChecked) rules checked):**`n$(ConvertTo-Bullets $facts.issues '- No issues or warnings found.')`n`n**Migration file(s):** $(@($facts.migrationFiles) -join ', ')")
$sections.Add("---`n**AI run stats:** $($facts.runStats.numTurns) turns, $($facts.runStats.durationSeconds)s, `$$($facts.runStats.totalCostUsd)`n$($facts.runStats.modelSummary)")
$sections.Add("_Updated on every push to this branch. Please review before completing the PR - nothing is merged automatically._")
$content = $sections -join "`n`n"

# --- Find an existing summary comment, then update it or create one ---
$prId = $env:PR_NUMBER
$repoApi = "$($env:GITHUB_API_URL)/repos/$($env:GITHUB_REPOSITORY)"
$headers = @{
  Authorization          = "Bearer $($env:GH_TOKEN)"
  Accept                 = "application/vnd.github+json"
  "X-GitHub-Api-Version" = "2022-11-28"
}
$body = @{ body = $content } | ConvertTo-Json

$existing = $null
$page = 1
do {
  $comments = @(Invoke-RestMethod -Uri "$repoApi/issues/$prId/comments?per_page=100&page=$page" -Headers $headers -Method Get)
  $existing = $comments | Where-Object { $_.body -and $_.body.StartsWith($marker) } | Select-Object -First 1
  $page++
} while (-not $existing -and $comments.Count -eq 100)

if ($existing) {
  Invoke-RestMethod -Uri "$repoApi/issues/comments/$($existing.id)" -Headers $headers -Method Patch -Body $body -ContentType "application/json; charset=utf-8" | Out-Null
  Write-Host "Updated the existing summary comment on PR #$prId (comment $($existing.id))."
} else {
  $created = Invoke-RestMethod -Uri "$repoApi/issues/$prId/comments" -Headers $headers -Method Post -Body $body -ContentType "application/json; charset=utf-8"
  Write-Host "Posted a new summary comment on PR #$prId (comment $($created.id))."
}
