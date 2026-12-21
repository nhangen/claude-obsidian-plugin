#!/bin/bash
# TEST-TYPE: regression
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PYTHONDONTWRITEBYTECODE=1

python3 "$ROOT/scripts/verify-mcp-client-pin.py"
python3 - "$ROOT" <<'PY'
import copy
import hashlib
import json
import pathlib
import runpy
import subprocess
import sys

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
missing = changed("release", "sourceCommit", value="0" * 40)
missing["contract"]["commit"] = "0" * 40
for label, reason, value in (
    ("a release name on an older commit", "release.tag", stale),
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
PY
echo "PASS obsidian MCP client pin"
