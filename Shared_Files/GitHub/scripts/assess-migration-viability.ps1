# A separate AI call, given only the facts already extracted, for a short opinion on deployment
# risk. No tools needed - see the "AI Agent - Assess Migration Viability" step in the AI workflow. Reads and writes the same facts.json extract-verified-facts.ps1 created - that file is
# the single source of truth the later PR-creation step reads, so there's no separate pipeline
# variable to keep in sync here.

$env:DISABLE_AUTOUPDATER = "1"

$factsPath = "$env:ARTIFACT_STAGING_DIRECTORY\AIReport\facts.json"
$viabilityPromptFile = Join-Path "$env:PROMPTS_FOLDER" "assess-viability.prompt.txt"

function Set-PlaceholderAssessment($reason) {
  Write-Host "::warning::$reason - skipping the viability assessment. The PR will still be raised with what's verified by Flyway alone."
  if (Test-Path $factsPath) {
    $facts = Get-Content -Raw -Path $factsPath | ConvertFrom-Json
    $facts.viabilityAssessment = "AI viability assessment unavailable ($reason) - see what's verified by Flyway below directly."
    $facts | ConvertTo-Json -Depth 5 | Set-Content -Path $factsPath -Encoding utf8
  }
}

if (-not (Test-Path $viabilityPromptFile)) {
  Set-PlaceholderAssessment "prompt file not found at $viabilityPromptFile"
  exit 0
}
if (-not (Test-Path $factsPath)) {
  Write-Host "::warning::Facts file not found at $factsPath - skipping the viability assessment. The PR will still be raised with what's verified by Flyway alone."
  exit 0
}

$facts = Get-Content -Raw -Path $factsPath | ConvertFrom-Json

# Rebuild a plain-text summary for the prompt from the structured facts - this is only ever read by
# the AI call below, not parsed back afterwards, so plain text is fine here even though facts.json
# itself stays structured for the PR-building step that runs later.
$factsLines = New-Object System.Collections.Generic.List[string]
$factsLines.Add("Status: $($facts.status)")
$factsLines.Add("Destructive change(s) present: $($facts.hasDestructiveChanges)")
$factsLines.Add("")
$factsLines.Add("Changes:")
if ($facts.changes.Count -gt 0) { foreach ($c in $facts.changes) { $factsLines.Add("- $c") } } else { $factsLines.Add("(none)") }
$factsLines.Add("")
$factsLines.Add("Code review: $($facts.rulesChecked) rules checked, $($facts.issues.Count) issue(s) found")
if ($facts.issues.Count -gt 0) { foreach ($i in $facts.issues) { $factsLines.Add("- $i") } }
foreach ($mf in $facts.migrationFiles) {
  $migrationFilePath = Join-Path "$env:PROJECT_FOLDER" ($mf -replace '/', '\')
  if (Test-Path $migrationFilePath) {
    $factsLines.Add("")
    $factsLines.Add("Generated migration SQL ($mf):")
    $factsLines.Add((Get-Content $migrationFilePath -Raw))
  }
}
$factsText = $factsLines -join "`n"

$promptTemplate = Get-Content -Raw -Path $viabilityPromptFile
# Double literal '$' so -replace doesn't treat it as a backreference.
$viabilityPrompt = $promptTemplate -replace '\{\{FACTS\}\}', $factsText.Replace('$', '$$')

# No tools needed - this call only writes an opinion from the facts already extracted.
$viabilityOutputLines = & $env:AI_CLI_COMMAND -p $viabilityPrompt `
  --disallowedTools "Bash,Read,Write,Edit,MultiEdit,NotebookEdit,Glob,Grep,Task,WebFetch,WebSearch,AskUserQuestion,Skill,mcp__flyway__load_project,mcp__flyway__create_diff_schema_model,mcp__flyway__get_diff_details,mcp__flyway__update_schema_model,mcp__flyway__create_diff_migrations,mcp__flyway__generate_migrations,mcp__flyway__review_code" `
  --output-format json `
  --max-turns 3
$viabilityResultLine = $viabilityOutputLines -join "`n"

$viabilityText = $null
try {
  $viabilityOuter = $viabilityResultLine | ConvertFrom-Json
  if ($viabilityOuter.result) {
    $viabilityText = $viabilityOuter.result.Trim() -replace '^```\s*', '' -replace '\s*```$', ''
  }
} catch {
  Write-Host "::warning::Could not parse the viability assessment call's output. Raw output was:"
  Write-Host $viabilityResultLine
}

if ([string]::IsNullOrWhiteSpace($viabilityText)) {
  $viabilityText = "AI viability assessment unavailable for this run - review what's verified by Flyway below directly."
  Write-Host "::warning::Viability assessment came back empty - using a placeholder. This is commentary, not a fact, so it doesn't block the PR."
}

Write-Host ""
Write-Host "AI viability assessment:"
Write-Host $viabilityText
Write-Host ""

$facts.viabilityAssessment = $viabilityText
$facts | ConvertTo-Json -Depth 5 | Set-Content -Path $factsPath -Encoding utf8
Write-Host "Viability assessment written to $factsPath"

# Inserts this as its own section into the human-readable report, ahead of the Verified-by-Flyway section.
$reportPath = "$env:ARTIFACT_STAGING_DIRECTORY\AIReport\migration-report.md"
if (Test-Path $reportPath) {
  $existingLines = Get-Content $reportPath
  $insertAt = $existingLines.Count
  for ($i = 0; $i -lt $existingLines.Count; $i++) {
    if ($existingLines[$i] -like "## Verified by Flyway*") { $insertAt = $i; break }
  }
  $viabilitySection = @("## AI viability assessment", "", $viabilityText, "")
  $before = if ($insertAt -gt 0) { $existingLines[0..($insertAt - 1)] } else { @() }
  $after = $existingLines[$insertAt..($existingLines.Count - 1)]
  ($before + $viabilitySection + $after) -join "`n" | Set-Content -Path $reportPath -Encoding utf8
  Write-Host "Viability assessment inserted into $reportPath"
} else {
  Write-Host "::warning::Report file not found at $reportPath to insert the viability assessment into - the previous step may not have run."
}
