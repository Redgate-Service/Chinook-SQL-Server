"""PI01 / PI02 - PII-aware code review rules for Flyway check -code.

PI01  DML that writes a PII-tagged column, affects every column of a PII-tagged table, or copies a
      PII-tagged table into an untagged one (INSERT ... SELECT, SELECT ... INTO,
      CREATE TABLE ... AS SELECT).
PI02  Structural change (DROP / TRUNCATE / ALTER / sp_rename / RENAME TABLE) to a table that holds
      PII-tagged columns.

Parse-tree walking and manifest handling live in rules/_shared.py; the tagged objects live in
manifests/pii.json (or wherever PII_MANIFEST_PATH points). docs/pii.md explains both rules in plain
English and lists their known gaps.

Rule authoring reference: https://docs.sqlfluff.com/en/stable/perma/rules.html
"""

from sqlfluff.core.rules import BaseRule, LintResult
from sqlfluff.core.rules.crawlers import SegmentSeekerCrawler

from . import _shared

# Declared here rather than in _shared.py, which stays generic across concerns.
_MANIFEST_FILENAME = "pii.json"
_MANIFEST_ENV_VAR = "PII_MANIFEST_PATH"


def _load_manifest():
    return _shared.load_manifest(_MANIFEST_FILENAME, _MANIFEST_ENV_VAR)


# ---------------------------------------------------------------------------
# PI01 - DML against PII
# ---------------------------------------------------------------------------

