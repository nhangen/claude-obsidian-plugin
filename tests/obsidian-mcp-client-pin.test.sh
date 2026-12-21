#!/bin/bash
# TEST-TYPE: regression
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PYTHONDONTWRITEBYTECODE=1
# An inherited GIT_DIR would send the fixture's tags to the real repository.
unset $(git rev-parse --local-env-vars)

python3 "$ROOT/scripts/verify-mcp-client-pin.py"
python3 - "$ROOT" <<'PY'
import contextlib
import copy
import hashlib
import http.client
import io
import json
import os
import pathlib
import runpy
import subprocess
import sys
import tempfile
from unittest import mock

root = pathlib.Path(sys.argv[1])
pin = runpy.run_path(str(root / "scripts/verify-mcp-client-pin.py"))
catalog = json.loads((root / "packages/client/catalog.json").read_text())
commit = catalog["release"]["sourceCommit"]
contract = subprocess.check_output(["git", "-C", str(root), "show", f"{commit}:{catalog['contract']['path']}"])
version = catalog["release"]["tag"].removeprefix("mcp-v")
# Start from the released contract so these cases hold while a new one is unreleased.
catalog["contract"]["sha256"] = hashlib.sha256(contract).hexdigest()
catalog["contract"]["contractVersion"] = json.loads(contract)["contractVersion"]


def rejects(label, expected, call):
    try:
        call()
    except ValueError as error:
        assert expected in str(error), f"{label}: unexpected reason: {error}"
    else:
        raise SystemExit(f"FAIL: accepted {label}")


def changed(*path, value):
    result = copy.deepcopy(catalog)
    target = result
    for key in path[:-1]:
        target = target[key]
    target[path[-1]] = value
    return result


old = "b1bb8bc29593c7c37ccbead8bf1f3d778faf903a"
stale = changed("release", "sourceCommit", value=old)
stale["contract"]["commit"] = old
named = changed("release", "sourceCommit", value="HEAD")
named["contract"]["commit"] = "HEAD"
missing = changed("release", "sourceCommit", value="0" * 40)
missing["contract"]["commit"] = "0" * 40
for label, reason, value in (
    ("a release name on an older commit", "release.tag", stale),
    ("a commit given by name", "not a full commit hash", named),
    ("a commit that does not exist", "cannot read", missing),
    ("split commits", "contract.commit", changed("contract", "commit", value=old)),
    ("an unreleased tag", "release.tag", changed("release", "tag", value="mcp-v9.9.9")),
    ("another release URL", "release.url", changed("release", "url", value="https://example.com")),
    ("another asset name", "release.asset.name", changed("release", "asset", "name", value="x.tgz")),
    ("another metadata URL", "release.metadata.url", changed("release", "metadata", "url", value="https://example.com")),
    ("a malformed digest", "release.metadata.sha256", changed("release", "metadata", "sha256", value="nope")),
    ("another contract hash", "contract.sha256", changed("contract", "sha256", value="0" * 64)),
    ("another contract version", "contract.contractVersion", changed("contract", "contractVersion", value="9.9.9")),
):
    rejects(label, reason, lambda: pin["verify_source"](value, version))

pin["verify_source"](catalog, version)
unreleased = changed("contract", "sha256", value="0" * 64)
pin["verify_source"](unreleased, "9.9.9")
rejects("a false release during unreleased work", "release.tag", lambda: pin["verify_source"](stale, "9.9.9"))

metadata = {
    "source_commit": commit,
    "release_tag": catalog["release"]["tag"],
    "contract_sha256": hashlib.sha256(contract).hexdigest(),
}


def published(tamper=None, **overrides):
    value = copy.deepcopy(catalog)
    served = {"asset": b"asset", "metadata": json.dumps({**metadata, **overrides}).encode()}
    for kind, contents in served.items():
        value["release"][kind]["sha256"] = hashlib.sha256(contents).hexdigest()
    if tamper:
        served[tamper] += b" "
    by_url = {value["release"][kind]["url"]: contents for kind, contents in served.items()}
    pin["verify_published"](value, by_url.__getitem__)


