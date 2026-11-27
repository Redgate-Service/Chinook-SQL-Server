"""Generic manifest loading and parse-tree helpers, shared by every rule module in this package.

Nothing here knows what "PII" means. Domain-specific rules live in rules/<concern>.py and combine
these helpers with a Manifest lookup. See code-review-rules/README.md to add a concern.

DIALECTS: T-SQL, Oracle, PostgreSQL and MySQL each have a proof pair under tests/pii/ and all four
pass. Any other dialect will run but has not been proved.

Where a statement hangs its target table differs per dialect, which is what target_table() and
direct_tables() depend on, so a new dialect is never safe by assumption. Measured on SQLFluff 3.4.0:
T-SQL puts table_reference directly under delete_statement while Oracle nests it under
from_clause/from_expression/from_expression_element/table_expression (_from_clause_table() handles
that), and MySQL's multi-table UPDATE puts every table inside a JOIN so the target has to come from
the SET assignments instead (set_clause_targets()). Root README.md section 11 has the full table.

Adding a dialect means writing its proof pair FIRST, then widening these helpers until it passes.
Both halves matter: the clean file is what proves a widened lookup has not started treating a table
read in a JOIN or a predicate as a write target.

Plugin API reference: https://docs.sqlfluff.com/en/stable/perma/plugin_dev.html
"""

import json
import os
import re
import threading

# ---------------------------------------------------------------------------
# Manifest loading and validation
# ---------------------------------------------------------------------------

_ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

_CACHE = {}
_CACHE_LOCK = threading.Lock()

# Strips SQL Server [brackets], ANSI "quotes" and MySQL `backticks`, so [dbo].[Customer] and
# DBO.CUSTOMER normalize to one lookup key.
_QUOTES = re.compile(r'[\[\]"`]')


class Manifest:
    """A parsed, validated manifest of protected schema/table/column combinations.

    When `error` is set the caller must report it as a violation rather than treat the object list as
    empty - a gate that goes quiet because its manifest broke looks identical to a clean run.
    """

    __slots__ = ("qualified", "bare", "by_table", "all_columns", "display", "error")

    def __init__(self, error=None):
        self.qualified = set()      # {"dbo.customer", ...} - schema-qualified lookup keys
        self.bare = set()           # {"customer", ...} - unqualified lookup keys
        self.by_table = {}          # lookup key -> {"ssn", ...} or {"*"} for a whole-table tag
        self.all_columns = set()    # every tagged column name, across all tables, for sp_rename
        self.display = {}           # normalized key -> original casing, for violation text
        self.error = error

    def lookup(self, qualified, bare):
        """Return (matched_key, protected_columns) for a table reference, or None if untagged.

        Falls back to the bare table name, so unqualified `UPDATE Customer` matches a `dbo.Customer`
        entry. That also means an unqualified reference over-reports when two schemas share a table
        name, which is the safe direction and is left as-is.
        """
        if qualified in self.qualified:
            return qualified, self.by_table.get(qualified, set())
        if bare in self.bare:
            return bare, self.by_table.get(bare, set())
        return None

    def shown(self, key):
        """The original-cased form of a normalized key, for use in violation messages."""
        return self.display.get(key, key)

    def shown_ref(self, key, qualified=None, bare=None):
        """Name a matched table in a violation message.

        When lookup()'s bare-name fallback matched, printing the manifest entry alone would report
        `UPDATE staging.Customer` as a violation "on dbo.Customer" - a table the statement never
        mentions. Name the reference as written plus the entry it matched instead.
        """
        entry = self.shown(key)
        if qualified and bare and key == bare and qualified != bare:
            return "%s (matched manifest entry %s)" % (qualified, entry)
        return entry

    def names(self, keys):
        """A sorted, comma-joined, original-cased list of column names, for violation messages."""
        return ", ".join(self.display.get(k, k) for k in sorted(keys))


def normalize_identifier(raw):
    """Strip identifier quoting of any flavor and case-fold, for consistent manifest lookups."""
    if not isinstance(raw, str):
        return ""
    return _QUOTES.sub("", raw).strip().lower()