class Rule_PI01(BaseRule):
    """DML against a PII-tagged column requires compliance sign-off."""

    # The custom "pii" group lets sqlfluff.cfg target both rules without listing their codes.
    groups = ("all", "pii")
    name = "pii.dml"
    # SegmentSeekerCrawler visits matching statements however deeply nested, including inside a
    # stored-procedure body. These segment names are T-SQL; see _shared.py's dialect warning.
    crawl_behaviour = SegmentSeekerCrawler(
        {
            "insert_statement",
            "update_statement",
            "delete_statement",
            "merge_statement",
            "select_statement",
            # MySQL's REPLACE is an INSERT that deletes any conflicting row first.
            "replace_statement",
            # CREATE TABLE ... AS SELECT. PostgreSQL names this create_table_as_statement; Oracle
            # reuses create_table_statement for both the plain and AS SELECT forms, so the handler
            # checks for a SELECT rather than trusting the segment name.
            "create_table_statement",
            "create_table_as_statement",
        }
    )
    # Plugin rules are lint-only; autofix does not apply, so this must stay False.
    is_fix_compatible = False

    def _eval(self, context):
        m = _load_manifest()
        if m.error:
            # Report the broken manifest as the violation. Returning None instead would look
            # identical to a clean migration in the build log.
            return LintResult(
                anchor=context.segment,
                description=f"PII manifest unusable, gate not enforced: {m.error}",
            )

        stmt = context.segment
        stype = stmt.get_type()

        if stype == "select_statement":
            return self._eval_select_into(stmt, m)

        if stype in ("create_table_statement", "create_table_as_statement"):
            return self._eval_create_as_select(stmt, m)

        target = _shared.target_table(stmt)
        if not target:
            if stype == "update_statement":
                return self._eval_multi_table_update(stmt, m)
            return None
        hit = m.lookup(*target)
        if not hit:
            if stype == "insert_statement":
                return self._eval_insert_copy(stmt, m)
            return None

        key, pii_cols = hit
        shown = m.shown_ref(key, *target)
        verb = stype.replace("_statement", "").upper()

        if "*" in pii_cols:
            return LintResult(
                anchor=stmt,
                description=(
                    f"{verb} on {shown}, which is tagged as holding personal "
                    f"data. Compliance sign-off required."
                ),
            )

        if _shared.affects_whole_row(stmt):
            return LintResult(
                anchor=stmt,
                description=(
                    f"{verb} affects every column of {shown}, including "
                    f"PII-tagged {m.names(pii_cols)}. Compliance sign-off "
                    f"required."
                ),
            )

        overlap = _shared.written_columns(stmt) & pii_cols
        if overlap:
            return LintResult(
                anchor=stmt,
                description=(
                    f"{verb} writes PII-tagged column(s) {m.names(overlap)} "
                    f"on {shown}. Compliance sign-off required."
                ),
            )

        # Nothing tagged is WRITTEN, but a tagged column may be READ to populate an untagged one on
        # the same table (`SET Email = SSN`) - the copy-out concern, within one table.
        #
        # Reported without proving the value reaches the target, since that needs dataflow analysis
        # (see _shared.set_assignments). So `SET Flag = CASE WHEN SSN IS NULL ...` is reported too.
        # Hence "reads" rather than "copies", so a reviewer can dismiss it without reading this code.
        for target_col, target_raw, read_cols in _shared.set_assignments(stmt):
            if target_col in pii_cols:
                continue
            source = read_cols & pii_cols
            if source:
                return LintResult(
                    anchor=stmt,
                    description=(
                        f"{verb} reads PII-tagged {m.names(source)} while "
                        f"writing untagged column {target_raw} on {shown}. If "
                        f"the tagged value reaches that column, the copy is not "
                        f"covered by the PII classification. Compliance "
                        f"sign-off required."
                    ),
                )
        return None

    @staticmethod
    def _eval_select_into(stmt, m):
        """SELECT ... INTO copies rows into a brand new table.

        Reported on the SOURCE side: the copy lands in a table the manifest has never heard of.
        """
        into = _shared.descendants(stmt, {"into_table_clause"})
        if not into:
            return None

        dest = None
        for ref in _shared.descendants(into[0], {"object_reference", "table_reference"}):
            dest = ref.raw.strip()  # original casing, for a readable violation message
            break

        results = []
        for name in _shared.all_tables(stmt):
            hit = m.lookup(*name)
            if not hit:
                continue
            key, pii_cols = hit
            detail = (
                "all columns" if "*" in pii_cols else m.names(pii_cols)
            )
            dest_shown = dest or "another table"
            results.append(
                LintResult(
                    anchor=stmt,
                    description=(
                        f"SELECT INTO copies {m.shown_ref(key, *name)} (PII-tagged "
                        f"{detail}) into {dest_shown}. The copy is not covered "
                        f"by the PII classification. Compliance sign-off "
                        f"required."
                    ),
                )
            )
        return results or None

    @staticmethod
    def _eval_multi_table_update(stmt, m):
        """MySQL's multi-table UPDATE, where every table sits in a JOIN and none is a direct child.

        Write targets come from the aliases on the left of each SET assignment, so a table joined
        only for reading is not reported. See _shared.set_clause_targets().
        """
        results = []
        for name, written in _shared.set_clause_targets(stmt):
            hit = m.lookup(*name)
            if not hit:
                continue
            key, pii_cols = hit
            shown = m.shown_ref(key, *name)
            if "*" in pii_cols:
                results.append(
                    LintResult(
                        anchor=stmt,
                        description=(
                            f"UPDATE on {shown}, which is tagged as holding "
                            f"personal data. Compliance sign-off required."
                        ),
                    )
                )
                continue
            overlap = written & pii_cols
            if overlap:
                results.append(
                    LintResult(
                        anchor=stmt,
                        description=(
                            f"UPDATE writes PII-tagged column(s) "
                            f"{m.names(overlap)} on {shown}. Compliance "
                            f"sign-off required."
                        ),
                    )
                )
        return results or None

    @staticmethod
    def _eval_create_as_select(stmt, m):
        """CREATE TABLE ... AS SELECT copies rows into a brand new table.

        The Oracle and PostgreSQL spelling of T-SQL's SELECT ... INTO, so it is reported the same
        way _eval_select_into() reports that: on the SOURCE side, because the new table is not in
        the manifest. A CREATE TABLE with no SELECT reads nothing and is never reported.
        """
        if not _shared.descendants(stmt, {"select_statement"}):
            return None

        dest = "another table"
        for child in stmt.segments or []:
            if child.get_type() == "table_reference":
                dest = child.raw.strip()
                break

        results = []
        seen = set()
        for name in _shared.source_tables(stmt):
            hit = m.lookup(*name)
            if not hit or hit[0] in seen:
                continue
            seen.add(hit[0])
            key, pii_cols = hit
            detail = "all columns" if "*" in pii_cols else m.names(pii_cols)
            results.append(
                LintResult(
                    anchor=stmt,
                    description=(
                        f"CREATE TABLE AS SELECT copies "
                        f"{m.shown_ref(key, *name)} (PII-tagged {detail}) into "
                        f"{dest}. The copy is not covered by the PII "
                        f"classification. Compliance sign-off required."
                    ),
                )
            )
        return results or None

    @staticmethod
    def _eval_insert_copy(stmt, m):
        """INSERT ... SELECT that reads PII into a table the manifest doesn't tag.

        Only reported when the DESTINATION is untagged - tagged-to-tagged stays inside the
        classification and is deliberately quiet. V002 tests that.
        """
        dest = "another table"
        for child in stmt.segments or []:
            if child.get_type() == "table_reference":
                dest = child.raw.strip()
                break

        results = []
        seen = set()
        for name in _shared.source_tables(stmt):
            hit = m.lookup(*name)
            if not hit or hit[0] in seen:
                continue
            seen.add(hit[0])
            key, pii_cols = hit
            detail = "all columns" if "*" in pii_cols else m.names(pii_cols)
            results.append(
                LintResult(
                    anchor=stmt,
                    description=(
                        f"INSERT copies {m.shown_ref(key, *name)} (PII-tagged {detail}) "
                        f"into {dest}. The copy is not covered by the PII "
                        f"classification. Compliance sign-off required."
                    ),
                )
            )
        return results or None


# ---------------------------------------------------------------------------
# PI02 - structural change against PII
# ---------------------------------------------------------------------------

