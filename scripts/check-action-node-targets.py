#!/usr/bin/env python3
"""check-action-node-targets.py — fail if any workflow action runs on a deprecated Node.

WHY THIS EXISTS
    GitHub deprecates Node runtimes on a schedule; the runner keeps working, so the only
    signal is one `##[warning]Node.js 20 is deprecated …` line buried in a job log. Reading
    logs by hand missed it twice (see the cache/checkout/setup-node/upload-artifact moves and
    docs.yml's upload-pages-artifact bump). This gate answers the question offline from the
    workflows themselves, in seconds, rather than after a 20–60 minute hosted run.

WHAT IT CHECKS
    Every `uses:` in .github/workflows/*.yml, resolved to the action's OWN `runs.using:` at
    that exact ref — the version that will actually execute, not what its README says:
      * a plain action          -> its action.yml `runs.using`
      * a COMPOSITE action      -> recursed into, so `actions/upload-pages-artifact@v5`
                                   is judged by the `upload-artifact` IT pins inside itself.
                                   This is the case a grep over the workflows cannot see:
                                   v3 pinned upload-artifact@v4 (node20), v5 pins v7 (node24).
      * a reusable workflow     -> recursed into (its own jobs' steps are checked too).
      * `./local/action`        -> read from this checkout.
      * `docker://…`            -> skipped, no Node runtime.
    Deprecated = node12 / node16 / node20. Anything that cannot be resolved (unknown ref,
    missing action.yml, network failure, no `runs.using:`) FAILS, because "could not tell"
    must never read as "clean" — that is how the deprecation crept back in before.

USAGE
    python scripts/check-action-node-targets.py                # whole repo, exit 0/1
    python scripts/check-action-node-targets.py PATH…          # files or dirs to scan
    SAMEN_ACTIONS_OFFLINE=1 …                                  # cached/plain refs only (rarely useful; still fails closed)

    Needs PyYAML and network access to raw.githubusercontent.com (each distinct action.yml is
    fetched once per run, never cached across runs, so a moved tag cannot give a stale pass).
"""

from __future__ import annotations

import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover - environment guard, not logic
    sys.exit(
        "==> ACTION RUNTIME CHECK: FAILED — PyYAML is required to read action.yml "
        "(python -m pip install pyyaml)"
    )

DEPRECATED = {"node12", "node16", "node20"}
RAW = "https://raw.githubusercontent.com/{owner}/{repo}/{ref}/{path}"
# owner/repo[/sub/dir]@ref
ACTION_RE = re.compile(r"^(?P<owner>[^/@\s]+)/(?P<repo>[^/@\s]+)(?P<sub>/[^@\s]*)?@(?P<ref>[^@\s]+)$")
# owner/repo/.github/workflows/x.yml@ref
WORKFLOW_RE = re.compile(
    r"^(?P<owner>[^/@\s]+)/(?P<repo>[^/@\s]+)/(?P<path>\.github/workflows/[^@\s]+\.ya?ml)@(?P<ref>[^@\s]+)$"
)
USES_LINE_RE = re.compile(r"""^\s*(?:-\s*)?uses:\s*(?P<v>.+?)\s*$""")

_MANIFEST: dict[str, str] = {}


class Unresolved(Exception):
    pass


def iter_uses(text: str):
    """Yield (line_number, uses_value) for every `uses:` line, comments/quotes stripped."""
    for lineno, line in enumerate(text.splitlines(), 1):
        m = USES_LINE_RE.match(line)
        if not m:
            continue
        value = m.group("v")
        if value[:1] in ("'", '"'):
            quote = value[0]
            end = value.find(quote, 1)
            value = value[1:end] if end > 0 else value.strip(quote)
        else:
            value = value.split("#", 1)[0].strip()
        if value:
            yield lineno, value


def http_get(url: str) -> str:
    request = urllib.request.Request(url, headers={"User-Agent": "samen-action-node-targets"})
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return response.read().decode("utf-8")
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError) as exc:
        raise Unresolved(f"cannot fetch {url} ({exc})") from exc


def fetch_manifest(owner: str, repo: str, sub: str, ref: str) -> str:
    """Return the action.yml text for owner/repo[/sub]@ref, trying .yml then .yaml."""
    cache_key = f"{owner}/{repo}{sub}@{ref}"
    if cache_key in _MANIFEST:
        return _MANIFEST[cache_key]
    if os.environ.get("SAMEN_ACTIONS_OFFLINE") == "1":
        raise Unresolved(f"offline mode: {cache_key} has not been resolved yet in this run")
    base = sub.strip("/")
    prefix = f"{base}/" if base else ""
    last_error = ""
    for name in ("action.yml", "action.yaml"):
        try:
            text = http_get(RAW.format(owner=owner, repo=repo, ref=ref, path=prefix + name))
        except Unresolved as exc:
            last_error = str(exc)
            continue
        _MANIFEST[cache_key] = text
        return text
    raise Unresolved(f"no action.yml at {cache_key} ({last_error})")


