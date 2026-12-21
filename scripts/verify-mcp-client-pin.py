#!/usr/bin/env python3
"""Check that the client catalog pins a real MCP server release."""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = "packages/mcp-server/package.json"


def fail(message: str) -> None:
    raise ValueError(message)


def expect(label: str, actual: object, expected: object) -> None:
    if actual != expected:
        fail(f"{label} is {actual!r}, expected {expected!r}")


def at_commit(commit: str, path: str) -> bytes:
    result = subprocess.run(
        ["git", "-C", str(ROOT), "show", f"{commit}:{path}"], capture_output=True
    )
    if result.returncode:
        fail(f"cannot read {path} at {commit}: {result.stderr.decode().strip()}")
    return result.stdout


def verify_source(catalog: dict, working_version: str) -> None:
    contract, release = catalog["contract"], catalog["release"]
    commit = release["sourceCommit"]
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        fail(f"release.sourceCommit is not a full commit hash: {commit!r}")
    expect("contract.commit", contract["commit"], commit)
    version = json.loads(at_commit(commit, PACKAGE))["version"]
    tag = f"mcp-v{version}"
    base = f"https://github.com/{contract['repository']}/releases"
    expect("release.tag", release["tag"], tag)
    expect("release.url", release["url"], f"{base}/tag/{tag}")
    for kind, suffix in (("asset", "tgz"), ("metadata", "release.json")):
        name = f"claude-obsidian-mcp-server-{version}.{suffix}"
        expect(f"release.{kind}.name", release[kind]["name"], name)
        expect(f"release.{kind}.url", release[kind]["url"], f"{base}/download/{tag}/{name}")
        if not re.fullmatch(r"[0-9a-f]{64}", release[kind]["sha256"]):
            fail(f"release.{kind}.sha256 is not a SHA-256 digest")
    # The packer ties the pinned hash to the working contract, so a contract change
    # cannot match the last release until its own version is published.
    if working_version != version:
        return
    pinned = at_commit(commit, contract["path"])
    expect("contract.sha256", contract["sha256"], hashlib.sha256(pinned).hexdigest())
    expect("contract.contractVersion", contract["contractVersion"], json.loads(pinned)["contractVersion"])


def order(tag: str) -> tuple:
    return tuple(map(int, tag.removeprefix("mcp-v").split(".")))


def verify_current(catalog: dict, working_version: str) -> None:
    release = catalog["release"]
    tag = release["tag"]
    result = subprocess.run(
        ["git", "-C", str(ROOT), "for-each-ref", "--format=%(refname:strip=2) %(objectname) %(*objectname)", "refs/tags/mcp-v*"],
        capture_output=True, text=True,
    )
    if result.returncode:
        fail(f"cannot list release tags: {result.stderr.strip()}")
    # Annotated tags list their own object first and the commit last.
    tags = {name: commits[-1] for name, *commits in map(str.split, result.stdout.splitlines())}
    if tag not in tags:
        fail(f"release tag {tag} is not in this clone; run git fetch --tags")
    expect(f"commit tagged {tag}", tags[tag], release["sourceCommit"])
    released = [name for name in tags if re.fullmatch(r"mcp-v\d+\.\d+\.\d+", name)]
    # An older branch need not pin a release newer than its own version.
    latest = max((name for name in released if order(name) <= order(f"mcp-v{working_version}")), key=order, default=tag)
    if latest != tag:
        fail(f"{latest} is released but the catalog still pins {tag}")


def download(url: str) -> bytes:
    for attempt in range(3):
        try:
            with urllib.request.urlopen(url, timeout=30) as response:
                return response.read()
        except (OSError, http.client.HTTPException) as error:
            if attempt == 2:
                fail(f"cannot download {url}: {error}")
            time.sleep(2 * (attempt + 1))
    raise AssertionError("unreachable")


def verify_published(catalog: dict, fetch=download) -> None:
    contract, release = catalog["contract"], catalog["release"]
    files = {kind: fetch(release[kind]["url"]) for kind in ("asset", "metadata")}
    for kind, contents in files.items():
        expect(f"release.{kind}.sha256", release[kind]["sha256"], hashlib.sha256(contents).hexdigest())
    metadata = json.loads(files["metadata"])
    expect("release.sourceCommit", release["sourceCommit"], metadata["source_commit"])
    expect("release.tag", release["tag"], metadata["release_tag"])
    pinned = at_commit(release["sourceCommit"], contract["path"])
    expect("published contract hash", metadata["contract_sha256"], hashlib.sha256(pinned).hexdigest())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog", type=Path, default=ROOT / "packages/client/catalog.json")
    parser.add_argument("--published", action="store_true", help="also download and check the release assets")
    args = parser.parse_args()
    catalog = json.loads(args.catalog.read_text())
    working_version = json.loads((ROOT / PACKAGE).read_text())["version"]
    verify_source(catalog, working_version)
    if args.published:
        verify_current(catalog, working_version)
        verify_published(catalog)
    tag = catalog["release"]["tag"]
    message = f"mcp-client-pin: {tag} verified"
    if not args.published:
        message += "; published assets not checked"
    if tag != f"mcp-v{working_version}":
        message += f"; contract not compared because the working version is {working_version}"
    print(message)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyError, ValueError, OSError) as error:
        print(f"mcp-client-pin: {error}", file=sys.stderr)
        raise SystemExit(1)