class Rule_PI02(BaseRule):
    """Structural change to a PII-tagged table requires compliance sign-off."""

    groups = ("all", "pii")
    name = "pii.structure"
    crawl_behaviour = SegmentSeekerCrawler(
        {
            "truncate_table",
            "drop_table_statement",
            "alter_table_statement",
            # MySQL renames with a standalone statement rather than ALTER TABLE. Both the old and
            # new names are direct children, so direct_tables() reports whichever side is tagged.
            "rename_table_statement",
            # execute_script_statement covers EXEC/EXECUTE - this is how sp_rename is reached, since
            # sp_rename is a stored procedure call rather than its own dedicated DDL statement type.
            "execute_script_statement",
        }
    )
    is_fix_compatible = False

    def _eval(self, context):
        m = _load_manifest()
        if m.error:
            return LintResult(
                anchor=context.segment,
                description=f"PII manifest unusable, gate not enforced: {m.error}",
            )

        stmt = context.segment
        stype = stmt.get_type()

        if stype == "execute_script_statement":
            return self._eval_sp_rename(stmt, m)

        results = []
        seen = set()
        # direct_tables(), not all_tables(): a table merely REFERENCED by an ALTER TABLE ... ADD
        # CONSTRAINT ... REFERENCES clause is not itself being changed.
        for name in _shared.direct_tables(stmt):
            hit = m.lookup(*name)
            if not hit or hit[0] in seen:
                continue
            seen.add(hit[0])
            key, pii_cols = hit
            detail = "all columns" if "*" in pii_cols else m.names(pii_cols)
            verb = stype.replace("_statement", "").replace("_", " ").upper()
            results.append(
                LintResult(
                    anchor=stmt,
                    description=(
                        f"{verb} on {m.shown_ref(key, *name)}, which holds PII-tagged "
                        f"{detail}. Compliance sign-off required."
                    ),
                )
            )
        return results or None

    @staticmethod
    def _eval_sp_rename(stmt, m):
        """T-SQL's sp_rename passes its target as a STRING LITERAL, not a table_reference.

        So there is no reference to resolve, and the literal's shape varies ('table',
        'schema.table', 'db.schema.table', 'table.column', 'schema.table.column'). Every plausible
        suffix combination is tested rather than guessing. T-SQL only - other dialects' rename
        syntax needs its own branch.
        """
        if "sp_rename" not in stmt.raw.lower():
            return None

        literals = _shared.descendants(stmt, {"quoted_literal"})
        if not literals:
            return None

        # sp_rename also accepts named arguments, where the target can appear anywhere in the list:
        # `EXEC sp_rename @newname = 'Client', @objname = 'dbo.Customer'`.
        target_literal = literals[0]
        args = _shared.descendants(stmt, {"parameter", "quoted_literal"})
        for i, seg in enumerate(args):
            if seg.get_type() == "parameter" and _shared.normalize_identifier(seg.raw) == "@objname":
                named = [s for s in args[i + 1:]
                         if s.get_type() == "quoted_literal"]
                if named:
                    target_literal = named[0]
                break

        raw = target_literal.raw.strip("'\"")
        parts = [_shared.normalize_identifier(p) for p in raw.split(".") if p.strip()]
        if not parts:
            return None

        # Any trailing pair or single token could be "schema.table" or just "table".
        candidates = set()
        if len(parts) >= 2:
            candidates.add(".".join(parts[-2:]))
        candidates.add(parts[-1])
        if len(parts) >= 3:
            candidates.add(".".join(parts[-3:-1]))
        if len(parts) >= 2:
            candidates.add(parts[-2])

        for cand in candidates:
            bare = cand.split(".")[-1]
            hit = m.lookup(cand, bare)
            if hit:
                key, pii_cols = hit
                detail = "all columns" if "*" in pii_cols else m.names(pii_cols)
                return LintResult(
                    anchor=stmt,
                    description=(
                        f"sp_rename targets '{raw}'. {m.shown(key)} holds "
                        f"PII-tagged {detail}, and renaming a tagged object "
                        f"breaks the link to its classification. Compliance "
                        f"sign-off required."
                    ),
                )

        # None of the candidates matched a table - the last part might instead be a PII-tagged
        # COLUMN name being renamed on an otherwise-untagged table.
        #
        # Matched on the column NAME ALONE across every manifest entry, so it also fires on an
        # untagged table sharing a tagged column name (`sp_rename 'dbo.Invoice.TaxID'` fires via
        # Customer.TaxID). Deliberate, but a false-positive source once the manifest holds generic
        # names, so the message states which kind of match this was.
        if parts[-1] in m.all_columns:
            return LintResult(
                anchor=stmt,
                description=(
                    f"sp_rename targets '{raw}'. No tagged table matched, but "
                    f"'{m.shown(parts[-1])}' matches a column name tagged "
                    f"elsewhere in the manifest, and renaming a tagged object "
                    f"breaks the link to its classification. Confirm whether "
                    f"this object holds personal data - if it does not, this is "
                    f"a name collision and can be dismissed."
                ),
            )
        return None
