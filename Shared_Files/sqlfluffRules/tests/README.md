# Running the proof pair

Every rule domain in this package ships a "proof pair" — one migration where every statement should
violate, one where nothing should. You don't need a separate scratch Flyway project or a real
migrations folder to run them: point `check -code` at one script file directly with
`-check.scope="script"` and `-check.scriptFilename`.

```bash
# Every statement in this file should be reported. Check the count against the table below.
flyway check -code -check.rulesDialect=tsql \
  -check.scope="script" -check.scriptFilename="code-review-rules/tests/pii/V001__pii_violations.sql"

# Nothing in this file should be reported.
flyway check -code -check.rulesDialect=tsql \
  -check.scope="script" -check.scriptFilename="code-review-rules/tests/pii/V002__clean.sql"
```

`-check.scope="script"` reviews exactly the one file named by `-check.scriptFilename`, rather than
Flyway's configured `flyway.locations` — so this doesn't touch your project's real `flyway.toml`, and
there's no risk of the test migrations being picked up as real ones to deploy. `check -code` is static
analysis of the SQL text, so no database connection is required.

**`-check.rulesDialect=tsql` is not optional here, and this is the trap worth knowing.** Flyway passes
`--dialect` to SQLFluff on every run, and a command-line argument beats a config-file key — so the
`dialect = tsql` line inside `sqlfluff.cfg` has **no effect** under Flyway. Without a connection to
derive a dialect from, and without this setting, Flyway falls back to ANSI. Measured on this exact
proof pair: **under ANSI, `V001` reports 1 PII violation instead of 22**, because the T-SQL-shaped
statements stop parsing. The gate does not error — it keeps running and stops catching things. Set
`check.rulesDialect` in `flyway.toml` for real runs too, not just for these commands.

## Expected counts

Run each domain's script on its own — mixing two domains' test files into one report makes the total
meaningless, since you can no longer tell which domain's rule produced which count.

