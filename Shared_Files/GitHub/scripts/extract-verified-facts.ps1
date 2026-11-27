# Reads the GENERATE-phase transcript back and extracts the facts directly from each Flyway MCP
# tool's own return value, not from anything the agent said about them. See the "AI Agent - Create
# Migration Script (MCP)" and "Extract Verified Facts from Transcript" steps in the AI workflow
# template. This step only runs when the earlier capture phase (see extract-capture-facts.ps1)
# actually found and captured changes - CAPTURE_STATUS = "captured" - so it can assume there is
# something to generate; it exists to verify that generation + review actually completed.

if (-not (Test-Path "$env:CLAUDE_GENERATE_TRANSCRIPT_FILE")) {
  Write-Host "::error::Transcript file not found at $env:CLAUDE_GENERATE_TRANSCRIPT_FILE - the AI Agent step likely never ran or wrote nothing. Check that step's log directly."
  exit 1
}

function Get-ToolResultText($block) {
  if ($null -eq $block.content) { return $null }
  if ($block.content -is [string]) { return $block.content }
  $parts = @()
  foreach ($c in $block.content) {
    if ($c.text) { $parts += $c.text } elseif ($c -is [string]) { $parts += $c }
  }
  return ($parts -join "`n")
}

# Records each tool_use by id, then matches tool_result events back to their call.
$toolCalls = @{}   # tool_use id -> [PSCustomObject]@{ Name; Input }
$toolResults = @{} # short tool name -> List[ [PSCustomObject]@{ Parsed; Raw; Input } ]

Get-Content "$env:CLAUDE_GENERATE_TRANSCRIPT_FILE" | ForEach-Object {
  if ([string]::IsNullOrWhiteSpace($_)) { return }
  try { $evt = $_ | ConvertFrom-Json } catch { return }

  if ($evt.type -eq 'assistant' -and $evt.message.content) {
    foreach ($block in $evt.message.content) {
      if ($block.type -eq 'tool_use') {
        $toolCalls[$block.id] = [PSCustomObject]@{ Name = $block.name; Input = $block.input }
      }
    }
  } elseif ($evt.type -eq 'user' -and $evt.message.content) {
    foreach ($block in $evt.message.content) {
      if ($block.type -eq 'tool_result' -and $block.tool_use_id -and $toolCalls.ContainsKey($block.tool_use_id)) {
        $call = $toolCalls[$block.tool_use_id]
        $shortName = $call.Name -replace '^mcp__flyway__', ''
        $resultText = Get-ToolResultText $block
        $parsedResult = $null
        if ($resultText) { try { $parsedResult = $resultText | ConvertFrom-Json } catch {} }
        if (-not $toolResults.ContainsKey($shortName)) { $toolResults[$shortName] = New-Object System.Collections.Generic.List[object] }
        $toolResults[$shortName].Add([PSCustomObject]@{ Parsed = $parsedResult; Raw = $resultText; Input = $call.Input })
      }
    }
  }
}

$toolsCalledSummary = (($toolCalls.Values | ForEach-Object { $_.Name -replace '^mcp__flyway__', '' } | Select-Object -Unique) -join ', ')
if (-not $toolsCalledSummary) { $toolsCalledSummary = "(none)" }
Write-Host "Tools called this run: $toolsCalledSummary"

# --- PR mode: set by the pull-request workflow (GitHub-Flyway-CICD-Pipeline-AI-PR-Template.yml), empty for the original
# development-branch pipeline, which behaves exactly as before. In PR mode the schema model came
# from the author's branch, so a generate run can legitimately find "no differences" (the author
# already wrote the migration) and a review-only run never diffs at all. ---
$prMode = [bool]$env:PR_SCENARIO
$prChanges = $null
if ($prMode -and $env:PR_CHANGES_FILE -and (Test-Path $env:PR_CHANGES_FILE)) {
  $prChanges = Get-Content -Raw -Path $env:PR_CHANGES_FILE | ConvertFrom-Json
}
$prReviewOnly = ($env:PR_SCENARIO -eq 'migration_only')

