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
#
# BOTH MODES SEND THE SAME SQL. --local exists because a workflow dispatch runs
# scripts/deploy-prod.sh on the server, where there is no ssh hop to make (the
# database container is on the same host), and because the server cannot ssh to
# itself. scripts/deploy-prod.sh calls `--local` before the swap, so a dispatch
# and an operator deploy are gated by one query, not two copies of it.
#
# Exit status, so a cron job or a CI step can use it as a gate:
#   0  every count is 0
#   1  at least one count is not 0
#   2  the counts could not be read (connection or output problem)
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
while [[ $# -gt 0 ]]; do
  case "$1" in
    --local)
      LOCAL=1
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

# The counts are the row under the dashed separator of the single result set.
ROW="$(printf '%s\n' "$OUTPUT" | awk '/^-+(\+-+)+$/ { getline; print; exit }')"

if [ -z "$ROW" ]; then
  echo "check-seed-debris: could not read the counts from the output" >&2
  exit 2
fi

DEBRIS=0
for VALUE in $(printf '%s\n' "$ROW" | tr '|' ' '); do
  case "$VALUE" in
    '' ) ;;
    0 ) ;;
    *[!0-9]* )
      echo "check-seed-debris: unexpected count value: $VALUE" >&2
      exit 2
      ;;
    * ) DEBRIS=$((DEBRIS + VALUE)) ;;
  esac
done

if [ "$DEBRIS" -ne 0 ]; then
  echo "check-seed-debris: FAIL — $DEBRIS row(s) in total are seed debris" >&2
  exit 1
fi

exit 0
