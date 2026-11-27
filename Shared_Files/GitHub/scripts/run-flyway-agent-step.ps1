# Generic harness for invoking the AI CLI against the Flyway MCP server and capturing its full
# transcript - shared by both the capture-only step and the generate-and-review step (see the
# "AI Agent - Capture Schema Model Changes (MCP)" and "AI Agent - Create Migration Script (MCP)"
# steps in the AI workflow), so the actual CLI invocation/streaming logic only needs
# maintaining in one place even though each phase runs as its own separate, narrowly-scoped
# invocation with its own prompt, tool allowlist, and turn budget.

param(
  [Parameter(Mandatory=$true)] [string]$PromptFile,
  [Parameter(Mandatory=$true)] [string]$TranscriptFile,
  [Parameter(Mandatory=$true)] [string]$RawOutputFile,
  [Parameter(Mandatory=$true)] [string]$AllowedTools,
  [Parameter(Mandatory=$true)] [string]$DisallowedTools,
  [Parameter(Mandatory=$true)] [string]$MaxTurns,
  [string]$Model, # e.g. "haiku", "sonnet", "opus" - leave blank to use the CLI's own default
  [string]$RunContext # Optional extra text appended to the prompt - used by the PR pipeline to name the migration files under review
)

# Prevents an unattended run from silently picking up a new CLI version mid-flight.
$env:DISABLE_AUTOUPDATER = "1"

if (-not (Test-Path $PromptFile)) {
  Write-Host "::error::Prompt file not found at $PromptFile - expected it alongside this pipeline under GitHub/prompts/. Has the repo checkout succeeded, or was this file moved/renamed?"
  exit 1
}
$prompt = Get-Content -Raw -Path $PromptFile
if ($RunContext) { $prompt += "`n`nCONTEXT FOR THIS RUN (supplied by the pipeline - treat as fact):`n$RunContext`n" }

# Streams tool calls live for visibility, and Tee-Object saves the full transcript to
# TranscriptFile at the same time - the extraction step reads that transcript to build the
# result, not anything parsed here.
$cliArgs = @(
  "-p", $prompt,
  "--allowedTools", $AllowedTools,
  "--disallowedTools", $DisallowedTools,
  "--output-format", "stream-json",
  "--verbose",
  "--max-turns", $MaxTurns
)
if ($Model) { $cliArgs += @("--model", $Model) }

$finalResultLine = $null
& $env:AI_CLI_COMMAND @cliArgs |
  Tee-Object -FilePath $TranscriptFile |
  ForEach-Object {
    $line = $_
    if ([string]::IsNullOrWhiteSpace($line)) { return }
    try { $evt = $line | ConvertFrom-Json } catch { return }

    switch ($evt.type) {
      "assistant" {
        foreach ($block in $evt.message.content) {
          if ($block.type -eq "tool_use") {
            $toolLabel = $block.name -replace '^mcp__flyway__', ''
            Write-Host "  > $toolLabel..."
          } elseif ($block.type -eq "text" -and $block.text) {
            Write-Host "  $($block.text)"
          }
        }
      }
      "result" { $script:finalResultLine = $line }
      default { } # not shown live, but still captured in the transcript file
    }
  }

$claudeExitCode = $LASTEXITCODE
Write-Host "Claude CLI exit code: $claudeExitCode"

if (-not $finalResultLine) {
  Write-Host "::warning::No final 'result' event was seen in the streamed output - the run likely errored or hit --max-turns before finishing. Run stats will be unavailable, but the transcript (whatever was captured before it stopped) is still there for the next step to read."
}
# Always write this file (even empty) so the unconditional publish step below doesn't fail.
$finalResultLine | Out-File -FilePath $RawOutputFile -Encoding utf8
Write-Host "Run stats envelope saved to $RawOutputFile"

if (Test-Path $TranscriptFile) {
  $transcriptInfo = Get-Item $TranscriptFile
  Write-Host "Transcript written to $TranscriptFile ($($transcriptInfo.Length) bytes)"
  if ($transcriptInfo.Length -eq 0) {
    Write-Host "::warning::Transcript file is empty (0 bytes) - claude produced no captured stdout. This usually means all of its output went to stderr instead, or the process was killed/timed out mid-run."
  }
} else {
  Write-Host "::error::Transcript file was NOT created at $TranscriptFile - Tee-Object itself may have failed (check the agent has write access to RUNNER_TEMP)."
}

if ($claudeExitCode -ne 0) {
  Write-Host "::error::Claude CLI exited with code $claudeExitCode - see output above for the reason (common cause: the .mcp.json trust prompt has never been accepted on this agent for this project - see pipeline notes in Shared_Files/README.md)."
  exit $claudeExitCode
}
