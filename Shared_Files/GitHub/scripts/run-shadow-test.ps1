# Deterministic shadow-database test - no AI involved. Rebuilds the shadow database from the
# baseline backup and applies EVERY migration script in the branch (including any the AI just
# generated). If a script has a syntax error, a missing dependency or conflicts with the
# baseline, it fails here - before a human is asked to merge it.
#
# The result is written to shadow-test.json (read by extract-verified-facts.ps1 so it appears in
# the PR summary) rather than failing the job: the PR comment must still be posted, with the
# failure at the top of it.
#
# NOTE: this uses the shared "shadow" environment, the same database the Flyway MCP server uses.
# Two PR runs at the same moment on one agent would collide - run one job at a time per runner, with one
# concurrent job per agent (the default).

$resultFile = "$env:RUNNER_TEMP\shadow-test.json"

Write-Host "Rebuilding the shadow database from the baseline backup, then applying every migration in this branch..."
$output = & flyway migrate -environment=shadow -provisionMode=reprovision -configFiles=flyway.toml "-locations=filesystem:migrations" 2>&1 | ForEach-Object { "$_" }
$exitCode = $LASTEXITCODE
$output | ForEach-Object { Write-Host $_ }

$passed = ($exitCode -eq 0)
[PSCustomObject]@{
  passed = $passed
  # Last lines only - that's where Flyway puts the error, and it keeps the PR comment short.
  detail = (($output | Select-Object -Last 8) -join "`n")
} | ConvertTo-Json | Set-Content -Path $resultFile -Encoding utf8

if ($passed) {
  Write-Host "Shadow test PASSED - all migrations applied cleanly."
} else {
  Write-Host "::warning::Shadow test FAILED (flyway exit code $exitCode) - this will be shown at the top of the PR summary."
}
exit 0