| Concern | Dialect | Test file | Expected violations (that rule's codes only) |
|---|---|---|---|
| PII (`PI01`/`PI02`) | `tsql` | `tests/pii/V001__pii_violations.sql` | **22** (`PI01`: 15, `PI02`: 7) |
| PII (`PI01`/`PI02`) | `tsql` | `tests/pii/V002__clean.sql` | **0** |
| PII (`PI01`/`PI02`) | `oracle` | `tests/pii/oracle/V001__pii_violations.sql` | **10** (`PI01`: 6, `PI02`: 4) |
| PII (`PI01`/`PI02`) | `oracle` | `tests/pii/oracle/V002__clean.sql` | **0** |
| PII (`PI01`/`PI02`) | `postgres` | `tests/pii/postgres/V001__pii_violations.sql` | **10** (`PI01`: 6, `PI02`: 4) |
| PII (`PI01`/`PI02`) | `postgres` | `tests/pii/postgres/V002__clean.sql` | **0** |
| PII (`PI01`/`PI02`) | `mysql` | `tests/pii/mysql/V001__pii_violations.sql` | **14** (`PI01`: 8, `PI02`: 6) |
| PII (`PI01`/`PI02`) | `mysql` | `tests/pii/mysql/V002__clean.sql` | **0** |

**Run each pair with its own dialect.** A proof pair only proves the dialect it was linted with, and
the counts differ per dialect because parse shapes do. `rules-preflight.sh` carries the dialect per
pair for this reason.

Each non-T-SQL pair exists because it exercises a different code path, not just different syntax.
Oracle nests a `DELETE`'s target inside its `FROM` clause. Oracle, PostgreSQL and MySQL all express
copy-out as `CREATE TABLE ... AS SELECT` rather than `SELECT ... INTO`. MySQL renames with a
standalone `RENAME TABLE`, and puts every table of an `UPDATE` inside a `JOIN`.

**The clean file is the important half of each pair.** Every one includes `DELETE FROM untagged WHERE
id IN (SELECT id FROM tagged)`, the `EXISTS` equivalent, a copy between two tagged tables, and a
plain `CREATE TABLE`. The MySQL one also has `UPDATE untagged JOIN tagged ... SET untagged.col = ...`,
which is the case that proves resolving a write target from the `SET` aliases has not started
treating a joined read table as written. A regression there fails the build rather than quietly
over-reporting.

Drop the rows and matching preflight entries for platforms you do not run.

Both numbers count `PI01`/`PI02` only. `V001` also trips `RG01`, `RG06` and `RG09`, and `V002` trips
`RG06` and `RG09` — those files were written to exercise the PII rules' edges, not to be clean under
every rule, so a file's *total* violation count is not the thing to assert.

`V001`'s last statement is a deliberate over-report - a tagged column read in a `CASE`
condition, where the rules report rather than attempt dataflow analysis. It lives in `V001`
rather than `V002` because it *is* reported; the comment above it in the file explains why.
See root `README.md` section 11.

Those counts were measured two ways, with identical results: through `flyway check -code` with the
Redgate SQLFluff bundle (**4.3.0**), once per dialect, and against standalone **SQLFluff 3.4.0**.
Still confirm them against your own CLI before you rely on the exact numbers in CI. Run
`flyway check -code` once per dialect and read the counts back out of the report.

Add a row here for every new rule domain's proof pair — see the root `code-review-rules/README.md` for
the checklist for adding one.

## Reading the output

`flyway check -code` reports through its own summary table plus whatever report formats you've
configured (HTML, JSON, SARIF). The summary table separates custom rules onto their own engine row:

```text
+--------------------+-----------+------------------+----------+
| Engine             | Rule Code | Violations Count | Severity |
+--------------------+-----------+------------------+----------+
| SQLFluff (Redgate) | RG01      | ...              | Error    |
| SQLFluff (Redgate) | RG09      | ...              | Error    |
| SQLFluff (Custom)  | PI01      | 15               | Error    |
| SQLFluff (Custom)  | PI02      | 7                | Error    |
+--------------------+-----------+------------------+----------+
```

(Shape of the table, not a transcript. The `PI01`/`PI02` counts are the verified ones; the `RG` counts
will be whatever the built-in rules find and are not asserted.)

`PI01` + `PI02` account for 22 violations; the rest come from other active rules also matching
statements in the same file, which is expected since `V001__pii_violations.sql` isn't scoped to *only*
trip the PII rules. When counting programmatically, filter to `PI01`/`PI02` specifically rather than
using the total.

## Counting in CI

Request a JSON report and count the codes you care about:

```bash
flyway check -code \
  -check.scope="script" \
  -check.scriptFilename="code-review-rules/tests/pii/V001__pii_violations.sql" \
  -reportFilename=pii-test-report.json

# Assert each code separately. A single combined `--codes PI01,PI02 --expect 22` would still
# pass if PI01 collapsed to 7 while PI02 climbed to 15 - one rule dead, the other over-firing,
# total unchanged. Both runs also fail on any unparsable section in the report, because
# SQLFluff cannot lint what it cannot parse and an unlinted statement reads as a clean one.
python3 central-rules-repo/bootstrap/assert-violations.py pii-test-report.json \
  --codes PI01 --expect 15 --explain
python3 central-rules-repo/bootstrap/assert-violations.py pii-test-report.json \
  --codes PI02 --expect 7 --explain
```

**Use that script rather than a jq path.** The obvious one-liner is
`jq '[.individualResults[].results[].violations[] | select(.rule.code=="PI01")] | length'`, and it
works until the report schema moves — which it does; the report gained a top-level `schemaVersion`
field in engine 13.6.0 for exactly that reason, and the rule code has been documented at both
`.code` and `.rule.code`. A path that stops matching returns `0`, and `0` is what a *broken gate*
returns too. `assert-violations.py` searches the report for rule codes wherever they appear, and when
it finds none on a file that must produce some it says so in a message naming both possible causes.

If the count comes back lower than the table above, don't assume the rule is broken until you've ruled
out the silent-failure modes that produce a low-or-zero count with exit code 0 anyway: the file-size
skip limit, a rule dropped from `sqlfluff.cfg`'s `rules =` line, an emptied manifest, and a stale
ruleset pin. Root `README.md` sections 5, 6 and 10 cover all four, and
`central-rules-repo/bootstrap/rules-preflight.sh` checks for them in one command.
