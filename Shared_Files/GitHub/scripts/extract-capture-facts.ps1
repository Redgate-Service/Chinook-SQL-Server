# Reads the CAPTURE-phase transcript and determines whether any schema changes were found and
# captured into the schema model - straight from the Flyway MCP tools' own return values, not from
# anything the agent said. See the "AI Agent - Capture Schema Model Changes (MCP)" and "Extract
# Capture Facts" steps in the AI workflow (.github/workflows/GitHub-Flyway-CICD-Pipeline-AI-Template.yml).
#
# If nothing was captured, CAPTURE_STATUS is set to "no_changes" and every step after this one in
# the job is skipped - there is nothing for the generate-and-review step to do, so it never runs.

if (-not (Test-Path "$env:CLAUDE_CAPTURE_TRANSCRIPT_FILE")) {
  Write-Host "::error::Transcript file not found at $env:CLAUDE_CAPTURE_TRANSCRIPT_FILE - the capture step likely never ran or wrote nothing. Check that step's log directly."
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

Get-Content "$env:CLAUDE_CAPTURE_TRANSCRIPT_FILE" | ForEach-Object {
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

if (-not $toolResults.ContainsKey('create_diff_schema_model')) {
  Write-Host "::error::create_diff_schema_model was never called - the agent didn't actually diff the development database against the schema model, so there is nothing trustworthy to report. Tools called this run: $toolsCalledSummary"
  exit 1
}

# Multiple create_diff_schema_model calls can occur in a run - dedupe by id, falling back to
# name|type|change if a diff has no id.
$rawDifferences = New-Object System.Collections.Generic.List[object]
$seenDiffKeys = New-Object System.Collections.Generic.HashSet[string]
foreach ($r in $toolResults['create_diff_schema_model']) {
  if ($r.Parsed.differences) {
    foreach ($diff in $r.Parsed.differences) {
      $diffKey = if ($diff.id) { $diff.id } else { "$($diff.name)|$($diff.type)|$($diff.change)" }
      if ($seenDiffKeys.Add($diffKey)) { $rawDifferences.Add($diff) }
    }
  }
}

$captureCallCount = if ($toolResults.ContainsKey('update_schema_model')) { $toolResults['update_schema_model'].Count } else { 0 }

# --- Status, derived from what actually happened - never from anything the agent said ---
if ($rawDifferences.Count -eq 0) {
  $captureStatus = "no_changes"
} elseif ($captureCallCount -eq 0) {
  Write-Host "::error::The diff found $($rawDifferences.Count) change(s), but update_schema_model was never called - the agent found changes but didn't capture them into the schema model. Tools called this run: $toolsCalledSummary"
  exit 1
} else {
  $captureStatus = "captured"
}

# --- Cross-check against git - the working copy is the final ground truth ---
$gitChangedFiles = git status --porcelain -- "$env:PROJECT_FOLDER\schema-model" 2>$null
if ($captureStatus -eq "no_changes" -and $gitChangedFiles) {
  Write-Host "::warning::The transcript showed no diff, but git shows changed files under schema-model/ - worth a second look:"
  $gitChangedFiles | ForEach-Object { Write-Host "  $_" }
} elseif ($captureStatus -eq "captured" -and -not $gitChangedFiles) {
  Write-Host "::warning::The transcript indicated captured changes, but git shows no changed files under schema-model/ - the working copy and the transcript disagree, worth investigating."
}

$objectsTouched = ($rawDifferences | ForEach-Object { "$($_.change) $($_.name) ($($_.type))" }) -join '; '

Write-Host "Capture status: $captureStatus"
if ($objectsTouched) { Write-Host "Changes found: $objectsTouched" }

Add-Content -Path $env:GITHUB_OUTPUT -Value "CAPTURE_STATUS=$captureStatus" -Encoding utf8 # step output, for other jobs
Add-Content -Path $env:GITHUB_ENV -Value "CAPTURE_STATUS=$captureStatus" -Encoding utf8    # also env, so later steps IN THIS JOB can use it in an if: condition

if ($captureStatus -eq "no_changes") {
  Write-Host ""
  Write-Host "================================================================"
  Write-Host " No schema changes were found in the development database - nothing to capture."
  Write-Host " Skipping the migration generation step - there is nothing for it to do."
  Write-Host "================================================================"
}