# --- Diff results are the actual source of truth for "did anything change" ---
# Only create_diff_migrations feeds this: it's the diff actually passed as migrationsDiffId into
# generate_migrations, so it's the one true classification (Add/Edit/Drop) per object for what
# ended up in the generated script. create_diff_schema_model is a different comparison (dev DB vs
# schema model, used during capture) - mixing it in here previously caused the same object to show
# up twice with contradictory verbs (e.g. both "Add" and "Edit") since the two diffs answer
# different questions and can each legitimately classify the same object differently.
$diffResults = New-Object System.Collections.Generic.List[object]
if ($toolResults.ContainsKey('create_diff_migrations')) {
  foreach ($r in $toolResults['create_diff_migrations']) { $diffResults.Add($r) }
}

if ($diffResults.Count -eq 0 -and -not $prReviewOnly) {
  Write-Host "::error::create_diff_migrations was never called - the agent didn't actually diff migrations against the schema model, so there is nothing trustworthy to report. Tools called this run: $toolsCalledSummary"
  exit 1
}

# Multiple create_diff_migrations calls can occur in a run (e.g. re-diffed after a schema model
# update) - dedupe by id, falling back to name|type|change if a diff has no id.
$rawDifferences = New-Object System.Collections.Generic.List[object]
$seenDiffKeys = New-Object System.Collections.Generic.HashSet[string]
foreach ($d in $diffResults) {
  if ($d.Parsed.differences) {
    foreach ($diff in $d.Parsed.differences) {
      $diffKey = if ($diff.id) { $diff.id } else { "$($diff.name)|$($diff.type)|$($diff.change)" }
      if ($seenDiffKeys.Add($diffKey)) { $rawDifferences.Add($diff) }
    }
  }
}

# get_diff_details gives column-level detail, matched back by the diff's "id" (passed as "changeId").
$detailsByChangeId = @{}
if ($toolResults.ContainsKey('get_diff_details')) {
  foreach ($r in $toolResults['get_diff_details']) {
    $changeId = $r.Input.changeId
    if ($changeId -and $r.Parsed.text) { $detailsByChangeId[$changeId] = $r.Parsed.text }
  }
}

function Get-ChangeDetailLine($diff) {
  if (-not $diff.id -or -not $detailsByChangeId.ContainsKey($diff.id)) { return $null }
  $diffText = $detailsByChangeId[$diff.id]
  $bodyLines = ($diffText -split "`r?`n") | Where-Object { $_ -match '^[+-]' -and $_ -notmatch '^[+-]{3}' }
  if ($bodyLines.Count -eq 0) { return $null }
  $hasAdded = [bool]($bodyLines | Where-Object { $_.StartsWith('+') } | Select-Object -First 1)
  $hasRemoved = [bool]($bodyLines | Where-Object { $_.StartsWith('-') } | Select-Object -First 1)
  # Strip the +/- diff marker so this reads as SQL, not diff syntax.
  $cleanLines = $bodyLines | ForEach-Object { $_ -replace '^[+-]\s?', '' } | Where-Object { $_.Trim() -and $_.Trim() -ne 'GO' }
  $collapsed = ($cleanLines -join '; ')
  if ($collapsed.Length -gt 250) { $collapsed = $collapsed.Substring(0, 250) + "..." }
  $label = if ($hasAdded -and $hasRemoved) { "changed definition" } elseif ($hasAdded) { "added definition" } else { "removed definition" }
  return "$label`: $collapsed"
}

# Changes list stays a clean one-liner per object; full definition detail only
# appears in the destructive-change banner below, where it's actually useful.
$destructiveDiffTypes = @('Drop')
$changesList = New-Object System.Collections.Generic.List[string]
$destructiveChanges = New-Object System.Collections.Generic.List[string]
foreach ($diff in $rawDifferences) {
  $changesList.Add("$($diff.change) $($diff.name) ($($diff.type))")
  if ($destructiveDiffTypes -contains $diff.change) {
    $detail = Get-ChangeDetailLine $diff
    $dLine = "$($diff.name) ($($diff.type))"
    if ($detail) { $dLine += " - $detail" }
    $destructiveChanges.Add($dLine)
  }
}
$hasDestructiveChanges = $destructiveChanges.Count -gt 0