def resolve(uses: str, root: Path, chain: tuple[str, ...], depth: int, found: list, seen: set):
    """Resolve one `uses:` value; append (chain, target) leaves to `found`."""
    if depth > 8:
        raise Unresolved(f"{' -> '.join(chain)} (nesting deeper than 8 — refusing to guess)")
    if uses.startswith("docker://"):
        found.append((chain + (uses,), "docker"))  # no Node runtime to judge
        return

    workflow = WORKFLOW_RE.match(uses)
    if workflow:  # reusable workflow: its steps run in this pipeline too
        key = f"workflow:{uses}"
        if key in seen:
            return
        seen.add(key)
        url = RAW.format(
            owner=workflow["owner"], repo=workflow["repo"], ref=workflow["ref"], path=workflow["path"]
        )
        text = http_get(url)
        for _, nested in iter_uses(text):
            resolve(nested, root, chain + (uses,), depth + 1, found, seen)
        return

    if uses.startswith("./"):  # action living in this checkout
        local = root / uses[2:]
        text = ""
        for name in ("action.yml", "action.yaml"):
            candidate = local / name
            if candidate.is_file():
                text = candidate.read_text(encoding="utf-8")
                break
        if not text:
            raise Unresolved(f"{' -> '.join(chain + (uses,))}: no action.yml in {local}")
        handle_manifest(text, root, chain + (uses,), depth, found, seen)
        return

    action = ACTION_RE.match(uses)
    if not action:
        raise Unresolved(f"{' -> '.join(chain + (uses,))}: not an owner/repo[/path]@ref reference")
    text = fetch_manifest(action["owner"], action["repo"], action["sub"] or "", action["ref"])
    handle_manifest(text, root, chain + (uses,), depth, found, seen)


def handle_manifest(text, root, chain, depth, found, seen):
    try:
        manifest = yaml.safe_load(text)
    except yaml.YAMLError as exc:
        raise Unresolved(f"{' -> '.join(chain)}: action.yml does not parse ({exc})") from exc
    runs = (manifest or {}).get("runs")
    if not isinstance(runs, dict) or "using" not in runs:
        raise Unresolved(f"{' -> '.join(chain)}: action.yml declares no `runs.using:`")
    using = str(runs["using"]).strip()

    if using == "composite":
        steps = runs.get("steps") or []
        if not steps:
            raise Unresolved(f"{' -> '.join(chain)}: composite action with no steps")
        for step in steps:
            if not isinstance(step, dict):
                continue
            nested = step.get("uses")
            if not nested:
                continue  # `run:` step — a shell command, no Node runtime of its own
            resolve(str(nested).strip(), root, chain, depth + 1, found, seen)
        return

    found.append((chain, using))


def main(argv):
    root = Path(__file__).resolve().parent.parent
    targets = argv[1:]
    if targets:
        files = []
        for target in targets:
            path = Path(target)
            if path.is_dir():
                files.extend(sorted(p for p in path.rglob("*") if p.suffix in (".yml", ".yaml")))
            else:
                files.append(path)
    else:
        workflows = root / ".github" / "workflows"
        files = sorted(p for p in workflows.iterdir() if p.suffix in (".yml", ".yaml")) if workflows.is_dir() else []
    if not files:
        print("==> ACTION RUNTIME CHECK: FAILED - no workflow files found to check")
        return 1

    print(f"==> Action runtime check - Node target behind every `uses:` ({len(files)} workflow file(s))")
    failures: list[str] = []
    unresolved: list[str] = []
    references = 0
    seen_refs: dict[str, set[str]] = {}

    for path in files:
        try:
            text = path.read_text(encoding="utf-8")
        except OSError as exc:
            unresolved.append(f"{path}: cannot read ({exc})")
            continue
        seen: set[str] = set()
        for lineno, uses in iter_uses(text):
            references += 1
            found: list = []
            where = f"{path.as_posix()}:{lineno}"
            try:
                resolve(uses, root, (), 0, found, seen)
            except Unresolved as exc:
                unresolved.append(f"{where}  {exc}")
                continue
            if not found:
                # A pure composite of `run:` steps still has to say what it runs on; empty
                # here means the reference produced nothing judgeable — treat as unknown.
                unresolved.append(f"{where}  {uses}: resolved to no runtime")
                continue
            for chain, using in found:
                seen_refs.setdefault(" -> ".join(chain), set()).add(using)
                if using in DEPRECATED:
                    failures.append(f"{where}  {' -> '.join(chain)}  ->  {using}")

    for chain in sorted(seen_refs):
        targets = " | ".join(sorted(seen_refs[chain]))
        print(f"    {chain}  ->  {targets}")

    print(f"==> {references} reference(s), {len(_MANIFEST)} remote action manifest(s) inspected")

    if unresolved:
        print("")
        print(f"==> ACTION RUNTIME CHECK: FAILED - {len(unresolved)} reference(s) could not be resolved")
        for line in unresolved:
            print(f"    {line}")
        print("    Unresolvable is not clean: pin a ref whose action.yml can be read, or drop the action.")
        return 1

    if failures:
        print("")
        print(f"==> ACTION RUNTIME CHECK: FAILED - {len(failures)} reference(s) target a deprecated Node runtime")
        for line in failures:
            print(f"    {line}")
        print(
            "    Bump the action to the major that declares `using: node24` (follow composite"
            " actions: the pin is often INSIDE the parent action, not in the workflow)."
        )
        return 1

    print("==> ACTION RUNTIME CHECK: ALL PASSED - no action resolves to node12/node16/node20")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