def _parse_manifest(data):
    """Build a Manifest from decoded JSON, validating strictly.

    Any shape problem makes the whole manifest unusable rather than skipping one entry, because a
    half-loaded manifest silently protects less than it appears to. `"columns": []` is rejected as
    ambiguous - use `["*"]` to tag a whole table.
    """
    if not isinstance(data, dict):
        return Manifest(error="manifest root must be a JSON object")

    objects = data.get("objects")
    if not isinstance(objects, list):
        return Manifest(error="'objects' must be a JSON array")
    if not objects:
        return Manifest(error="'objects' is empty - nothing would be protected")

    m = Manifest()
    for i, entry in enumerate(objects):
        where = f"objects[{i}]"
        if not isinstance(entry, dict):
            return Manifest(error=f"{where} must be a JSON object")

        raw_schema = entry.get("schema", "")
        raw_table = entry.get("table")
        if not isinstance(raw_table, str) or not raw_table.strip():
            return Manifest(error=f"{where} 'table' must be a non-empty string")
        if not isinstance(raw_schema, str):
            return Manifest(error=f"{where} 'schema' must be a string")

        cols = entry.get("columns")
        if not isinstance(cols, list):
            return Manifest(
                error=f"{where} 'columns' must be a JSON array, got "
                f"{type(cols).__name__}"
            )
        if not cols:
            return Manifest(
                error=f"{where} 'columns' is empty. Use [\"*\"] to tag the "
                f"whole table, or omit the entry."
            )
        for c in cols:
            if not isinstance(c, str) or not c.strip():
                return Manifest(
                    error=f"{where} 'columns' must contain non-empty strings"
                )

        schema = normalize_identifier(raw_schema)
        table = normalize_identifier(raw_table)
        key = f"{schema}.{table}" if schema else table
        normalized_cols = {normalize_identifier(c) for c in cols}

        m.qualified.add(key)
        m.bare.add(table)
        m.by_table.setdefault(key, set()).update(normalized_cols)
        m.by_table.setdefault(table, set()).update(normalized_cols)
        m.all_columns.update(c for c in normalized_cols if c != "*")

        raw_key = f"{raw_schema}.{raw_table}" if raw_schema else raw_table
        m.display[key] = raw_key
        m.display.setdefault(table, raw_key)
        for c in cols:
            m.display.setdefault(normalize_identifier(c), c)

    return m


