#!/usr/bin/env bash
# While copies are swapped the OLD code still runs on the schema the new code has already migrated, and after a rollback
# it does so for good. So a migration may only ADD; removing or reshaping waits for a later release, when no running code
# uses the old shape. This refuses PostgreSQL migrations that break the code before them, unless the file says why it is
# safe:   -- rolling-safe: <reason>
#   migration-compat.sh <running-ref> [new-ref] [pathspec]   # default HEAD and '*migrations/*.sql'
#   migration-compat.sh --self-test
# Down files (*.down.sql) and the part after "-- +goose Down" are not looked at.
# shortcut: a pattern list, not a SQL parser. New UNIQUE/CHECK/FK constraints, row security policies, data rewrites and
# locks need a human look (references/pitfalls.md); use a real linter such as squawk when one slips through.
set -euo pipefail

check() { # stdin = one migration file; prints the offending Up statements
  python3 -c '
import re, sys
src = sys.stdin.read()
up = src.split("-- +goose Down")[0]
up = up.split("-- +goose Up", 1)[-1]
up = re.sub(r"/\*.*?\*/", " ", up, flags=re.S)
up = re.sub(r"--[^\n]*", " ", up)
# function bodies do not run now, a DO block does
up = re.sub(r"(\bDO\s+(?:LANGUAGE\s+\w+\s+)?)?(\$\w*\$)(.*?)\2", lambda m: " ; " + m[3] + " ; " if m[1] else " ", up, flags=re.S | re.I)
BAD = [
    (r"\bDROP\s+(TABLE|VIEW|MATERIALIZED\s+VIEW|FUNCTION|TYPE|SCHEMA|SEQUENCE)\b", "drops an object"),
    (r"\bALTER\s+TABLE\b.*\bDROP\s+(COLUMN\s+)?(?!CONSTRAINT\b|DEFAULT\b|NOT\b|IDENTITY\b|EXPRESSION\b)[\"\w]+", "drops a column"),
    (r"\bRENAME\b", "renames"),
    (r"\bALTER\s+(COLUMN\s+)?[\"\w]+\s+(SET\s+DATA\s+)?TYPE\b", "changes a column type"),
    (r"\bSET\s+NOT\s+NULL\b", "makes a column required"),
    (r"\bDROP\s+DEFAULT\b", "removes a default old inserts rely on"),
    (r"\bTRUNCATE\b", "empties a table"),
]
for stmt in up.split(";"):
    s = " ".join(stmt.split()).upper()
    if not s: continue
    why = [w for p, w in BAD if re.search(p, s)]
    # each ADD COLUMN clause on its own: required without a default breaks old inserts
    for clause in re.split(r",\s*(?=ADD\b|ALTER\b|DROP\b)", s):
        if re.search(r"\bADD\s+(COLUMN\s+)?(IF\s+NOT\s+EXISTS\s+)?(?!CONSTRAINT\b)[\"\w]+\s.*\bNOT\s+NULL\b", clause) and "DEFAULT" not in clause and "GENERATED" not in clause:
            why.append("adds a required column without a default")
    if why: print(f"  {s[:160]}  <- {chr(44).join(sorted(set(why)))}")
'
}

if [ "${1:-}" = --self-test ]; then
  t() { local got; got=$(printf -- '-- +goose Up\n%s\n-- +goose Down\nDROP TABLE x;\n' "$2" | check)
    if { [ "$1" = bad ] && [ -n "$got" ]; } || { [ "$1" = ok ] && [ -z "$got" ]; }; then :; else echo "self-test FAIL: $1: $2" >&2; exit 1; fi; }
  t bad 'ALTER TABLE a DROP COLUMN b;'
  t bad 'ALTER TABLE a DROP b;'
  t bad 'DROP TABLE a;'
  t bad 'DROP FUNCTION f();'
  t bad 'ALTER TABLE a RENAME COLUMN b TO c;'
  t bad 'ALTER TABLE a ALTER COLUMN b TYPE bigint;'
  t bad $'ALTER TABLE a ALTER COLUMN b\n  SET NOT NULL;'
  t bad 'ALTER TABLE a ALTER COLUMN b DROP DEFAULT;'
  t bad 'ALTER TABLE a ADD COLUMN "b" text NOT NULL;'
  t bad $'ALTER TABLE a ADD COLUMN b text\n  NOT NULL;'
  t bad "ALTER TABLE a ADD COLUMN b text NOT NULL, ADD COLUMN c int DEFAULT 0;"
  t bad 'TRUNCATE a;'
  t bad 'ALTER TABLE a ALTER b TYPE bigint;'
  t bad $'DO $$ BEGIN ALTER TABLE a DROP COLUMN b; END $$;'
  t ok  "ALTER TYPE mood ADD VALUE 'x';"
  t ok  "ALTER TABLE a ADD COLUMN b text NOT NULL DEFAULT '';"
  t ok  'ALTER TABLE a ADD COLUMN free_until timestamptz;'
  t ok  'CREATE TABLE a (id uuid NOT NULL);'
  t ok  'DROP INDEX IF EXISTS a_idx;'
  t ok  'DROP POLICY IF EXISTS p ON a;'
  t ok  'ALTER TABLE a DROP CONSTRAINT a_chk;'
  t ok  'ALTER TABLE a ALTER COLUMN b DROP NOT NULL;'
  t ok  'ALTER TABLE a ADD CONSTRAINT c CHECK (NOT s OR b IS NOT NULL);'
  t ok  '-- DROP TABLE in a comment'
  t ok  $'CREATE FUNCTION f() RETURNS void AS $$ BEGIN DROP TABLE tmp; END $$ LANGUAGE plpgsql;'
  echo "migration-compat self-test ok"; exit 0
fi

from=${1:?usage: migration-compat.sh <running-ref> [new-ref] [pathspec]}; to=${2:-HEAD}; paths=${3:-*migrations/*.sql}
files=$(git diff --name-only --diff-filter=AMR "$from" "$to" -- ":(top)$paths" ':(top,exclude)*.down.sql')
bad=0
while read -r f; do
  [ -n "$f" ] || continue
  body=$(git show "$to:$f")
  grep -q '^-- rolling-safe: .' <<<"$body" && continue
  hits=$(check <<<"$body")
  [ -z "$hits" ] || { echo "$f: breaks the code that is still running (add first, remove in a later release):" >&2; echo "$hits" >&2; bad=1; }
done <<<"$files"
exit $bad
