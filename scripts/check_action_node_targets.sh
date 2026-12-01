#!/usr/bin/env bash
# check_action_node_targets.sh — local front door for scripts/check-action-node-targets.py.
#
# WHY A WRAPPER
#   The hosted gate (ci.yml, `fast` + `prod`) gets PyYAML from a throwaway venv. Locally the
#   interpreter is whatever the operator has — python3 here, `python` on a Windows Git Bash
#   checkout, sometimes one with PyYAML and sometimes not. Rather than each gate script
#   re-deriving that, both `./ci.sh` and `./ci-fast.sh` call THIS, so a local run and a hosted
#   run execute the same check with the same fail-loud contract:
#
#     * interpreter already has PyYAML  -> used directly (no network, no venv, ~seconds);
#     * otherwise                       -> throwaway venv + `pip install PyYAML` in a temp
#                                          dir, removed on exit (INCLUDING interrupt);
#     * PyYAML cannot be provided       -> non-zero with an explicit message. It NEVER
#                                          degrades to "nothing to check, carry on": an
#                                          unreadable action.yml is precisely the state that
#                                          hid a node20 action twice in this repo.
#
#   The checker itself still fails closed on its own terms (unknown ref, missing action.yml,
#   network failure) — this script only supplies the interpreter, it never interprets the
#   result. Extra arguments are forwarded to the checker (e.g. a path to scan).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECKER="$REPO_ROOT/scripts/check-action-node-targets.py"

if [[ ! -f "$CHECKER" ]]; then
  echo "==> ACTION RUNTIME CHECK: FAILED — $CHECKER is missing; the gate cannot run." >&2
  exit 1
fi

# python_with_yaml — print the first interpreter on PATH that can already import PyYAML.
python_with_yaml() {
  local candidate
  for candidate in python3 python; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import yaml' >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

if interpreter="$(python_with_yaml)"; then
  exec "$interpreter" "$CHECKER" "$@"
fi

base_python=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1; then
    base_python="$candidate"
    break
  fi
done
if [[ -z "$base_python" ]]; then
  echo "==> ACTION RUNTIME CHECK: FAILED — no python3/python on PATH; install Python 3 + PyYAML." >&2
  exit 1
fi

# Own the scratch dir and remove exactly it — never a shared/globbed path that another
# concurrent gate could be using.
venv_root="$(mktemp -d "${TMPDIR:-/tmp}/samen-action-node-venv.XXXXXX")"
cleanup() { rm -rf "$venv_root"; }
trap cleanup EXIT INT TERM

if ! "$base_python" -m venv "$venv_root/venv" >/dev/null 2>&1; then
  echo "==> ACTION RUNTIME CHECK: FAILED — could not create a venv with $base_python." >&2
  echo "    (a venv is how this gate gets PyYAML without touching system packages)" >&2
  exit 1
fi

# POSIX venv layout vs. a Windows checkout's Scripts/ layout.
if [[ -x "$venv_root/venv/bin/python" ]]; then
  venv_python="$venv_root/venv/bin/python"
else
  venv_python="$venv_root/venv/Scripts/python.exe"
fi

if ! "$venv_python" -m pip install --quiet --disable-pip-version-check PyYAML >/dev/null 2>&1; then
  echo "==> ACTION RUNTIME CHECK: FAILED — could not install PyYAML into the throwaway venv." >&2
  echo "    Offline checkout? Install PyYAML for your own python ('pip install pyyaml') and" >&2
  echo "    re-run; the wrapper uses an interpreter that has it and skips the venv entirely." >&2
  exit 1
fi

"$venv_python" "$CHECKER" "$@"
