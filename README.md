# ChinookSQL

Flyway Enterprise project for the Chinook database, with GitHub Actions workflows that run on a self-hosted Windows
runner. This is the GitHub version of the Azure DevOps `SqlServer` and `Shared_Files` repos, combined into one repo.

| Path | What it is |
|---|---|
| `SqlServer/` | The Flyway project: `flyway.toml`, `migrations/`, `schema-model/`, Claude skills and `.mcp.json` |
| `Shared_Files/` | Code-analysis rules, the tSQLt unit test project, and the AI prompts and scripts the workflows use |
| `.github/workflows/` | All workflows, including the two shared AI templates (GitHub only runs workflows from this folder) |
| `.github/actions/flyway-job-setup/` | Common start of every Flyway job: loads local environment variables, optional CLI install check, `flyway auth` |

## Workflows

Workflow names match the Azure DevOps pipeline names.

| Name (GitHub Actions and ADO) | File (`.github/workflows/`) | Runs when |
|---|---|---|
| Flyway - SqlServer - Build and Release Pipeline | `GitHub-Flyway-CICD-Pipeline_Windows.yml` | Push to `main` touching `SqlServer/migrations/**`, or run by hand |
| Flyway - SqlServer - Build Only Pipeline | `GitHub-Flyway-CICD-Pipeline-Build_Windows.yml` | Run by hand |
| Flyway - SqlServer - AI MCP Script Generation Pipeline (PR Workflow) | `GitHub-Flyway-CICD-Pipeline-AI-PR_Windows.yml` | PR into `development` touching `SqlServer/schema-model/**` or `SqlServer/migrations/**` |
| Flyway - SqlServer - AI MCP Script Generation Pipeline (Dev DB Workflow) | `GitHub-Flyway-CICD-Pipeline-AI_Windows.yml` | Run by hand (schedule commented out). Had no ADO pipeline set up |
| Flyway - Shared Template - AI MCP Script Generation (Dev DB Workflow) | `GitHub-Flyway-CICD-Pipeline-AI-Template.yml` | Reusable - called by the Dev DB workflow, never run directly |
| Flyway - Shared Template - AI MCP Script Generation (PR Workflow) | `GitHub-Flyway-CICD-Pipeline-AI-PR-Template.yml` | Reusable - called by the PR workflow, never run directly |

To add another database type later (e.g. `PostgreSQL/`), add its project folder and its own caller workflows that
pass `databaseType: PostgreSQL` to the same templates.

## No GitHub secrets: settings come from the runner machine

Nothing sensitive is stored in GitHub. The workflows read **environment variables set on the self-hosted runner
machine**, so a fresh clone works without copying any secrets. On the runner machine, from an elevated PowerShell
prompt:

```powershell
.\Shared_Files\GitHub\scripts\set-local-env.ps1
```

It saves the values as Machine-scope environment variables. The workflows read the Machine scope directly, so the
runner service doesn't need restarting. Usernames and passwords can stay blank when using Windows Integrated
Security, which is the default in `flyway.toml`.

| Variable | Was (ADO variable group) | Notes |
|---|---|---|
| `FLYWAY_EMAIL`, `FLYWAY_TOKEN` | ChinookGlobal | Redgate PAT. Not needed if `FLYWAY_AUTH_DISABLED=true` |
| `FLYWAY_AUTH_DISABLED` | ChinookGlobal | `true` = runner account is already authenticated |
| `FLYWAY_CLI_INSTALL` | ChinookGlobal | `true` = run the Flyway CLI install check |
| `SQLSERVER_BUILD_TARGET_DATABASE_USERNAME` / `_PASSWORD` | SqlServer_Build | |
| `SQLSERVER_BUILD_REPORT_DATABASE_USERNAME` / `_PASSWORD` | SqlServer_Build | Optional SQL login for the tSQLt steps - blank = Windows auth |
| `SQLSERVER_TEST_TARGET_DATABASE_USERNAME` / `_PASSWORD` | SqlServer_Test | |
| `SQLSERVER_TEST_REPORT_DATABASE_USERNAME` / `_PASSWORD` | SqlServer_Test | |
| `SQLSERVER_PROD_TARGET_DATABASE_USERNAME` / `_PASSWORD` | SqlServer_Prod | |
| `SQLSERVER_PROD_REPORT_DATABASE_USERNAME` / `_PASSWORD` | SqlServer_Prod | |
| `SQLSERVER_<STAGE>_CUSTOM_PARAMS` | each group's `CUSTOM_PARAMS` | Optional extra Flyway parameters, e.g. `-X` |

Values containing `PASSWORD` or `TOKEN` are masked in workflow logs.

## One-time GitHub setup

1. **Self-hosted runner**: register a Windows runner on this repo with the default `self-hosted` and `windows`
   labels, using runner version 2.327.1 or newer (the checkout and artifact actions run on Node 24, which the
   runner bundles - nothing to install). Give it PowerShell 7 (`pwsh`), Flyway CLI, Git, the `SqlServer` PowerShell module (for the tSQLt steps),
   and your AI CLI (`claude`). The runner service account needs SQL Server access, because the connections use
   Windows Integrated Security.
2. **Public repo + self-hosted runner**: a pull request from a fork runs the fork's own copy of the workflows on
   your runner. Either make the repo private, or set Settings > Actions > General > **Fork pull request workflows**
   to *Require approval for all external contributors* and never approve one you haven't read.
3. **Workflow permissions**: Settings > Actions > General > tick **Allow GitHub Actions to create and approve pull
   requests**. The AI workflow needs this to open its PR.
4. **Approval gates** (were `ManualValidation@0`): Settings > Environments, add Required reviewers to `Prod`, and
   optionally to `Test` and `ai-migration-approval`. These environments are created automatically on first run.
   Without reviewers they don't pause.
5. **Branches**: `main` and `development`. To make the AI PR review block merging, add its check as a required
   status check in a branch protection rule on `development`.
6. **MCP trust prompt**: on the runner, as the runner service account, run `claude` once interactively in
   `<runner>\_work\ChinookSQL\ChinookSQL\SqlServer` and accept the `.mcp.json: flyway` prompt.

## Local paths

`SqlServer/flyway.toml` points at `C:\git\AzureDevOps\Chinook\github\...` for the baseline backup (`Chinook.bak`)
and the Shared_Files code-analysis rules, which is where this repo is cloned on this machine. Update those paths if
you clone it somewhere else. The workflows pass the runner's own paths on the command line, so they aren't
affected.

## Differences from the ADO version

- **One repo**: SqlServer and Shared_Files are folders in the same repo, so there's no second checkout. The AI
  workflows use the prompts and scripts from the branch they run on (`development` or the PR branch).
- **PR trigger**: GitHub has a native `pull_request` trigger, so there's no Build Validation policy to set up.
- **PR comment**: GitHub PR comments have no Active/Closed status, so the summary comment starts with a status line
  instead.
- **Re-runs after the bot pushes**: pushes made with `GITHUB_TOKEN` don't trigger another workflow run, so the
  bot's push can't cause a re-run loop.
- **Forks**: the AI-PR workflow rejects PRs from forks, because a self-hosted runner shouldn't run untrusted code.
- **Concurrency**: both AI workflows share a `flyway-shadow-<databaseType>` concurrency group, so runs that use the
  same shadow database queue one at a time.
- **Artifacts and test results**: build artifacts, check reports and AI transcripts are workflow artifacts, which
  you download from the run page. tSQLt results are uploaded as JUnit XML and summarised on the run page.
