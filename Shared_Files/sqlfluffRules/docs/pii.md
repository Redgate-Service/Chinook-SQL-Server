# PI01 / PI02 — personal data (PII)

Gates any migration that writes to, drops, truncates, or renames a column or table tagged as holding
personal data. Full narrative writeup (architecture, wiring, rollout advice) lives in the root
[README.md](../../README.md); this page is the quick-reference for what the two rules actually do.

## What each rule catches

| Rule | Fires on |
|---|---|
| `PI01` | `INSERT`, `UPDATE`, `DELETE`, `MERGE` that writes a tagged column, or affects every column of a tagged table; `SELECT ... INTO` / `INSERT ... SELECT` that copy a tagged table into an untagged one |
| `PI02` | `DROP`, `TRUNCATE`, `ALTER TABLE` or `sp_rename` against a table holding tagged columns |

`PI01` cares about **writes, not reads** — a tagged column used only in a `WHERE` predicate, or a
tagged table joined/subqueried purely for lookups, is not reported. `PI02` matches at **table level
only** — any structural change to a table holding tagged columns needs a reviewer, regardless of which
specific column the change touches.

## What's tagged

The object list lives in [manifests/pii.json](../manifests/pii.json), not in the rule code. Edit that
file (or generate it from an upstream metadata/classification service) to change what's protected —
never edit [rules/pii.py](../rules/pii.py) to add or remove a tagged object.

Override the manifest path entirely with the `PII_MANIFEST_PATH` environment variable, e.g. for a
pipeline that generates a fresh manifest at the start of each run rather than reading the committed
file. See the root README.md section 4 for the trade-offs between a hand-maintained and a generated
manifest, and [central-rules-repo/README.md](../../central-rules-repo/README.md) for when a product
team should supply its own manifest against the shared rules.

## A note on rule codes, if you are adding a rule module

`PI` was picked after checking it against SQLFluff's class-naming rules and the reserved prefix list.
Two things to verify for any new prefix, in this order, before writing the rule classes:

- It is not reserved. `RG` belongs to Redgate, and stock SQLFluff reserves the prefixes used by its
  own rules — take that list from [SQLFluff's rule reference](https://docs.sqlfluff.com/en/stable/perma/rules.html)
  at the version you are running rather than from a snapshot, because the set grows. A rule whose
  code uses a reserved prefix is **dropped at load time with a warning on stderr, and the run
  continues green** — so the failure looks exactly like a rule that simply never matched anything.
- The full padded code (`XX01`, not `XX`) satisfies SQLFluff's `Rule_<CODE>` class-name validation.
  Check the code you will actually ship, not the prefix in isolation.

## Proving it fires

[tests/pii/V001__pii_violations.sql](../tests/pii/V001__pii_violations.sql) — every statement should be
reported. **22 `PI01`/`PI02` violations** (`PI01`: 15, `PI02`: 7). Assert the two codes separately, not their sum. Other active rules (`RG01`, `RG09`,
and a couple of Flyway's built-in checks) also fire on the same file, since it isn't scoped to trip
*only* the PII rules, so the file's total violation count is higher than 20 — when asserting in CI,
filter to `PI01`/`PI02` specifically rather than counting every violation in the report.

[tests/pii/V002__clean.sql](../tests/pii/V002__clean.sql) — **0 `PI01`/`PI02` violations.** Scope that
to the PII rules: some statements in the file deliberately have no `WHERE` clause, so `RG06` and
`RG09` will report them, correctly. Every statement in this file is a case a naive text-matching rule gets wrong — read it
before touching `rules/pii.py`, since it's the regression suite for the read-vs-write and
alias-resolution logic in `rules/_shared.py`.

Run each file with `flyway check -code -check.rulesDialect=tsql -check.scope="script"
-check.scriptFilename="<path to the file>"` — no separate scratch project or migrations folder
needed. The dialect argument matters: without it these counts are wrong, because `sqlfluff.cfg`'s
`dialect` line is ignored under Flyway. See
[tests/README.md](../tests/README.md) for the exact commands and how to pull the `PI01`/`PI02` count
out of the JSON report. Assert both counts in CI — see the root README.md section 6 for why the exit
code alone doesn't prove the gate is still enforcing anything.

## Known limitations

- Views and synonyms aren't resolved — tagging a base table doesn't catch DML against a view built on
  it.
- Each dialect spells a rename differently: T-SQL uses `sp_rename`, MySQL uses a standalone
  `RENAME TABLE`, Oracle and PostgreSQL use `ALTER TABLE`. All four have a branch; a fifth dialect
  would need its own.
- T-SQL, Oracle, PostgreSQL and MySQL each have a proof pair and all four pass. Any other dialect
  will run but hasn't been proved. Root `README.md` section 11 has the full table.
- A statement SQLFluff can't parse is never linted, so it's never flagged. That's a SQLFluff
  limitation rather than a rule bug, and the rules can't see it happening - the CI assertion on
  unparsable sections is what catches it.
- A tagged column read on the right of a `SET` is reported even when its value can't reach the
  written column (`SET Notes = CASE WHEN Phone IS NULL ...`). Deliberate over-report; the message says
  "reads" rather than "copies" so it can be dismissed without reading the source.
- `sp_rename` on a column whose name matches a tagged column on a *different* table is reported (an
  untagged table's own `Email` column fires via `dbo.Customer.Email` being tagged). Expect noise once
  the manifest holds generic names — `Email` already is one — the message says that no tagged table
  matched.
- A `MERGE` reading tagged data from its `USING` source (rather than `INSERT ... SELECT` or
  `SELECT ... INTO`) isn't reported as a copy.
- Four of the five `sp_rename` literal shapes are covered by the proof pair. The bare `table` form
  (`EXEC sp_rename 'Customer', 'Client'`) goes through the same candidate logic but has no test.

Full limitations list: root README.md, section 11.
