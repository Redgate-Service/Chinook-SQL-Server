# Custom Flyway code review rules

This folder is a single SQLFluff plugin package, meant to be dropped into `flyway.toml`'s
`check.sqlfluffCustomRulesPath` wholesale — see the root [README.md](../README.md) for the full
narrative writeup (architecture, wiring, gotchas, rollout advice), and
[central-rules-repo/README.md](../central-rules-repo/README.md) for running this package as one
shared, pinned, read-only ruleset across several Flyway projects rather than copying it into each.
This file is the quick index: what's in here, and how to add to it.

## What's registered right now

| Prefix | Concern | Rule module | Manifest | Doc |
|---|---|---|---|---|
| `PI01` / `PI02` | Personal data (PII) — DML and structural changes against tagged columns/tables | [rules/pii.py](rules/pii.py) | [manifests/pii.json](manifests/pii.json) | [docs/pii.md](docs/pii.md) |

## Folder layout

```
code-review-rules/
├── __init__.py           # SQLFluff plugin entry point - aggregates every domain's rules
├── VERSION               # ruleset version stamp - what the preflight check asserts against
├── sqlfluff.cfg          # which rule codes are active, and at what severity
├── rules/
│   ├── _shared.py        # generic manifest + parse-tree helpers - no domain knowledge, reused by all
│   └── pii.py            # Rule_PI01, Rule_PI02
├── manifests/
│   └── pii.json          # the object/column list PI01/PI02 protect - edit this, not rules/pii.py
├── docs/
│   └── pii.md            # what PI01/PI02 do, in plain English - read this before rules/pii.py
└── tests/
    ├── README.md         # how to run any domain's proof pair with -check.scope="script"
    └── pii/
        ├── V001__pii_violations.sql   # every statement should violate - the "is it firing" proof
        ├── V002__clean.sql            # nothing should violate - the "is it too aggressive" proof
        ├── oracle/                    # same pair for Oracle, which parses DELETE differently
        │   ├── V001__pii_violations.sql
        │   └── V002__clean.sql
        ├── mysql/                     # same pair for MySQL: RENAME TABLE, REPLACE, JOINed UPDATE
        │   ├── V001__pii_violations.sql
        │   └── V002__clean.sql
        └── postgres/                  # same pair for PostgreSQL
            ├── V001__pii_violations.sql
            └── V002__clean.sql
```

See [tests/README.md](tests/README.md) for the exact command to run any domain's proof pair without
setting up a separate scratch Flyway project.

## `VERSION`

A single line, e.g. `3.0.0`. It exists for one reason: when this package is distributed centrally,
"the rules are missing" is a loud failure that Flyway catches, and "the rules are eighteen months
old" is a silent one that nothing catches. The version stamp gives the preflight script in
`central-rules-repo/bootstrap/` something to assert the checkout against.

Bump it in the same commit as the release tag. A tag whose `VERSION` disagrees with it is worse than
no stamp, because the preflight will then report a mismatch that is the ruleset's fault rather than
the consumer's. `rules/_shared.py` exposes `ruleset_version()` for reading it; a missing file returns
`"unknown"` rather than raising, because a version stamp must never break a lint run.

## Adding a new rule module

Say the next concern is "flag changes to financial tables." Here's the checklist, in order:

1. **Pick a free 2-letter prefix** and verify the full padded code you will ship (`FI01`, not `FI`)
   against SQLFluff's class-naming validation before writing anything. Also check it isn't reserved:
   `RG` is Redgate's, and stock SQLFluff reserves the prefixes used by its own rule set — take that
   list from [SQLFluff's rule reference](https://docs.sqlfluff.com/en/stable/perma/rules.html) at
   your version rather than from a snapshot, because the set grows. A rule using a reserved prefix
   is dropped at load time with a warning on stderr and the run continues green, which is easy to
   miss entirely.
2. **Write `rules/financial.py`**, following `rules/pii.py`'s shape: import shared helpers from
   `rules/_shared.py` (parse-tree walking, manifest loading/caching), define `Rule_FI01` /
   `Rule_FI02` classes, and call `_shared.load_manifest("financial.json", "FINANCIAL_MANIFEST_PATH")`
   for its manifest. Don't create a shared abstract base class between rule modules that itself
   inherits from `BaseRule` — SQLFluff validates every `BaseRule` subclass's name, and an intermediate
   helper class that isn't a real rule breaks the whole plugin at load time.
3. **Add `manifests/financial.json`** if the rule needs an object list (most compliance-classification
   rules do; a rule like "block migrations without a ticket reference" wouldn't).
4. **Register it in `__init__.py`**: import the new classes inside `get_rules()` and add them to the
   returned list.
5. **Add the new codes to `sqlfluff.cfg`'s `rules =` line.** This is the mandatory step — a rule that's
   registered but missing from that line loads silently and never runs, with no error. Adding a
   `[sqlfluff:rules:<name>]` section is optional (tested: rules fire with no such section present),
   but add one anyway: it keeps the registered set visible in the config file and gives the rule an
   obvious home if it later gains a parameter.
6. **Write the proof pair** in `tests/financial/` — one file where everything should violate, one
   where nothing should, covering the near-miss cases (reads vs writes, joins vs targets) the way
   `tests/pii/` does.
7. **Write `docs/financial.md`**, following `docs/pii.md`'s shape.
8. **Add a row to the table above**, and a row to the expected-counts table in `tests/README.md`.
9. **Add the new proof pair to the preflight**, in `central-rules-repo/bootstrap/rules-preflight.sh`
   and `.ps1` — a domain whose proof pair isn't asserted in CI is a domain that can stop firing
   without anyone noticing.
10. **Bump `VERSION`** and cut a release tag, so consumers can move to it deliberately.

Nothing in `rules/_shared.py` should need to change for a new domain like this — if it does, that's a
sign the new rule needs something genuinely new (a different parse-tree question), not that the split
between "generic helpers" and "domain rules" was wrong.
