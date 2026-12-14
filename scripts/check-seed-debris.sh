#!/usr/bin/env bash
# scripts/check-seed-debris.sh — the production seed-debris check as one command.
#
# Runs the same four counts as `mix samenerp.seed_debris`
# (samenerp/lib/mix/tasks/samenerp.seed_debris.ex) against the production
# database. A release image has no Mix, so the task cannot run on the host; this
# script sends the counts as ONE query inside `BEGIN READ ONLY`, so the server
# refuses any write.
#
#   scripts/check-seed-debris.sh            # from an operator machine: over ssh
#   scripts/check-seed-debris.sh --local    # ON the server: through docker exec
#   scripts/check-seed-debris.sh --self-test  # no database: prove it can report a failure
#
# BOTH MODES SEND THE SAME SQL. --local exists because a workflow dispatch runs
# scripts/deploy-prod.sh on the server, where there is no ssh hop to make (the
# database container is on the same host), and because the server cannot ssh to
# itself. scripts/deploy-prod.sh calls `--local` before the swap, so a dispatch
# and an operator deploy are gated by one query, not two copies of it.
#
# THIS SCRIPT OWNS THE PARSING. It reads the count row out of the psql table it
# prints and turns it into an exit status; no caller parses that table. A deploy
# gate runs `--self-test` first and refuses a script whose self-test does not
# exit 1: a script that predates that (c1bbb281 and earlier) always exits 0, so
# its exit alone could not gate anything.
#
# Exit status, so a cron job or a CI step can use it as a gate:
#   0  every count is 0
#   1  at least one count is not 0
#   2  the counts could not be read (connection or output problem)
#
# It runs on a schedule in .github/workflows/seed-debris.yml (daily), so debris
# turns up in the Actions tab before an operator starts a deploy.
#
# Overridable from the environment:
#   DEPLOY_HOST      ssh target           (default: ubuntu@65.109.232.89; ssh mode only)
#   DB_CONTAINER     database container   (default: samenerp-db-1)
#   DB_NAME          database name        (default: samenerp)
#   DB_USER          database role        (default: postgres)
#   OPERATOR_ORG_ID  well-known operator org id
#
# It prints counts only — no ids, emails or other values. Every count should be
# 0; a number that is not 0 needs a look before anything is deleted.
set -euo pipefail

usage() {
  sed -n '/^#   scripts\/check-seed-debris.sh/,/^# Exit status/p' "${BASH_SOURCE[0]}" |
    sed 's/^# \{0,1\}//'
}

LOCAL=0
SELF_TEST=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --local)
      LOCAL=1
      shift
      ;;
    --self-test)
      SELF_TEST=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "check-seed-debris: unknown argument: $1 (try --help)" >&2
      exit 2
      ;;
  esac
done

HOST="${DEPLOY_HOST:-ubuntu@65.109.232.89}"
DB_CONTAINER="${DB_CONTAINER:-samenerp-db-1}"
DB_NAME="${DB_NAME:-samenerp}"
DB_USER="${DB_USER:-postgres}"
OPERATOR_ORG_ID="${OPERATOR_ORG_ID:-0f000000-0000-4000-8000-0000000000aa}"

# The ONLY parser of the count table: sum the numbers in the data row, which is
# the line under the dashed separator. Prints the sum, prints nothing when the
# row cannot be read. Every caller below goes through this, --self-test included,
# so a change to the table format is made in one place and proven there.
sum_counts() {
  printf '%s\n' "$1" | awk '
    /^-+(\+-+)+$/ {
      getline
      if ($0 !~ /^[0-9 |]+$/) exit 1
      total = 0
      n = split($0, field, /[^0-9]+/)
      for (i = 1; i <= n; i++) total += field[i]
      print total
      exit
    }
  '
}

SQL="$(cat <<SQL
BEGIN READ ONLY;

SELECT
  (SELECT count(*)
     FROM eoo_org
    WHERE eoo_plan = 'operator'
      AND eoo_id <> '${OPERATOR_ORG_ID}'::uuid) AS debris_orgs,
  (SELECT count(*)
     FROM eou_user u
     JOIN eoo_org o ON o.eoo_id = u.eou_org_id
    WHERE o.eoo_plan = 'operator'
      AND o.eoo_id <> '${OPERATOR_ORG_ID}'::uuid) AS users_in_debris_orgs,
  (SELECT count(*)
     FROM eom_membership m
     JOIN eoo_org o ON o.eoo_id = m.eom_org_id
    WHERE o.eoo_plan = 'operator'
      AND o.eoo_id <> '${OPERATOR_ORG_ID}'::uuid) AS memberships_in_debris_orgs,
  (SELECT count(*)
     FROM eoc_credential c
    WHERE NOT EXISTS (
            SELECT 1 FROM eou_user u WHERE u.eou_credential_id = c.eoc_id
          )) AS credentials_without_user;

COMMIT;
SQL
)"

if [ "$SELF_TEST" -eq 1 ]; then
  # A table with known debris, shaped like psql's output, fed through the same
  # parser. A parser that works sums it to 3, which the tail below turns into
  # exit 1 — the status a deploy gate insists on. No database is touched.
  OUTPUT="$(cat <<'TABLE'
BEGIN
 debris_orgs | users_in_debris_orgs | memberships_in_debris_orgs | credentials_without_user
-------------+----------------------+----------------------------+--------------------------
           1 |                    1 |                          1 |                        0
(1 row)

COMMIT
TABLE
)"
  printf '%s\n' "$OUTPUT"
else
  # The SQL travels on stdin in both modes, so nothing is written to the host or
  # the container. The output is kept so the counts can be checked without a
  # second query.
  set +e
  if [ "$LOCAL" -eq 1 ]; then
    OUTPUT="$(docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" \
      -v ON_ERROR_STOP=1 -f - <<<"$SQL")"
    RUN_STATUS=$?
  else
    OUTPUT="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" \
      "docker exec -i $DB_CONTAINER psql -U $DB_USER -d $DB_NAME -v ON_ERROR_STOP=1 -f -" \
      <<<"$SQL")"
    RUN_STATUS=$?
  fi
  set -e

  printf '%s\n' "$OUTPUT"

  if [ "$RUN_STATUS" -ne 0 ]; then
    echo "check-seed-debris: the query did not run (exit $RUN_STATUS)" >&2
    exit 2
  fi
fi

DEBRIS_SUM="$(sum_counts "$OUTPUT")" || DEBRIS_SUM=""

if [ -z "$DEBRIS_SUM" ]; then
  echo "check-seed-debris: could not read the counts from the output" >&2
  exit 2
fi

if [ "$DEBRIS_SUM" -ne 0 ]; then
  echo "check-seed-debris: FAIL — $DEBRIS_SUM row(s) in total are seed debris" >&2
  exit 1
fi

exit 0