# --- Migration files, straight from generate_migrations' own return value ---
# generate_migrations can return more than one file - e.g. a versioned V script plus its paired
# undo U script, when the project has undo scripts enabled - so track all of them, not just one.
$migrationFiles = New-Object System.Collections.Generic.List[string]
if ($toolResults.ContainsKey('generate_migrations')) {
  $genResult = $toolResults['generate_migrations'] | Select-Object -Last 1
  if ($genResult.Parsed.files) {
    foreach ($f in $genResult.Parsed.files) { $migrationFiles.Add("migrations/$f") }
  }
}
# The versioned (V) file drives the description below - prefer it if present, else whatever's first.
$migrationFile = $migrationFiles | Where-Object { (Split-Path $_ -Leaf) -match '^V' } | Select-Object -First 1
if (-not $migrationFile) { $migrationFile = $migrationFiles | Select-Object -First 1 }
# PR mode, nothing generated: the migration scripts under review are the ones the author wrote,
# as found by git in detect-pr-changes.ps1. mode records which of the two happened.
$mode = "generated"
if ($prMode -and $migrationFiles.Count -eq 0 -and $prChanges) {
  $mode = "existing"
  foreach ($f in $prChanges.migrationFiles) { $migrationFiles.Add($f) }
}
$migrationFile = $migrationFiles | Where-Object { (Split-Path $_ -Leaf) -match '^V' } | Select-Object -First 1
if (-not $migrationFile) { $migrationFile = $migrationFiles | Select-Object -First 1 }
$migrationFilesDisplay = if ($migrationFiles.Count -gt 0) { $migrationFiles -join ', ' } else { $null }

