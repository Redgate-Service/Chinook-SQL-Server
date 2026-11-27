# Shared_Files

Shared assets for the Chinook Flyway projects (SqlServer, and later PostgreSQL/MySQL/Oracle).

| Path | What it is |
|---|---|
| `Rules/`, `sqlfluff.cfg`, `sqlfluffRules/` | Flyway check code-analysis rules |
| `UnitTests/` | tSQLt unit test project, installed by the SqlServer build workflow |
| `GitHub/prompts/` | Prompts for the AI steps (unchanged from ADO) |
| `GitHub/scripts/` | PowerShell used by the workflows, ported from ADO logging commands to GitHub Actions |
| `GitHub/scripts/import-local-env.ps1` | Loads a job's settings from runner machine environment variables (replaces ADO variable groups) |
| `GitHub/scripts/set-local-env.ps1` | One-time helper to set those environment variables on the runner machine |

The two shared AI templates that used to live here are now in `../.github/workflows`, because GitHub only runs
workflows from the repo root. See the [repo README](../README.md) for the variable list and setup.