def load_manifest(filename, env_var):
    """Load and cache the manifest for one compliance concern.

    filename  - resolved relative to the manifests/ folder, e.g. "pii.json".
    env_var   - environment variable overriding that path entirely. An absolute value is used as-is;
                a relative one resolves against the package root, NOT the working directory, so it
                behaves the same wherever SQLFluff is invoked from.

    Cached per resolved path for the process lifetime. A manifest that fails to load is deliberately
    not cached, so a transient read error cannot poison the rest of the run.
    """
    path = os.environ.get(env_var) or os.path.join("manifests", filename)
    resolved = path if os.path.isabs(path) else os.path.join(_ROOT_DIR, path)

    with _CACHE_LOCK:
        cached = _CACHE.get(resolved)
        if cached is not None and cached.error is None:
            return cached
        try:
            with open(resolved, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except OSError as exc:
            return Manifest(error=f"cannot read {resolved}: {exc}")
        except ValueError as exc:
            return Manifest(error=f"{resolved} is not valid JSON: {exc}")
        except Exception as exc:  # noqa - never crash the lint run over a bad manifest
            return Manifest(error=f"{resolved} could not be loaded: {exc}")

        try:
            m = _parse_manifest(data)
        except Exception as exc:  # noqa - never crash the lint run over a bad manifest
            m = Manifest(error=f"{resolved} could not be parsed: {exc}")

        if m.error is None:
            _CACHE[resolved] = m
        return m


def ruleset_version():
    """The package's VERSION file, or "unknown". Never raises - the preflight asserts on this, the
    rules do not care."""
    try:
        with open(os.path.join(_ROOT_DIR, "VERSION"), "r", encoding="utf-8") as fh:
            return fh.read().strip() or "unknown"
    except Exception:  # noqa - a version stamp must never break a lint run
        return "unknown"


# ---------------------------------------------------------------------------
# Parse-tree helpers
# ---------------------------------------------------------------------------

def descendants(segment, types):
    """Every descendant segment of the given type(s), in document order, excluding `segment`.

    Document order is load-bearing: sp_rename names its target in its FIRST string argument.
    """
    return [seg for seg in segment.recursive_crawl(*types) if seg is not segment]


def ref_name(ref):
    """(qualified, bare) normalized names for a table reference, or None if it has no identifiable
    name."""
    parts = [
        normalize_identifier(p.raw)
        for p in ref.recursive_crawl("naked_identifier", "quoted_identifier")
    ]
    parts = [p for p in parts if p]
    if not parts:
        return None
    bare = parts[-1]
    qualified = ".".join(parts[-2:]) if len(parts) >= 2 else bare
    return qualified, bare


def alias_map(statement):
    """{alias: (qualified, bare)} for every table in this statement's FROM/JOIN clauses.

    T-SQL allows the write target to be an alias declared in a later FROM, e.g.
    `UPDATE c SET c.SSN = '1' FROM dbo.Customer AS c`. Without resolving it, target_table() would
    match nothing and silently under-report.
    """
    aliases = {}
    for clause in descendants(statement, {"from_expression_element"}):
        ref, alias = None, None
        for child in clause.recursive_crawl("table_reference", "alias_expression"):
            if child.get_type() == "table_reference" and ref is None:
                ref = ref_name(child)
            elif child.get_type() == "alias_expression":
                names = [
                    normalize_identifier(p.raw)
                    for p in child.recursive_crawl(
                        "naked_identifier", "quoted_identifier"
                    )
                ]
                names = [n for n in names if n]
                if names:
                    alias = names[-1]
        if ref and alias:
            aliases[alias] = ref
    return aliases


# Segments that only WRAP a FROM target. Following these reaches a nested table_reference without
# ever entering a subquery, JOIN condition or predicate.
_FROM_WRAPPERS = frozenset({
    "from_clause", "from_expression", "from_expression_element", "table_expression",
})


def _from_clause_table(statement):
    """The first table in a statement's own FROM clause, for dialects that nest the target there.

    T-SQL hangs a DELETE's target directly off delete_statement, but Oracle nests it under
    from_clause/from_expression/from_expression_element/table_expression - so target_table()'s
    direct-children scan finds nothing and a plain `DELETE FROM Customer` goes unreported.

    Only the wrapper segments above are followed, never a subquery or a predicate, so a tagged table
    read in a WHERE or EXISTS still cannot be mistaken for the delete target. tests/pii/oracle/
    covers both directions.
    """
    for child in statement.segments or []:
        if child.get_type() == "table_reference":
            return ref_name(child)
        if child.get_type() in _FROM_WRAPPERS:
            found = _from_clause_table(child)
            if found:
                return found
    return None


def target_table(statement):
    """The table this statement writes to, with aliases resolved.

    Only the first table_reference among the statement's DIRECT children, never one nested in a
    subquery, JOIN or MERGE USING clause - in those the table is read to locate rows, not written.
    That exclusion is what keeps V002 quiet and must not be weakened.

    A DELETE with no direct table_reference falls back to _from_clause_table(), which is how Oracle
    nests its target. The fallback follows FROM wrappers only, so the exclusion above still holds.
    """
    target = None
    for child in statement.segments or []:
        if child.get_type() == "table_reference":
            target = ref_name(child)
            break
    if not target and statement.get_type() == "delete_statement":
        # Scoped to DELETE, which is the only statement measured as nesting its target this way.
        # UPDATE, INSERT and MERGE already resolve on every dialect tested.
        target = _from_clause_table(statement)
    if not target:
        return None

    qualified, bare = target
    if qualified == bare:
        # An unqualified name may be an alias declared in a FROM/JOIN rather than a real table.
        resolved = alias_map(statement).get(bare)
        if resolved:
            return resolved
    return target


def all_tables(statement):
    """Every table this statement references anywhere in its parse tree - reads AND writes."""
    out = []
    for ref in descendants(statement, {"table_reference"}):
        name = ref_name(ref)
        if name:
            out.append(name)
    return out


def direct_tables(statement):
    """Tables named as a DIRECT child of the statement, not inside a nested clause.

    DROP, TRUNCATE and ALTER name their target as a direct child, so a table merely referenced by an
    ALTER TABLE ... ADD CONSTRAINT ... REFERENCES clause is correctly excluded.
    """
    out = []
    for child in statement.segments or []:
        if child.get_type() == "table_reference":
            name = ref_name(child)
            if name:
                out.append(name)
    return out


def source_tables(statement):
    """Tables this statement reads from, excluding whichever table(s) it writes to directly."""
    written = {id(c) for c in statement.segments or []
               if c.get_type() == "table_reference"}
    out = []
    for ref in descendants(statement, {"table_reference"}):
        if id(ref) in written:
            continue
        name = ref_name(ref)
        if name:
            out.append(name)
    return out


def column_names(segment):
    """Bare (unqualified) column names referenced anywhere under the given segment."""
    return {
        normalize_identifier(c.raw.split(".")[-1])
        for c in descendants(segment, {"column_reference"})
    }


def written_columns(statement):
    """Bare names of columns this statement WRITES, not merely reads.

    UPDATE   - the left-hand side of each SET assignment only. A column read in a WHERE predicate or
               on the right of an assignment is a read.
    INSERT   - the explicit column list, if there is one. No list means every column; that is
               affects_whole_row()'s job.
    MERGE    - SET clauses plus the WHEN NOT MATCHED INSERT column list, since either branch writes.
    DELETE   - none; a whole-row operation, see affects_whole_row().
    """
    stype = statement.get_type()
    cols = set()

    if stype in ("update_statement", "merge_statement"):
        # The first column_reference in a set_clause is the assignment target. Sweeping the whole
        # set_clause_list would also collect right-hand-side reads, reporting
        # `SET Email = CASE WHEN SSN IS NULL ...` as writing SSN.
        set_clauses = descendants(statement, {"set_clause"})
        if set_clauses:
            for set_clause in set_clauses:
                assigned = descendants(set_clause, {"column_reference"})
                if assigned:
                    cols.add(normalize_identifier(assigned[0].raw.split(".")[-1]))
        else:
            # A dialect emitting no set_clause segments would otherwise report no writes at all.
            for set_list in descendants(statement, {"set_clause_list"}):
                cols |= column_names(set_list)

    if stype == "merge_statement":
        # A MERGE's INSERT branch writes columns that never appear in a set_clause_list.
        for clause in descendants(statement, {"merge_when_not_matched_clause"}):
            for br in descendants(clause, {"bracketed"}):
                found = column_names(br)
                if found:
                    cols |= found
                    break

    if stype == "insert_statement":
        for child in statement.segments or []:
            if child.get_type() == "bracketed":
                cols |= column_names(child)
                break

    return cols


def set_assignments(statement):
    """[(target, target_as_written, {columns_read_on_the_right})] for each SET assignment.

    Lets a rule tell `SET Email = SSN`, which lands personal data in an unclassified column, from a
    plain write. Cannot tell whether the column read actually reaches the target - in
    `SET Email = CASE WHEN SSN IS NULL ...` it does not, and proving that needs dataflow analysis. So
    callers must word a hit as "a tagged column was read here", not as a proven copy.
    """
    out = []
    for set_clause in descendants(statement, {"set_clause"}):
        refs = descendants(set_clause, {"column_reference"})
        if not refs:
            continue
        target_raw = refs[0].raw.split(".")[-1].strip()
        target = normalize_identifier(target_raw)
        read = {normalize_identifier(r.raw.split(".")[-1]) for r in refs[1:]}
        out.append((target, target_raw, read))
    return out


def set_clause_targets(statement):
    """[((qualified, bare), {columns_written})] for an UPDATE whose targets sit inside a JOIN.

    MySQL's multi-table UPDATE puts every table in a from_expression, so target_table() finds no
    direct child to work from. The tables actually written are whichever aliases appear on the LEFT
    of a SET assignment, which is also what keeps the read/write distinction intact: a table joined
    only for reading never appears there, so it cannot be reported as a write target.
    """
    aliases = alias_map(statement)
    cols_by_table, order = {}, []
    for set_clause in descendants(statement, {"set_clause"}):
        refs = descendants(set_clause, {"column_reference"})
        if not refs:
            continue
        parts = [
            normalize_identifier(p.raw)
            for p in refs[0].recursive_crawl("naked_identifier", "quoted_identifier")
        ]
        parts = [p for p in parts if p]
        if len(parts) < 2:
            continue
        resolved = aliases.get(parts[-2])
        if not resolved:
            continue
        if resolved not in cols_by_table:
            cols_by_table[resolved] = set()
            order.append(resolved)
        cols_by_table[resolved].add(parts[-1])
    return [(name, cols_by_table[name]) for name in order]


def affects_whole_row(statement):
    """True when this statement affects every column of its target, not just some.

    A MERGE's DELETE branch is matched on the merge_delete_clause segment, never by searching the
    statement text - `SET Email = 'then delete'` must not trigger this, and V002 tests that.

    MySQL's REPLACE always counts: it deletes any conflicting row outright before inserting, so
    columns absent from its column list are lost rather than left alone.
    """
    stype = statement.get_type()
    if stype in ("delete_statement", "replace_statement"):
        return True
    if stype == "merge_statement":
        if descendants(statement, {"merge_delete_clause"}):
            return True
    if stype == "insert_statement":
        return not any(
            c.get_type() == "bracketed" and column_names(c)
            for c in statement.segments or []
        )
    return False