# Existing scripts have no diff to classify, so the changes list is the schema-model files git says
# the PR touched, and destructive changes are found by scanning the script text for DROP statements.
# That is a text match, not a Flyway classification - the label says so. Undo scripts (U) are
# skipped: they legitimately drop whatever the matching V script created.
if ($mode -eq "existing") {
  foreach ($c in $prChanges.schemaModelChanges) { $changesList.Add("$c (schema model file)") }
  foreach ($mf in $migrationFiles) {
    if ((Split-Path $mf -Leaf) -notmatch '^[VR]') { continue }
    $path = Join-Path "$env:PROJECT_FOLDER" ($mf -replace '/', '\')
    if (-not (Test-Path $path)) { continue }
    foreach ($m in [regex]::Matches((Get-Content $path -Raw), '(?im)^\s*DROP\s+(TABLE|COLUMN|VIEW|PROCEDURE|FUNCTION|INDEX|CONSTRAINT|SCHEMA|TRIGGER)\b[^\r\n]*')) {
      $destructiveChanges.Add("$($m.Value.Trim()) - in $mf (found by scanning the script text)")
    }
  }
  $hasDestructiveChanges = $destructiveChanges.Count -gt 0
}

# --- Code review, straight from review_code's own return value ---
function Format-CodeReviewIssue($item) {
  if ($null -eq $item) { return $null }
  if ($item -is [string]) { return $item }
  $parts = @()
  if ($item.severity) { $parts += "[$($item.severity)]" }
  $ruleId = if ($item.rule) { $item.rule } elseif ($item.code) { $item.code } else { $null }
  if ($ruleId) { $parts += $ruleId }
  $msg = if ($item.message) { $item.message } elseif ($item.title) { $item.title } elseif ($item.description) { $item.description } else { $null }
  if ($msg) { $parts += $msg }
  if ($item.line) { $parts += "line $($item.line)" }
  if ($parts.Count -eq 0) { $parts += ($item | ConvertTo-Json -Compress -Depth 3) }
  return ($parts -join ": ")
}

$rulesChecked = $null
$issuesList = New-Object System.Collections.Generic.List[string]
$reviewRan = $toolResults.ContainsKey('review_code')
if ($reviewRan) {
  # review_code reviews one script per call, so a PR with several scripts means several results -
  # combine them all (the original pipeline only ever has one, so this is unchanged for it).
  foreach ($reviewResult in $toolResults['review_code']) {
    if ($reviewResult.Parsed.total_rules_checked -and ($null -eq $rulesChecked -or $reviewResult.Parsed.total_rules_checked -gt $rulesChecked)) {
      $rulesChecked = $reviewResult.Parsed.total_rules_checked
    }
    if ($reviewResult.Parsed.issues) {
      foreach ($i in $reviewResult.Parsed.issues) { $f = Format-CodeReviewIssue $i; if ($f -and -not $issuesList.Contains($f)) { $issuesList.Add($f) } }
    }
  }
}

# --- Shadow test (PR mode only) - straight from the test_migrate MCP tool's own return value: each
# script's status (success/failed/pending) plus the error from the one that failed. A failure, or the
# tool never being called, is added to the issues list so it drives the same status/quick summary as
# a code review issue. ---
$shadowTestPassed = $null
if ($prMode) {
  if ($toolResults.ContainsKey('test_migrate')) {
    $tm = ($toolResults['test_migrate'] | Select-Object -Last 1).Parsed
    $badFiles = @($tm.results | Where-Object { $_.status -ne 'success' })
    $shadowTestPassed = (-not $tm.error) -and ($badFiles.Count -eq 0) -and (@($tm.results).Count -gt 0)
    if (-not $shadowTestPassed) {
      $failedDetail = ($badFiles | ForEach-Object { "$($_.file) = $($_.status)" }) -join ', '
      $issuesList.Insert(0, "[ERROR] Shadow database test failed - the migrations in this branch do not apply cleanly. $failedDetail. Flyway error: $($tm.error -replace '\r?\n', ' | ')")
    }
  } else {
    $shadowTestPassed = $false
    $issuesList.Insert(0, "[ERROR] The shadow database test (test_migrate) was never called, so this migration has NOT been tested against the shadow database.")
  }
}

# --- Status, derived from what actually happened - never from anything Claude said ---
if ($rawDifferences.Count -eq 0 -and -not $prMode) {
  $status = "no_changes"
} elseif ($prMode -and -not $migrationFile -and -not $reviewRan) {
  # Schema model files changed but nothing needed a script (e.g. only whitespace/ignored differences).
  $status = "no_changes"
} elseif ($migrationFile -and $reviewRan) {
  $status = if ($issuesList.Count -gt 0) { "issues_found" } else { "clean" }
} else {
  Write-Host "::error::The diff found $($rawDifferences.Count) change(s), but the workflow didn't reach a completed migration + code review (migrationFile present: $([bool]$migrationFile), review ran: $reviewRan). This usually means the agent stopped partway - e.g. to ask a question - instead of finishing. Tools called this run: $toolsCalledSummary"
  exit 1
}

# --- Cross-check against git - the working copy is the final ground truth ---
$gitChangedFiles = git status --porcelain -- "$env:PROJECT_FOLDER\schema-model" "$env:PROJECT_FOLDER\migrations" 2>$null
if ($status -eq "no_changes" -and $gitChangedFiles -and -not $prMode) {
  Write-Host "::warning::The transcript showed no diff, but git shows changed files under schema-model/ or migrations/ - worth a second look:"
  $gitChangedFiles | ForEach-Object { Write-Host "  $_" }
} elseif ($status -ne "no_changes" -and -not $gitChangedFiles -and $mode -eq "generated") {
  Write-Host "::warning::The transcript indicated a completed migration, but git shows no changed files under schema-model/ or migrations/ - the working copy and the transcript disagree, worth investigating."
}

# --- description, derived from the migration filename convention ---
$description = $null
if ($migrationFile) {
  $fileLeaf = Split-Path $migrationFile -Leaf
  if ($fileLeaf -match '^V?[\d.]+__(.+)\.sql$') { $description = $Matches[1] }
}
if (-not $description -and $rawDifferences.Count -gt 0) {
  $description = "Update $(($rawDifferences | ForEach-Object { $_.name }) -join ', ')"
}
if (-not $description) { $description = "Schema migration" }

$reviewSummary = if ($rawDifferences.Count -gt 0) {
  "Touches: $(($rawDifferences | ForEach-Object { $_.name }) -join ', ') - $rulesChecked rules checked - $($issuesList.Count) issue(s)/warning(s) found."
} else {
  "No schema changes were found in the development database."
}

$changesBullets = if ($changesList.Count -gt 0) { ($changesList | ForEach-Object { "- $_" }) -join "`n" } else { "- (none)" }
$issuesBullets = if ($issuesList.Count -gt 0) { ($issuesList | ForEach-Object { "- $_" }) -join "`n" } else { "- No issues or warnings found." }
$destructiveBullets = if ($hasDestructiveChanges) { ($destructiveChanges | ForEach-Object { "- $_" }) -join "`n" } else { "" }

$quickSummary = if ($hasDestructiveChanges -and $issuesList.Count -gt 0) {
  "NEEDS CAREFUL REVIEW - includes a destructive change (drop) AND $($issuesList.Count) code review issue(s)."
} elseif ($hasDestructiveChanges) {
  "NEEDS REVIEW - includes a destructive change (drop). Confirm this is intentional before merging."
} elseif ($issuesList.Count -gt 0) {
  "NEEDS REVIEW - $($issuesList.Count) code review issue(s) flagged, no destructive changes."
} else {
  "LOW RISK - no destructive changes, code review clean."
}

# --- Run stats, combined from BOTH phases' CLI result envelopes (capture + generate) - independent
# of the facts above. There are now two separate CLI invocations, so the totals here are a sum
# across both, not just this (generate) phase's own call. ---
function Get-RunStatsEnvelope($path) {
  # The PR pipeline has no capture phase, so its capture stats path is never defined - treat that as "no stats".
  if ([string]::IsNullOrEmpty($path) -or -not (Test-Path $path)) { return $null }
  try { return Get-Content $path -Raw | ConvertFrom-Json } catch { return $null }
}
$captureStats = Get-RunStatsEnvelope "$env:CLAUDE_CAPTURE_RAW_OUTPUT_FILE"
$generateStats = Get-RunStatsEnvelope "$env:CLAUDE_GENERATE_RAW_OUTPUT_FILE"
if (-not $captureStats -and -not $generateStats) {
  Write-Host "::warning::Could not read run stats from either phase's output file - stats will show as zero in the report. This doesn't affect the migration result itself, which comes from the transcripts, not these files."
}

$durationSeconds = 0; $apiDurationSeconds = 0; $numTurns = 0; $totalCostUsd = 0.0
$inputTokens = 0; $outputTokens = 0; $cacheReadTokens = 0; $cacheWriteTokens = 0
$modelTotals = @{} # model name -> [PSCustomObject]@{ OutputTokens; CostUsd }

foreach ($stats in @($captureStats, $generateStats)) {
  if (-not $stats) { continue }
  $durationSeconds += [math]::Round($stats.duration_ms / 1000, 1)
  $apiDurationSeconds += [math]::Round($stats.duration_api_ms / 1000, 1)
  $numTurns += $stats.num_turns
  $totalCostUsd += [double]$stats.total_cost_usd
  $inputTokens += $stats.usage.input_tokens
  $outputTokens += $stats.usage.output_tokens
  $cacheReadTokens += $stats.usage.cache_read_input_tokens
  $cacheWriteTokens += $stats.usage.cache_creation_input_tokens
  if ($stats.modelUsage) {
    foreach ($modelName in $stats.modelUsage.PSObject.Properties.Name) {
      $m = $stats.modelUsage.$modelName
      if (-not $modelTotals.ContainsKey($modelName)) { $modelTotals[$modelName] = [PSCustomObject]@{ OutputTokens = 0; CostUsd = 0.0 } }
      $modelTotals[$modelName].OutputTokens += $m.outputTokens
      $modelTotals[$modelName].CostUsd += [double]$m.costUSD
    }
  }
}
$totalCostUsd = [math]::Round($totalCostUsd, 4)
$modelSummary = ($modelTotals.Keys | ForEach-Object { "$_ - $($modelTotals[$_].OutputTokens) output tokens, `$$([math]::Round($modelTotals[$_].CostUsd, 4))" }) -join " | "
$objectsTouched = ($rawDifferences | ForEach-Object { $_.name }) -join ', '

Write-Host "Status: $status"
Write-Host "Migration file(s): $migrationFilesDisplay"
Write-Host "Review summary: $reviewSummary"

# MIGRATION_STATUS is the only fact that needs to be a workflow variable - it's a fixed enum
# (clean/issues_found/no_changes), safe to pass this way, and workflow `if:` expressions
# (gating the ApprovalGate and BranchAndPR jobs) can only see variables, not files. Both a step
# output (for the other jobs to read) and an env variable (so the viability-assessment step later
# in this same job can use it in its own condition).
Add-Content -Path $env:GITHUB_OUTPUT -Value "MIGRATION_STATUS=$status" -Encoding utf8
Add-Content -Path $env:GITHUB_ENV -Value "MIGRATION_STATUS=$status" -Encoding utf8

if ($status -eq "issues_found") {
  $gateNote = if ($prMode) { "they will be shown on the pull request" } else { "a human approval gate will run before any branch/PR is created" }
  Write-Host "::warning::Code review / shadow test flagged issues - $gateNote. See the AI-Migration-Report artifact for full details."
}

# --- Everything else needed later (by the viability step in this job, and by the BranchAndPR job
# in a different job) goes into ONE JSON file, not a pile of separate workflow variables. Reading
# it back with ConvertFrom-Json safely round-trips any text at all - quotes, backticks, newlines,
# anything an AI might write - with no manual escaping. The previous design threaded ~15 separate
# ADO output variables through stageDependencies, each needing manual %/CR/LF encoding for ADO's own
# logging-command transport, and still broke the moment AI-generated text contained a literal
# double-quote (it got spliced as raw text into a later step's PowerShell script source). This file
# is the single source of truth for the PR body from here on.
$facts = [PSCustomObject]@{
  status                = $status
  description           = $description
  reviewSummary         = $reviewSummary
  quickSummary          = $quickSummary
  objectsTouched        = $objectsTouched
  migrationFiles        = @($migrationFiles)
  changes               = @($changesList)
  issues                = @($issuesList)
  destructiveChanges    = @($destructiveChanges)
  hasDestructiveChanges = $hasDestructiveChanges
  rulesChecked          = $rulesChecked
  # PR mode only: "generated" (AI wrote the script) or "existing" (author's own script, reviewed only).
  mode                  = if ($prMode) { $mode } else { $null }
  prWarnings            = if ($prChanges) { @($prChanges.warnings) } else { @() }
  shadowTestPassed      = $shadowTestPassed # PR mode only: from the test_migrate tool call; $null outside PR mode
  runStats              = [PSCustomObject]@{
    durationSeconds    = $durationSeconds
    apiDurationSeconds = $apiDurationSeconds
    numTurns           = $numTurns
    totalCostUsd       = $totalCostUsd
    inputTokens        = $inputTokens
    outputTokens       = $outputTokens
    cacheReadTokens    = $cacheReadTokens
    cacheWriteTokens   = $cacheWriteTokens
    modelSummary       = $modelSummary
  }
  viabilityAssessment   = $null # filled in by assess-migration-viability.ps1, which runs next
}

$reportDir = "$env:ARTIFACT_STAGING_DIRECTORY\AIReport"
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
$facts | ConvertTo-Json -Depth 5 | Set-Content -Path "$reportDir\facts.json" -Encoding utf8
Write-Host "Facts written to $reportDir\facts.json"

# --- Human-readable summary for the pipeline log ---
Write-Host ""
Write-Host "================================================================"
Write-Host " AI MIGRATION SUMMARY (verified by Flyway - see next step for AI viability assessment)"
Write-Host "================================================================"
$statusLabel = switch ($status) {
  "clean"        { if ($prMode) { "CLEAN - summary will be posted on the pull request" } else { "CLEAN - a PR will be raised for review" } }
  "issues_found" { if ($prMode) { "ISSUES FOUND - flagged on the pull request for the reviewer" } else { "ISSUES FOUND - human approval required before a PR is raised" } }
  "no_changes"   { "NO CHANGES - nothing to do" }
  default        { $status }
}
Write-Host " Quick summary: $quickSummary"
Write-Host " Status:        $statusLabel"
if ($description)   { Write-Host " Change:        $description" }
if ($migrationFilesDisplay) { Write-Host " File(s):       $migrationFilesDisplay" }
if ($null -ne $rulesChecked) { Write-Host " Rules checked: $rulesChecked" }
if ($hasDestructiveChanges) {
  Write-Host " DESTRUCTIVE CHANGE(S):"
  foreach ($d in $destructiveChanges) { Write-Host "   - $d" }
}
if ($changesList.Count -gt 0) {
  Write-Host " Changes:"
  foreach ($c in $changesList) { Write-Host "   - $c" }
}
if ($issuesList.Count -gt 0) {
  Write-Host " Issues / warnings:"
  foreach ($issue in $issuesList) { Write-Host "   - $issue" }
}
Write-Host ""
Write-Host " Review notes:"
Write-Host " $reviewSummary"
Write-Host "----------------------------------------------------------------"
Write-Host " AI RUN STATS"
Write-Host "----------------------------------------------------------------"
Write-Host " Duration:      ${durationSeconds}s total (${apiDurationSeconds}s model API time)"
Write-Host " Turns:         $numTurns"
Write-Host " Total cost:    `$$totalCostUsd"
Write-Host " Tokens:        $inputTokens in / $outputTokens out ($cacheReadTokens cache read, $cacheWriteTokens cache write)"
if ($modelSummary) { Write-Host " Models used:   $modelSummary" }
Write-Host "================================================================"
Write-Host ""

# --- Markdown report for the Artifacts tab - the next step inserts its viability section into this same file ---
$reportLines = New-Object System.Collections.Generic.List[string]
$reportLines.Add("# AI Migration Report")
$reportLines.Add("")
$reportLines.Add("## Quick summary")
$reportLines.Add($quickSummary)
$reportLines.Add("")
if ($hasDestructiveChanges) {
  $reportLines.Add("### :warning: Destructive change(s)")
  foreach ($d in $destructiveChanges) { $reportLines.Add("- $d") }
  $reportLines.Add("")
}
$reportLines.Add("**Status:** $statusLabel")
if ($description)   { $reportLines.Add("**Change:** $description") }
if ($migrationFilesDisplay) { $reportLines.Add("**Migration file(s):** ``$migrationFilesDisplay``") }
$reportLines.Add("")
$reportLines.Add("## Verified by Flyway (unbiased - straight from the Flyway MCP tool calls, not the AI's narration)")
$reportLines.Add("")
if ($changesList.Count -gt 0) {
  $reportLines.Add("### Changes")
  foreach ($c in $changesList) { $reportLines.Add("- $c") }
  $reportLines.Add("")
}
$reportLines.Add("### Code review")
if ($null -ne $rulesChecked) { $reportLines.Add("Rules checked: $rulesChecked") }
if ($issuesList.Count -gt 0) {
  $reportLines.Add("")
  $reportLines.Add("#### :warning: Issues / warnings found")
  foreach ($issue in $issuesList) { $reportLines.Add("- $issue") }
} else {
  $reportLines.Add("No issues or warnings were raised.")
}
$reportLines.Add("")
$reportLines.Add("## AI run stats")
$reportLines.Add("- Duration: ${durationSeconds}s total (${apiDurationSeconds}s model API time)")
$reportLines.Add("- Turns: $numTurns")
$reportLines.Add("- Total cost: `$$totalCostUsd")
$reportLines.Add("- Tokens: $inputTokens in / $outputTokens out ($cacheReadTokens cache read, $cacheWriteTokens cache write)")
if ($modelSummary) { $reportLines.Add("- Models used: $modelSummary") }
if ($status -eq "issues_found" -and -not $prMode) {
  $reportLines.Add("")
  $reportLines.Add("---")
  $reportLines.Add("**This migration requires human approval before a PR is raised** - see the pending approval on this workflow run.")
}

$reportLines -join "`n" | Set-Content -Path "$reportDir\migration-report.md" -Encoding utf8
Write-Host "Human-readable report written to $reportDir\migration-report.md"