published()
rejects("a different asset", "release.asset.sha256", lambda: published(tamper="asset"))
rejects("different metadata", "release.metadata.sha256", lambda: published(tamper="metadata"))
rejects("metadata from another commit", "release.sourceCommit", lambda: published(source_commit=old))
rejects("metadata for another tag", "release.tag", lambda: published(release_tag="mcp-v0.2.0"))
rejects("metadata with another contract", "published contract hash", lambda: published(contract_sha256="0" * 64))

attempts = []


class Truncated(io.BytesIO):
    def read(self, *args):
        attempts.append(1)
        raise http.client.IncompleteRead(b"abc", 97)


with mock.patch("urllib.request.urlopen", lambda *args, **kwargs: Truncated()), mock.patch("time.sleep"):
    rejects("a truncated download", "cannot download https://example.com", lambda: pin["download"]("https://example.com"))
assert len(attempts) == 3, attempts

script = str(root / "scripts/verify-mcp-client-pin.py")
scope = pin["main"].__globals__


identity = {f"GIT_{role}_{field}": value for role in ("AUTHOR", "COMMITTER")
            for field, value in (("NAME", "Fixture"), ("EMAIL", "fixture@example.com"))}
isolated = {**os.environ, **identity, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], text=True, env=isolated).strip()


def run_main(*args):
    out = io.StringIO()
    argv, sys.argv = sys.argv, [script, *args]
    try:
        with contextlib.redirect_stdout(out):
            assert pin["main"]() == 0
    finally:
        sys.argv = argv
    return out.getvalue()


with tempfile.TemporaryDirectory() as directory:
    fixture = pathlib.Path(directory)
    false_pin = fixture / "false.json"
    false_pin.write_text(json.dumps(changed("release", "tag", value="mcp-v9.9.9")))
    result = subprocess.run([sys.executable, script, "--catalog", str(false_pin)], capture_output=True, text=True)
    assert result.returncode == 1 and "release.tag" in result.stderr, f"FAIL: the command accepted a false pin: {result}"

    git(fixture, "init", "-q")
    tree = git(fixture, "write-tree")
    released = git(fixture, "commit-tree", tree, "-m", "release")
    current = changed("release", "tag", value="mcp-v1.0.0")
    current["release"]["sourceCommit"] = released
    originals = {name: scope[name] for name in ("ROOT", "verify_source", "verify_current", "verify_published")}
    try:
        scope["ROOT"] = fixture
        check = pin["verify_current"]
        rejects("a pin whose release tag is not here", "git fetch --tags", lambda: check(current, "1.0.0"))
        git(fixture, "tag", "-a", "-m", "release", "mcp-v1.0.0", released)
        check(current, "1.0.0")
        check(current, "1.1.0")
        moved = copy.deepcopy(current)
        moved["release"]["sourceCommit"] = "0" * 40
        rejects("a release tag on another commit", "commit tagged mcp-v1.0.0", lambda: check(moved, "1.0.0"))
        git(fixture, "tag", "mcp-vnext", released)
        git(fixture, "tag", "mcp-v1.9.0", released)
        git(fixture, "tag", "mcp-v1.10.0", released)
        git(fixture, "update-ref", "refs/heads/mcp-v1.10.0", released)
        check(current, "1.0.0")
        check(current, "1.8.0")
        for working in ("1.10.0", "1.11.0", "2.0.0"):
            rejects(f"a stale pin at {working}", "mcp-v1.10.0 is released but the catalog still pins mcp-v1.0.0",
                    lambda: check(current, working))

        package = fixture / scope["PACKAGE"]
        package.parent.mkdir(parents=True)
        package.write_text(json.dumps({"version": "9.9.9"}))
        path = fixture / "catalog.json"
        path.write_text(json.dumps(catalog))
        calls = []
        scope["verify_source"] = lambda value, working: calls.append(("source", value, working))
        scope["verify_current"] = lambda value, working: calls.append(("current", value, working))
        scope["verify_published"] = lambda value: calls.append(("published", value))
        offline = run_main("--catalog", str(path))
        assert calls == [("source", catalog, "9.9.9")], calls
        assert "published assets not checked" in offline, offline
        assert "contract not compared" in offline, offline
        calls.clear()
        package.write_text(json.dumps({"version": version}))
        online = run_main("--catalog", str(path), "--published")
        assert calls == [("source", catalog, version), ("current", catalog, version), ("published", catalog)], calls
        assert "not" not in online, online
    finally:
        scope.update(originals)
PY
echo "PASS obsidian MCP client pin"
