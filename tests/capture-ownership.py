import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import runpy
import stat
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
OWNER = ROOT / "scripts/lib/capture-owner.py"
OWNERS = (
    OWNER,
    ROOT / "packages/codex/skills/commit-capture/scripts/lib/capture-owner.py",
)


class OwnershipTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="capture-ownership-")
        self.addCleanup(self.temporary.cleanup)
        self.case = Path(self.temporary.name).resolve()
        self.env = dict(
            os.environ,
            HOME=str(self.case / "home"),
            XDG_STATE_HOME=str(self.case / "state"),
            XDG_CONFIG_HOME=str(self.case / "config"),
            XDG_DATA_HOME=str(self.case / "data"),
            GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="Fixture",
            GIT_AUTHOR_EMAIL="fixture@example.invalid",
            GIT_COMMITTER_NAME="Fixture",
            GIT_COMMITTER_EMAIL="fixture@example.invalid",
        )
        self.base = self.case / "state/claude-obsidian"
        self.state = self.base / "capture-ownership"
        self.vault = self.case / "vault"
        self.vault.mkdir()

    def run_owner(self, *args, payload=None, owner=OWNER):
        return subprocess.run(
            [sys.executable, str(owner), *args],
            input=payload,
            text=True,
            env=self.env,
            capture_output=True,
            timeout=10,
        )

    def handoff(self, owner="disabled", *args):
        return self.run_owner(
            "handoff",
            "--owner",
            owner,
            "--verification",
            "legacy-writers-stopped-and-history-inspected",
            *args,
        )

    def evidence(self, relative, value):
        path = self.base / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value))
        path.chmod(0o600)
        return path

    def checkpoint_history(self):
        return dict(
            version=1, seen=["a" * 64], git="b" * 64, head="c" * 40, last_attempt=100.5
        )

    def terminal_receipt(self):
        return dict(
            schema_version=1,
            source_session_hash="d" * 64,
            boundary="e" * 64,
            time=100.0,
            finished_at=101.0,
            status="process_succeeded",
            exit_code=0,
            retry_required=False,
            ack="acknowledged",
            attempt=1,
            stage="summarizer_process",
        )

    def state_snapshot(self):
        return {
            str(path.relative_to(self.case)): (
                stat.S_IMODE(path.lstat().st_mode),
                path.read_bytes() if path.is_file() else None,
            )
            for path in self.case.rglob("*")
        }

    def test_inspection_of_missing_root_is_read_only_in_both_packages(self):
        before = self.state_snapshot()
        for owner in OWNERS:
            with self.subTest(owner=owner):
                result = self.run_owner("inspect-legacy", owner=owner)
                self.assertEqual(result.returncode, 0, result.stderr)
                value = json.loads(result.stdout)
                self.assertEqual(value["status"], "legacy_evidence_clear")
                self.assertEqual(value["scope"], "legacy_evidence_only")
                self.assertTrue(value["ready"])
                self.assertEqual(value["ownership"]["generation"], 0)
                self.assertEqual(self.state_snapshot(), before)

    def test_old_checkpoint_is_history_with_indeterminate_delivery_not_new_pending(
        self,
    ):
        self.evidence(
            "session-capture/" + "d" * 64 + "/activity.json", self.checkpoint_history()
        )
        self.evidence(
            "session-capture/" + "d" * 64 + "/boundaries/" + "e" * 64 + ".json",
            self.terminal_receipt(),
        )
        before = self.state_snapshot()
        for owner in OWNERS:
            with self.subTest(owner=owner):
                result = self.run_owner("inspect-legacy", owner=owner)
                self.assertEqual(result.returncode, 1, result.stderr)
                value = json.loads(result.stdout)
                self.assertFalse(value["ready"])
                self.assertEqual(value["counts"].get("pending_activity", 0), 0)
                self.assertEqual(value["counts"]["legacy_checkpoint_history"], 1)
                history = next(
                    row
                    for row in value["evidence"]
                    if row["status"] == "legacy_checkpoint_history"
                )
                self.assertEqual(history["delivery"], "indeterminate")
                path = self.base / history["path"]
                self.assertEqual(
                    history["sha256"], hashlib.sha256(path.read_bytes()).hexdigest()
                )
                self.assertTrue(history["terminal_boundary_observed"])
                self.assertTrue(history["blocking"])
                self.assertEqual(self.state_snapshot(), before)
        result = self.handoff()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("legacy activity", result.stderr)

    def test_old_checkpoint_schema_is_exact_and_hashes_and_time_are_validated(self):
        valid = self.checkpoint_history()
        invalid = [
            dict(valid, version=True),
            dict(valid, version=2),
            dict(valid, last_attempt=True),
            dict(valid, last_attempt=float("inf")),
            dict(valid, last_attempt=float("nan")),
            dict(valid, last_attempt=-1),
            dict(valid, last_attempt=10**1000),
            dict(valid, seen="a" * 64),
            dict(valid, seen=["not-a-fingerprint"]),
            dict(valid, git="bad"),
            dict(valid, head="c" * 41),
            dict(valid, current=["a" * 64]),
            dict(valid, unexpected=True),
            {key: value for key, value in valid.items() if key != "head"},
            [valid],
        ]
        for owner in OWNERS:
            for value in invalid:
                with self.subTest(owner=owner, value=value):
                    self.evidence("session-capture/session/activity.json", value)
                    result = self.run_owner("inspect-legacy", owner=owner)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertEqual(
                        json.loads(result.stdout)["counts"]["invalid_activity"], 1
                    )
            self.evidence(
                "session-capture/session/activity.json",
                dict(valid, git=None, head=None),
            )
            result = self.run_owner("inspect-legacy", owner=owner)
            value = json.loads(result.stdout)
            self.assertEqual(value["counts"]["legacy_checkpoint_history"], 1)
            self.assertFalse(value["evidence"][0]["terminal_boundary_observed"])

    def test_pending_precedes_history_and_empty_pending_does_not_bless_unknown_schema(
        self,
    ):
        for owner in OWNERS:
            for value, expected in (
                (
                    dict(self.checkpoint_history(), pending=["f" * 64]),
                    "pending_activity",
                ),
                (
                    dict(self.checkpoint_history(), version=2, pending=[]),
                    "invalid_activity",
                ),
                (dict(self.checkpoint_history(), pending=""), "invalid_activity"),
                (dict(pending=[], unexpected=True), "invalid_activity"),
                (dict(seen=[], pending=[]), "invalid_activity"),
                (dict(pending=[]), "activity_clear"),
                (dict(pending=[], last_attempt=100.5), "activity_clear"),
                (dict(self.checkpoint_history(), pending=[]), "activity_clear"),
            ):
                with self.subTest(owner=owner, value=value):
                    self.evidence("session-capture/session/activity.json", value)
                    result = self.run_owner("inspect-legacy", owner=owner)
                    self.assertEqual(
                        result.returncode,
                        int(expected != "activity_clear"),
                        result.stderr,
                    )
                    self.assertEqual(json.loads(result.stdout)["counts"][expected], 1)
                    handoff = self.run_owner(
                        "handoff",
                        "--owner",
                        "disabled",
                        "--verification",
                        "legacy-writers-stopped-and-history-inspected",
                        owner=owner,
                    )
                    self.assertEqual(
                        handoff.returncode == 0,
                        expected == "activity_clear",
                        handoff.stderr,
                    )

    def test_malformed_evidence_is_reported_and_cannot_disappear_as_null(self):
        for relative in (
            "session-capture/session/activity.json",
            "session-capture/session/boundaries/event.json",
            "session-capture/session/launches/launch.json",
        ):
            self.evidence(relative, None)
        result = self.run_owner("inspect-legacy")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(json.loads(result.stdout)["counts"], dict(invalid_evidence=3))
        self.assertNotEqual(self.handoff().returncode, 0)

    def test_inspection_refuses_directory_symlinks_without_following_or_chmod(self):
        outside = self.case / "outside"
        outside.mkdir(mode=0o755)
        for relative in (
            "",
            "session-capture",
            "session-capture/session",
            "session-capture/session/boundaries",
            "capture-ownership/resolutions",
        ):
            with self.subTest(relative=relative):
                path = self.base / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.symlink_to(outside, target_is_directory=True)
                before = self.state_snapshot()
                for owner in OWNERS:
                    result = self.run_owner("inspect-legacy", owner=owner)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertEqual(self.state_snapshot(), before)
                path.unlink()

    def test_inspection_limits_sessions_and_total_bytes_before_reporting_clear(self):
        sessions = self.base / "session-capture"
        sessions.mkdir(parents=True)
        for index in range(257):
            (sessions / str(index)).mkdir()
        result = self.run_owner("inspect-legacy")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("256 sessions", result.stderr)
        for session in sessions.iterdir():
            session.rmdir()
        boundaries = sessions / "one/boundaries"
        boundaries.mkdir(parents=True)
        for index in range(17):
            path = boundaries / (str(index) + ".json")
            path.write_text("{}" + " " * (1048576 - 2))
            path.chmod(0o600)
        result = self.run_owner("inspect-legacy")
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("16 MiB", result.stderr)

    def test_resolution_can_bind_the_digest_inspected_before_acquiring_admission(self):
        path = self.evidence(
            "session-capture/session/activity.json", self.checkpoint_history()
        )
        report = self.run_owner("inspect-legacy")
        digest = json.loads(report.stdout)["evidence"][0]["sha256"]
        self.evidence(
            str(path.relative_to(self.base)),
            dict(self.checkpoint_history(), last_attempt=200.0),
        )
        changed = path.read_bytes()
        for owner in OWNERS:
            result = self.run_owner(
                "resolve-legacy",
                "--evidence",
                str(path.relative_to(self.base)),
                "--evidence-sha256",
                digest,
                "--verification",
                "authoritative-vault-and-history-inspected",
                "--reason",
                "Retain indeterminate history after inspection",
                owner=owner,
            )
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("changed since inspection", result.stderr)
            self.assertFalse((self.state / "resolutions").exists())
            self.assertEqual(path.read_bytes(), changed)
        current = self.run_owner("inspect-legacy")
        digest = json.loads(current.stdout)["evidence"][0]["sha256"]
        result = self.run_owner(
            "resolve-legacy",
            "--evidence",
            str(path.relative_to(self.base)),
            "--evidence-sha256",
            digest,
            "--verification",
            "authoritative-vault-and-history-inspected",
            "--reason",
            "Retain indeterminate history after renewed inspection",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads(result.stdout)["status"], "operator_resolved_not_mcp_receipt"
        )

    def test_terminal_receipt_corroboration_requires_same_session_boundary_and_time(
        self,
    ):
        self.evidence(
            "session-capture/" + "d" * 64 + "/activity.json", self.checkpoint_history()
        )
        for changes in (
            dict(source_session_hash="f" * 64),
            dict(boundary="f" * 64),
            dict(time=101.0),
            dict(finished_at=100.0),
            dict(ack="receipt_missing"),
        ):
            with self.subTest(changes=changes):
                self.evidence(
                    "session-capture/" + "d" * 64 + "/boundaries/" + "e" * 64 + ".json",
                    dict(self.terminal_receipt(), **changes),
                )
                result = self.run_owner("inspect-legacy")
                self.assertEqual(result.returncode, 1, result.stderr)
                history = next(
                    row
                    for row in json.loads(result.stdout)["evidence"]
                    if row["status"] == "legacy_checkpoint_history"
                )
                self.assertFalse(history["terminal_boundary_observed"])

    def test_ack_anomalies_and_unobserved_launches_remain_handoff_blockers(self):
        for ack in (None, "receipt_missing", "receipt_invalid", "ack_write_failed"):
            with self.subTest(ack=ack):
                receipt = self.terminal_receipt()
                if ack is None:
                    del receipt["ack"]
                else:
                    receipt["ack"] = ack
                self.evidence("session-capture/session/boundaries/event.json", receipt)
                result = self.handoff()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("unresolved legacy session", result.stderr)
        self.evidence(
            "session-capture/session/boundaries/event.json", self.terminal_receipt()
        )
        path = self.evidence(
            "session-capture/session/launches/launch.json", dict(status="prepared")
        )
        before = self.state_snapshot()
        inspected = self.run_owner("inspect-legacy")
        self.assertEqual(json.loads(inspected.stdout)["counts"]["unobserved_launch"], 1)
        self.assertEqual(self.state_snapshot(), before)
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(json.loads(path.read_text())["status"], "prepared")

    def test_inspection_reports_all_blockers_without_closing_admission(self):
        for name in (
            "pre-commit-head/one",
            "pre-commit-head/two",
            "pre-commit-processing/three",
        ):
            self.evidence(name, dict(head_before="c" * 40))
        self.evidence(
            "session-capture/session/boundaries/failed.json",
            dict(status="process_failed", retry_required=True),
        )
        self.evidence(
            "session-capture/session/launches/unobserved.json", dict(status="started")
        )
        self.evidence(
            "session-capture/session/activity.json", self.checkpoint_history()
        )
        self.run_owner("status")
        lock = self.state / "admission.lock"
        lock.chmod(0o600)
        before = self.state_snapshot()
        result = self.run_owner("inspect-legacy")
        self.assertEqual(result.returncode, 1, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["blocking_count"], 6)
        self.assertEqual(
            report["counts"],
            dict(
                unresolved_commit=3,
                unresolved_receipt=1,
                unobserved_launch=1,
                legacy_checkpoint_history=1,
            ),
        )
        self.assertEqual(report["ownership"]["phase"], "stable")
        self.assertEqual(self.state_snapshot(), before)
        with lock.open() as stream:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.run_owner("inspect-legacy")
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(json.loads(result.stdout)["counts"]["active_writer"], 1)
        self.assertEqual(self.state_snapshot(), before)

    def test_capture_can_enter_while_inspection_is_scanning(self):
        self.run_owner("status")
        for owner in OWNERS:
            with self.subTest(owner=owner), mock.patch.dict(os.environ, self.env):
                module = runpy.run_path(str(owner))
                inspect = module["inspect_legacy"]
                scan = module["legacy_inspection"]

                def scan_with_capture():
                    capture = self.run_owner(
                        "legacy", "--", sys.executable, "-c", "pass", owner=owner
                    )
                    self.assertEqual(capture.returncode, 0, capture.stderr)
                    return scan()

                with mock.patch.dict(
                    inspect.__globals__, legacy_inspection=scan_with_capture
                ):
                    self.assertTrue(inspect()["ready"])

    def check_resolution_byte_budget(self, relative):
        for index in range(17):
            path = self.evidence(relative.format(index=index), {})
            key = hashlib.sha256(str(path.relative_to(self.base)).encode()).hexdigest()
            resolution = self.evidence(
                "capture-ownership/resolutions/" + key + ".json",
                dict(sha256=hashlib.sha256(path.read_bytes()).hexdigest()),
            )
            data = resolution.read_bytes()
            resolution.write_bytes(data + b" " * (1048576 - len(data)))
        for owner in OWNERS:
            result = self.run_owner("inspect-legacy", owner=owner)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("16 MiB", result.stderr)

    def test_commit_dispositions_count_toward_inspection_budget(self):
        self.check_resolution_byte_budget("pre-commit-head/{index}")

    def test_session_dispositions_count_toward_inspection_budget(self):
        self.check_resolution_byte_budget(
            "session-capture/session/boundaries/{index}.json"
        )

    def test_duplicate_json_fields_cannot_hide_pending_or_failed_evidence(self):
        cases = (
            ("activity.json", '{"pending":["' + "f" * 64 + '"],"pending":[]}'),
            (
                "boundaries/event.json",
                '{"status":"process_failed","status":"process_succeeded",'
                '"retry_required":false,"exit_code":0,"ack":"acknowledged"}',
            ),
            (
                "boundaries/event.json",
                '{"status":"process_succeeded","retry_required":true,'
                '"retry_required":false,"exit_code":0,"ack":"acknowledged"}',
            ),
        )
        for relative, payload in cases:
            path = self.evidence("session-capture/session/" + relative, {})
            path.write_text(payload)
            original = path.read_bytes()
            for owner in OWNERS:
                with self.subTest(relative=relative, owner=owner, payload=payload):
                    result = self.run_owner("inspect-legacy", owner=owner)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertEqual(
                        json.loads(result.stdout)["counts"]["invalid_evidence"], 1
                    )
                    denied = self.run_owner(
                        "handoff",
                        "--owner",
                        "disabled",
                        "--verification",
                        "legacy-writers-stopped-and-history-inspected",
                        owner=owner,
                    )
                    self.assertNotEqual(denied.returncode, 0)
                    self.assertEqual(path.read_bytes(), original)
            path.unlink()

    def test_invalid_hook_json_produces_explicit_refusal_instead_of_empty_input(self):
        for owner_state in ("legacy", "disabled"):
            self.assertEqual(self.handoff(owner_state).returncode, 0)
            for owner in OWNERS:
                for event in ("PreToolUse", "Stop", "UserPromptSubmit"):
                    for payload in (
                        '{"tool_name":"mcp__obsidian-write__obsidian_keeper_save",'
                        '"tool_name":"mcp__obsidian-write__obsidian_daily_append"}',
                        '{"tool_name":',
                    ):
                        with self.subTest(owner=owner, state=owner_state, event=event):
                            result = self.run_owner(
                                "route", "--event", event, payload=payload, owner=owner
                            )
                            self.assertEqual(result.returncode, 0, result.stderr)
                            value = json.loads(result.stdout)
                            if event == "PreToolUse":
                                self.assertEqual(
                                    value.get("hookSpecificOutput", {}).get(
                                        "permissionDecision"
                                    ),
                                    "deny",
                                )
                            elif event == "Stop":
                                self.assertNotIn("decision", value)
                                self.assertIn("systemMessage", value)
                            else:
                                self.assertNotIn("decision", value)
                                self.assertIn(
                                    "unavailable",
                                    value["hookSpecificOutput"]["additionalContext"],
                                )

    def test_history_requires_explicit_content_bound_resolution_in_both_packages(self):
        path = self.evidence(
            "session-capture/session/activity.json", self.checkpoint_history()
        )
        original = path.read_bytes()
        for owner in OWNERS:
            unresolved = self.run_owner("inspect-legacy", owner=owner)
            self.assertEqual(unresolved.returncode, 1, unresolved.stderr)
        resolved = self.run_owner(
            "resolve-legacy",
            "--evidence",
            str(path.relative_to(self.base)),
            "--verification",
            "authoritative-vault-and-history-inspected",
            "--reason",
            "Delivery remains indeterminate after authoritative inspection; retain history",
        )
        self.assertEqual(resolved.returncode, 0, resolved.stderr)
        self.assertEqual(
            json.loads(resolved.stdout)["status"], "operator_resolved_not_mcp_receipt"
        )
        for owner in OWNERS:
            report = self.run_owner("inspect-legacy", owner=owner)
            self.assertEqual(report.returncode, 0, report.stderr)
            self.assertEqual(
                json.loads(report.stdout)["counts"]["operator_resolved"], 1
            )
        self.assertEqual(path.read_bytes(), original)
        self.assertEqual(self.handoff().returncode, 0)
        self.evidence(
            str(path.relative_to(self.base)),
            dict(self.checkpoint_history(), last_attempt=200.0),
        )
        self.assertEqual(self.run_owner("inspect-legacy").returncode, 1)
        self.assertNotEqual(self.handoff("legacy").returncode, 0)

    def test_default_is_legacy_and_disabled_gates_real_keeper(self):
        result = self.run_owner("status")
        self.assertEqual(json.loads(result.stdout)["owner"], "legacy")
        self.assertEqual(self.handoff().returncode, 0)
        body = self.case / "body"
        body.write_text("must not be written")
        result = subprocess.run(
            [
                "bash",
                str(ROOT / "scripts/keeper"),
                "insert",
                "--vault",
                str(self.vault),
                "--target",
                "Inbox/refused.md",
                "--body-file",
                str(body),
            ],
            capture_output=True,
            text=True,
            env=self.env,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no local fallback", result.stderr)
        self.assertFalse((self.vault / "Inbox/refused.md").exists())

    def test_handoff_requires_old_client_attestation(self):
        result = self.run_owner("handoff", "--owner", "disabled")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.state / "owner.json").exists())

    def test_disabled_owner_denies_mcp_writes_without_blocking_ordinary_shell(self):
        self.assertEqual(self.handoff().returncode, 0)
        for tool in (
            "mcp__obsidian-write__obsidian_keeper_save",
            "mcp__obsidian-write__obsidian_daily_append",
        ):
            denied = self.run_owner(
                "route",
                "--event",
                "PreToolUse",
                payload=json.dumps(dict(tool_name=tool, tool_input={})),
            )
            self.assertEqual(
                json.loads(denied.stdout)["hookSpecificOutput"]["permissionDecision"],
                "deny",
            )
        shell = self.run_owner(
            "route",
            "--event",
            "PreToolUse",
            payload='{"tool_name":"Bash","tool_input":{"command":"git status"}}',
        )
        self.assertNotIn("hookSpecificOutput", json.loads(shell.stdout))

    def test_client_ownership_does_not_disable_authoritative_server_primitive(self):
        self.assertEqual(self.handoff().returncode, 0)
        body = self.case / "body"
        body.write_text("Authoritative server write")
        result = subprocess.run(
            [
                "bash",
                str(ROOT / "packages/mcp-server/helpers/keeper"),
                "insert",
                "--vault",
                str(self.vault),
                "--target",
                "Inbox/server.md",
                "--body-file",
                str(body),
            ],
            env=self.env,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "Authoritative server write", (self.vault / "Inbox/server.md").read_text()
        )

    def test_packaged_legacy_codex_writer_honors_same_owner(self):
        self.assertEqual(self.handoff().returncode, 0)
        result = subprocess.run(
            [
                "bash",
                str(ROOT / "packages/codex/skills/commit-capture/scripts/keeper"),
                "append",
                "--vault",
                str(self.vault),
                "--target",
                "Notes/refused.md",
            ],
            input=b"Never written",
            env=self.env,
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.vault / "Notes/refused.md").exists())

    def test_pending_evidence_closes_admission_without_erasing_evidence(self):
        path = self.evidence("pre-commit-head/interrupted", {"sha": "unresolved"})
        original = path.read_bytes()
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(path.read_bytes(), original)
        status = json.loads(self.run_owner("status").stdout)
        self.assertEqual(status["phase"], "draining")
        refused = self.run_owner(
            "legacy", "--", sys.executable, "-c", "raise SystemExit(0)"
        )
        self.assertNotEqual(refused.returncode, 0)

    def test_operator_resolution_preserves_evidence_and_is_content_bound(self):
        path = self.evidence("pre-commit-head/interrupted", {"sha": "unresolved"})
        self.assertNotEqual(self.handoff().returncode, 0)
        result = self.run_owner(
            "resolve-legacy",
            "--evidence",
            "pre-commit-head/interrupted",
            "--verification",
            "authoritative-vault-and-history-inspected",
            "--reason",
            "Command was denied; history unchanged",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads(result.stdout)["status"], "operator_resolved_not_mcp_receipt"
        )
        self.assertTrue(path.exists())
        self.assertEqual(self.handoff().returncode, 0)
        path.write_text('{"sha":"changed"}')
        self.assertNotEqual(self.handoff("legacy").returncode, 0)

    def test_failed_session_receipt_blocks_even_without_running_process(self):
        self.evidence(
            "session-capture/session/boundaries/event.json",
            dict(status="process_failed", retry_required=True),
        )
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertIn("unresolved legacy session", self.handoff().stderr)

    def test_successful_process_does_not_hide_retained_or_unknown_activity(self):
        self.evidence(
            "session-capture/session/boundaries/event.json",
            self.terminal_receipt(),
        )
        for value in (dict(seen=["old"]), dict(seen=["old"], pending=["unsent"])):
            with self.subTest(value=value):
                self.evidence("session-capture/session/activity.json", value)
                result = self.handoff()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("legacy activity", result.stderr)
        self.evidence(
            "session-capture/session/activity.json",
            dict(self.checkpoint_history(), pending=[]),
        )
        self.assertEqual(self.handoff().returncode, 0)

    def test_cancelled_handoff_reopens_same_owner_for_deliberate_recovery(self):
        path = self.evidence(
            "session-capture/session/boundaries/event.json",
            dict(status="process_failed", retry_required=True),
        )
        self.assertNotEqual(self.handoff().returncode, 0)
        result = self.run_owner("resume")
        self.assertEqual(result.returncode, 0, result.stderr)
        value = json.loads(result.stdout)
        self.assertEqual((value["owner"], value["phase"]), ("legacy", "stable"))
        self.assertTrue(path.exists())
        retried = self.run_owner(
            "legacy", "--", sys.executable, "-c", "print('recovery command admitted')"
        )
        self.assertEqual(retried.returncode, 0)
        self.assertNotEqual(self.handoff().returncode, 0)

    def test_active_old_worker_lock_blocks_transition(self):
        path = self.evidence("session-capture/session/activity.lock", {})
        with path.open("r+") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(self.handoff().returncode, 0)

    def test_admission_precedes_spawn_and_survives_supervisor_death(self):
        ready, release = self.case / "ready", self.case / "release"
        worker = self.case / "worker.py"
        worker.write_text(
            "import os,pathlib,time\n"
            "pathlib.Path(os.environ['READY']).touch()\n"
            "while not pathlib.Path(os.environ['RELEASE']).exists(): time.sleep(.01)\n"
        )
        env = dict(self.env, READY=str(ready), RELEASE=str(release))
        process = subprocess.Popen(
            [sys.executable, str(OWNER), "legacy", "--", sys.executable, str(worker)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            deadline = time.monotonic() + 5
            while not ready.exists():
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.01)
            self.assertNotEqual(self.handoff().returncode, 0)
            self.assertFalse((self.state / "owner.json").exists())
            process.kill()
            self.assertNotEqual(self.handoff().returncode, 0)
            release.touch()
            process.communicate(timeout=5)
            deadline = time.monotonic() + 5
            while self.handoff().returncode:
                self.assertLess(time.monotonic(), deadline)
                time.sleep(0.01)
        finally:
            release.touch()
            if process.poll() is None:
                process.kill()
            process.communicate(timeout=5)

    def test_disabled_stops_all_hook_entrypoints_without_snapshots(self):
        self.assertEqual(self.handoff().returncode, 0)
        for script in ("session-save.sh", "commit-capture-pre.sh", "commit-capture.sh"):
            result = subprocess.run(
                ["bash", str(ROOT / "scripts" / script)],
                input='{"tool_input":{"command":"git commit -m test"}}',
                capture_output=True,
                text=True,
                env=self.env,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("disabled", result.stdout)
        self.assertFalse((self.base / "pre-commit-head").exists())

    def test_incomplete_public_profile_is_not_accepted(self):
        profile = self.case / "profile"
        profile.mkdir(mode=0o700)
        config = profile / "capture-profile.json"
        config.write_text(
            json.dumps(
                dict(
                    host="codex",
                    project=str(self.case),
                    active=True,
                    bundle=str(self.case),
                )
            )
        )
        config.chmod(0o600)
        result = self.handoff(
            "mcp", "--profile", str(profile), "--project", str(self.case)
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("claude-plugin profile", result.stderr)
        self.assertEqual(
            json.loads(self.run_owner("status").stdout)["phase"], "draining"
        )

    def test_pending_commit_settles_only_after_real_keeper_and_heading_readback(self):
        commit = "a" * 40
        target = "Projects/Development/example/repo/2026-10-27.md"
        recorded = self.run_owner(
            "record-commit",
            "--commit",
            commit,
            "--vault",
            str(self.vault),
            "--target",
            target,
        )
        self.assertEqual(recorded.returncode, 0, recorded.stderr)
        (pending,) = (self.state / "pending-commits").glob("*.json")
        body = self.case / "body"
        body.write_text("Context for the observed commit")
        command = [
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--vault",
            str(self.vault),
            "--target",
            target,
            "--body-file",
            str(body),
            "--section",
            "## 12:00 " + commit,
            "--skip-if-hash",
            commit,
        ]
        failed = subprocess.run(
            command,
            env=dict(self.env, KEEPER_FAULT_INJECT="before_append"),
            capture_output=True,
        )
        self.assertNotEqual(failed.returncode, 0)
        self.assertTrue(pending.exists())
        succeeded = subprocess.run(command, env=self.env, capture_output=True)
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertFalse(pending.exists())
        self.assertEqual(
            len(list((self.state / "acknowledged-commits").glob("*.json"))), 1
        )
        self.assertIn(commit, (self.vault / target).read_text())

    def test_nested_keeper_with_inherited_lease_keeps_pending_evidence(self):
        commit = "b" * 40
        command = (
            "legacy",
            "--",
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--vault",
            str(self.vault),
            "--target",
            "Notes/commit.md",
            "--section",
            "## 12:00 " + commit,
            "--skip-if-hash",
            commit,
        )
        self.env["KEEPER_FAULT_INJECT"] = "before_append"
        failed = self.run_owner(*command, payload="Private inherited-lease context")
        self.assertNotEqual(failed.returncode, 0)
        (pending,) = (self.state / "pending-commits").glob("*.json")
        original = pending.read_bytes()
        self.assertNotIn(b"Private inherited-lease context", original)
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(pending.read_bytes(), original)
        self.assertEqual(self.run_owner("resume").returncode, 0)
        del self.env["KEEPER_FAULT_INJECT"]
        succeeded = self.run_owner(*command, payload="Private inherited-lease context")
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertFalse(pending.exists())
        (archived,) = (self.state / "acknowledged-commits").glob("*.json")
        self.assertEqual(archived.read_bytes(), original)
        self.assertIn(commit, (self.vault / "Notes/commit.md").read_text())
        self.assertEqual(self.handoff().returncode, 0)

    def test_installed_git_hook_failure_and_readmission_remain_pending_until_retry(
        self,
    ):
        repo = self.case / "git-hook-repo"
        config = self.case / "config.md"
        config.write_text(f"---\nvault_path: {self.vault}\n---\n")
        self.env.update(
            OBSIDIAN_LOCAL_MD=str(config), KEEPER_FAULT_INJECT="before_append"
        )

        def run(*command):
            return subprocess.run(
                command,
                env=self.env,
                capture_output=True,
                text=True,
                timeout=15,
                cwd=self.case,
            )

        self.assertEqual(run("git", "init", "-q", str(repo)).returncode, 0)
        installed = run(
            "bash", str(ROOT / "scripts/install-git-hook.sh"), "install", str(repo)
        )
        self.assertEqual(installed.returncode, 0, installed.stderr)
        committed = run(
            "git",
            "-C",
            str(repo),
            "-c",
            "commit.gpgsign=false",
            "commit",
            "--allow-empty",
            "-qm",
            "Fixture capture failure",
        )
        self.assertEqual(committed.returncode, 0, committed.stderr)
        self.assertIn("keeper append failed", committed.stderr)
        commit = run("git", "-C", str(repo), "rev-parse", "HEAD").stdout.strip()
        (pending,) = (self.state / "pending-commits").glob("*.json")
        original = pending.read_bytes()
        record = json.loads(original)
        self.assertEqual(record["hash"], commit)
        self.assertEqual(record["vault"], str(self.vault))
        self.assertEqual(set(record), {"hash", "vault", "target"})
        hook = repo / ".git/hooks/post-commit"

        def replay():
            return run(
                "git",
                "-C",
                str(repo),
                "-c",
                "alias.capture=!bash " + str(hook),
                "capture",
            )

        self.assertIn("keeper append failed", replay().stderr)
        self.assertEqual(pending.read_bytes(), original)
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(self.run_owner("resume").returncode, 0)
        resolved = self.run_owner(
            "resolve-legacy",
            "--evidence",
            str(pending.relative_to(self.base)),
            "--verification",
            "authoritative-vault-and-history-inspected",
            "--reason",
            "Fixture operator inspected the failed capture",
        )
        self.assertEqual(resolved.returncode, 0, resolved.stderr)
        (resolution,) = (self.state / "resolutions").glob("*.json")
        history = resolution.read_bytes()
        self.assertIn("keeper append failed", replay().stderr)
        readmitted = pending.read_bytes()
        self.assertNotEqual(readmitted, original)
        self.assertEqual(resolution.read_bytes(), history)
        self.assertIn("keeper append failed", replay().stderr)
        self.assertEqual(pending.read_bytes(), readmitted)
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(self.run_owner("resume").returncode, 0)
        del self.env["KEEPER_FAULT_INJECT"]
        succeeded = replay()
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertNotIn("keeper append failed", succeeded.stderr)
        self.assertFalse(pending.exists())
        self.assertIn(commit, (self.vault / record["target"]).read_text())
        self.assertEqual(resolution.read_bytes(), history)
        self.assertEqual(self.handoff().returncode, 0)

    def test_full_hash_append_rejects_duplicate_identity_options_before_write(self):
        for option, value in (
            ("--vault", str(self.case / "other")),
            ("--target", "Notes/other.md"),
            ("--skip-if-hash", "c" * 40),
        ):
            with self.subTest(option=option):
                result = self.run_owner(
                    "legacy",
                    "--",
                    "bash",
                    str(ROOT / "scripts/keeper"),
                    "append",
                    "--vault",
                    str(self.vault),
                    "--target",
                    "Notes/commit.md",
                    "--section",
                    "## 12:00 " + "b" * 40,
                    "--skip-if-hash",
                    "b" * 40,
                    option,
                    value,
                    payload="Private context",
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("duplicate", result.stderr)
                self.assertFalse((self.vault / "Notes/commit.md").exists())
                self.assertFalse((self.vault / "Notes/other.md").exists())

    def test_full_hash_append_registration_failure_prevents_keeper_write(self):
        self.run_owner("status")
        self.evidence("capture-ownership/pending-commits", {})
        result = self.run_owner(
            "legacy",
            "--",
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--vault",
            str(self.vault),
            "--target",
            "Notes/commit.md",
            "--section",
            "## 12:00 " + "a" * 40,
            "--skip-if-hash",
            "a" * 40,
            payload="Must not be written",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.vault / "Notes/commit.md").exists())

    def test_full_hash_append_without_verified_heading_stays_pending(self):
        result = self.run_owner(
            "legacy",
            "--",
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--vault",
            str(self.vault),
            "--target",
            "Notes/commit.md",
            "--section",
            "## Heading without the commit",
            "--skip-if-hash",
            "a" * 40,
            payload="Written but not acknowledged",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("heading readback failed", result.stderr)
        self.assertIn(
            "Written but not acknowledged", (self.vault / "Notes/commit.md").read_text()
        )
        self.assertEqual(len(list((self.state / "pending-commits").glob("*.json"))), 1)
        self.assertNotEqual(self.handoff().returncode, 0)

    def test_uppercase_full_hash_registers_and_acknowledges_but_short_hash_stays_manual(
        self,
    ):
        command = (
            "legacy",
            "--",
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--vault",
            str(self.vault),
            "--target",
            "Notes/commit.md",
            "--section",
            "## 12:00 " + "AB" * 20,
            "--skip-if-hash",
            "AB" * 20,
        )
        self.env["KEEPER_FAULT_INJECT"] = "before_append"
        self.assertNotEqual(
            self.run_owner(*command, payload="Private context").returncode, 0
        )
        (pending,) = (self.state / "pending-commits").glob("*.json")
        self.assertEqual(json.loads(pending.read_text())["hash"], "ab" * 20)
        del self.env["KEEPER_FAULT_INJECT"]
        succeeded = self.run_owner(*command, payload="Private context")
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertFalse(pending.exists())
        short_command = list(command)
        short_command[short_command.index("--target") + 1] = "Notes/short.md"
        short_command[short_command.index("--section") + 1] = "## 12:00 deadbee"
        short_command[-1] = "deadbee"
        short = self.run_owner(*short_command, payload="Manual context")
        self.assertEqual(short.returncode, 0, short.stderr)
        self.assertFalse(list((self.state / "pending-commits").glob("*.json")))

    def test_full_hash_date_append_retains_and_acknowledges_daily_target(self):
        commit = "c" * 40
        body = self.case / "date-body.md"
        body.write_text("Date-shaped capture\n")
        command = [
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--vault",
            str(self.vault),
            "--date",
            "2026-10-27",
            "--section",
            "## 12:00 " + commit,
            "--body-file",
            str(body),
            "--skip-if-hash",
            commit,
        ]
        failed = subprocess.run(
            command,
            env=dict(self.env, KEEPER_FAULT_INJECT="before_append"),
            capture_output=True,
            timeout=10,
        )
        self.assertNotEqual(failed.returncode, 0)
        pending = list((self.state / "pending-commits").glob("*.json"))
        self.assertEqual(len(pending), 1)
        self.assertEqual(
            json.loads(pending[0].read_text())["target"], "Daily/2026-10-27.md"
        )
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(self.run_owner("resume").returncode, 0)
        success = subprocess.run(command, env=self.env, capture_output=True, timeout=10)
        self.assertEqual(success.returncode, 0, success.stderr)
        self.assertFalse(pending[0].exists())
        self.assertIn(commit, (self.vault / "Daily/2026-10-27.md").read_text())

    def test_configured_vault_full_hash_append_retains_resolved_identity(self):
        commit = "d" * 40
        config = self.case / "obsidian.local.md"
        config.write_text("---\nvault_path: " + str(self.vault) + "\n---\n")
        self.env["OBSIDIAN_LOCAL_MD"] = str(config)
        body = self.case / "configured-body.md"
        body.write_text("Configured capture\n")
        command = [
            "bash",
            str(ROOT / "scripts/keeper"),
            "append",
            "--target",
            "Notes/configured.md",
            "--section",
            "## 12:00 " + commit,
            "--body-file",
            str(body),
            "--skip-if-hash",
            commit,
        ]
        failed = subprocess.run(
            command,
            env=dict(self.env, KEEPER_FAULT_INJECT="before_append"),
            capture_output=True,
            timeout=10,
        )
        self.assertNotEqual(failed.returncode, 0)
        pending = list((self.state / "pending-commits").glob("*.json"))
        self.assertEqual(len(pending), 1)
        self.assertEqual(json.loads(pending[0].read_text())["vault"], str(self.vault))
        self.assertNotEqual(self.handoff().returncode, 0)
        self.assertEqual(self.run_owner("resume").returncode, 0)
        succeeded = subprocess.run(
            command, env=self.env, capture_output=True, timeout=10
        )
        self.assertEqual(succeeded.returncode, 0, succeeded.stderr)
        self.assertFalse(pending[0].exists())

    def test_fenced_examples_and_unclosed_fences_do_not_acknowledge_capture(self):
        for existing in (False, True):
            with self.subTest(existing=existing):
                commit = ("e" if existing else "f") * 40
                target = "Notes/fenced-" + str(existing) + ".md"
                note = self.vault / target
                note.parent.mkdir(exist_ok=True)
                body = self.case / ("fenced-body-" + str(existing))
                if existing:
                    note.write_text("```markdown\nAn unclosed prior fence\n")
                    body.write_text("Real context\n")
                    section = "## 12:00 " + commit
                else:
                    body.write_text("```markdown\n## 12:00 " + commit + "\n```\n")
                    section = "## Examples only"
                result = subprocess.run(
                    [
                        "bash",
                        str(ROOT / "scripts/keeper"),
                        "append",
                        "--vault",
                        str(self.vault),
                        "--target",
                        target,
                        "--section",
                        section,
                        "--body-file",
                        str(body),
                        "--skip-if-hash",
                        commit,
                    ],
                    env=self.env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("heading readback failed", result.stderr)
                pending = [
                    p
                    for p in (self.state / "pending-commits").glob("*.json")
                    if json.loads(p.read_text())["hash"] == commit
                ]
                self.assertEqual(len(pending), 1)
                self.assertNotEqual(self.handoff().returncode, 0)
                self.assertEqual(self.run_owner("resume").returncode, 0)

    def test_heading_verifier_reuses_production_parser_without_writes(self):
        commit = "a" * 40
        note = self.vault / "verified.md"
        note.write_text("## 12:00 " + commit + "\nBody\n")
        before = note.read_bytes()
        result = subprocess.run(
            [
                "bash",
                str(ROOT / "scripts/keeper-core"),
                "has-commit-heading",
                str(note),
                commit,
            ],
            env=self.env,
            capture_output=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(note.read_bytes(), before)
        missing = self.vault / "absent.md"
        absent = subprocess.run(
            [
                "bash",
                str(ROOT / "scripts/keeper-core"),
                "has-commit-heading",
                str(missing),
                commit,
            ],
            env=self.env,
            capture_output=True,
            timeout=10,
        )
        self.assertNotEqual(absent.returncode, 0)
        self.assertFalse(missing.exists())

    def test_stop_admission_errors_never_force_continuation(self):
        self.run_owner("status")
        self.evidence(
            "capture-ownership/owner.json",
            dict(schema=1, owner="legacy", phase="draining", generation=1, profiles={}),
        )
        first = self.run_owner(
            "route", "--event", "Stop", payload='{"stop_hook_active":false}'
        )
        again = self.run_owner(
            "route", "--event", "Stop", payload='{"stop_hook_active":true}'
        )
        self.assertNotIn("decision", json.loads(first.stdout))
        self.assertIn("systemMessage", json.loads(first.stdout))
        self.assertNotIn("decision", json.loads(again.stdout))
        self.assertIn("systemMessage", json.loads(again.stdout))

    def test_unmapped_mcp_project_does_not_fall_back(self):
        subprocess.run(["git", "init", "-q", str(self.case)], check=True)
        self.run_owner("status")
        self.evidence(
            "capture-ownership/owner.json",
            dict(schema=1, owner="mcp", phase="stable", generation=1, profiles={}),
        )
        result = self.run_owner(
            "route",
            "--event",
            "Stop",
            "--script",
            str(ROOT / "scripts/session-save.sh"),
            payload=json.dumps(dict(cwd=str(self.case))),
        )
        self.assertEqual(result.returncode, 0)
        self.assertNotIn("decision", json.loads(result.stdout))
        self.assertIn("no legacy fallback", result.stderr)
        self.assertFalse((self.base / "session-capture").exists())

    def test_nonobject_hook_input_refuses_write_without_crashing(self):
        for owner in OWNERS:
            for value in ([], None, 5, "text"):
                result = self.run_owner(
                    "route",
                    "--event",
                    "PreToolUse",
                    payload=json.dumps(value),
                    owner=owner,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    json.loads(result.stdout)["hookSpecificOutput"][
                        "permissionDecision"
                    ],
                    "deny",
                )
                self.assertNotIn("Traceback", result.stderr)

    def test_unavailable_user_default_never_blocks_stopping(self):
        default = self.user_profile("default")
        self.register_profiles({}, default=default)
        (default / "capture-profile.json").unlink()
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "Stop",
                payload=json.dumps(dict(cwd=str(self.case))),
                owner=owner,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("decision", json.loads(result.stdout))
            self.assertIn("systemMessage", json.loads(result.stdout))

    def test_runtime_prompt_halt_is_advisory_but_pending_stop_is_preserved(self):
        self.mock_runtime(
            'print(\'{"continue":false,"stopReason":"capture unavailable"}\')\n'
        )
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(self.case))),
                owner=owner,
            )
            output = json.loads(result.stdout)
            self.assertNotIn("continue", output)
            self.assertIn("capture unavailable", json.dumps(output))
        runtime = self.case / "mock-bundle/bin/obsidian-mcp-native"
        runtime.write_text(
            'print(\'{"decision":"block","reason":"pending capture"}\')\n'
        )
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "Stop",
                payload=json.dumps(dict(cwd=str(self.case))),
                owner=owner,
            )
            self.assertEqual(json.loads(result.stdout)["decision"], "block")

    def test_exclusions_survive_legacy_rollback_and_direct_admission(self):
        private = self.case / "private"
        private.mkdir()
        self.register_profiles({}, excluded=[private])
        self.assertEqual(self.handoff("legacy").returncode, 0)
        marker = self.case / "legacy-ran"
        script = self.case / "legacy.sh"
        script.write_text("#!/bin/sh\ntouch " + str(marker) + "\n")
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "Stop",
                "--script",
                str(script),
                payload=json.dumps(dict(cwd=str(private))),
                owner=owner,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("excluded", result.stdout)
            result = subprocess.run(
                [sys.executable, str(owner), "legacy", "--", "bash", str(script)],
                cwd=private,
                env=self.env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("excluded", result.stderr)
            result = subprocess.run(
                [
                    sys.executable,
                    str(owner),
                    "record-commit",
                    "--commit",
                    "d" * 40,
                    "--vault",
                    str(self.vault),
                    "--target",
                    "note.md",
                ],
                cwd=private,
                env=self.env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("excluded", result.stderr)
        for arguments in (
            [
                "--prepare",
                str(self.vault),
                str(self.case / "source"),
                "private",
                str(private),
            ],
            [
                str(self.case / "snapshot"),
                str(self.case / "config"),
                str(self.vault),
                str(self.case / "source"),
                "private",
                "false",
                "false",
                str(private),
            ],
        ):
            result = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts/lib/session-capture.py"),
                    *arguments,
                ],
                env=self.env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
        self.assertFalse(marker.exists())
        self.assertFalse((self.base / "session-capture").exists())
        self.assertFalse((self.state / "pending-commits").exists())

    def test_unmapped_capture_never_blocks_prompts_or_ordinary_shell_work(self):
        self.register_profiles({})
        for owner in OWNERS:
            for event, extra in (
                ("UserPromptSubmit", {}),
                ("PreToolUse", {"tool_name": "Bash", "tool_input": {"command": "pwd"}}),
                ("Stop", {}),
            ):
                with self.subTest(owner=owner, event=event):
                    result = self.run_owner(
                        "route",
                        "--event",
                        event,
                        payload=json.dumps(dict(cwd=str(self.case), **extra)),
                        owner=owner,
                    )
                    output = json.loads(result.stdout)
                    self.assertNotIn("decision", output)
                    self.assertNotIn(
                        "permissionDecision", output.get("hookSpecificOutput", {})
                    )
                    self.assertIn("no legacy fallback", result.stdout)
            result = self.run_owner(
                "route",
                "--event",
                "PreToolUse",
                payload=json.dumps(
                    dict(
                        cwd=str(self.case),
                        tool_name="mcp__obsidian-write__obsidian_keeper_save",
                    )
                ),
                owner=owner,
            )
            self.assertEqual(
                json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"],
                "deny",
            )
        self.assertFalse((self.base / "session-capture").exists())

    def test_user_default_covers_new_workspaces_and_preserves_overrides(self):
        first, second = self.case / "new-course", self.case / "new-code"
        first.mkdir()
        second.mkdir()
        default = self.user_profile("default")
        override = self.attached_profile(second, "override")
        self.register_profiles({second: override}, default=default)
        self.spy_on_git()
        for owner in OWNERS:
            for project, expected in ((first, "default"), (second, "override")):
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(project))),
                    owner=owner,
                )
                self.assertEqual(
                    json.loads(result.stdout)["hookSpecificOutput"][
                        "additionalContext"
                    ],
                    expected,
                )
        self.assertFalse((self.case / "git-probed").exists())

    def test_explicit_exclusion_wins_over_default_and_project_override(self):
        private = self.case / "private"
        private.mkdir()
        sibling = self.case / "private-other"
        sibling.mkdir()
        default = self.user_profile("default")
        override = self.attached_profile(private, "private")
        self.register_profiles({private: override}, default=default, excluded=[private])
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(private))),
                owner=owner,
            )
            self.assertNotIn("decision", json.loads(result.stdout))
            self.assertIn("excluded", result.stdout)
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(sibling))),
                owner=owner,
            )
            self.assertEqual(
                json.loads(result.stdout)["hookSpecificOutput"]["additionalContext"],
                "default",
            )
        self.assertFalse((self.case / "hook-private").exists())

    def test_invalid_override_never_sends_content_to_default(self):
        project = self.case / "project"
        project.mkdir()
        default = self.user_profile("default")
        self.register_profiles(
            {project: self.case / "missing-profile"}, default=default
        )
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(project))),
                owner=owner,
            )
            self.assertNotIn("decision", json.loads(result.stdout))
            self.assertIn("capture", result.stdout)
        self.assertFalse((self.case / "hook-default").exists())

    def test_default_handoff_negotiates_capability_and_retains_existing_mapping(self):
        project = self.case / "course"
        project.mkdir()
        existing = self.attached_profile(project, "course")
        default = self.user_profile("default")
        self.register_profiles({project: existing})
        result = self.handoff("mcp", "--scope", "user", "--profile", str(default))
        self.assertEqual(result.returncode, 0, result.stderr)
        record = json.loads(result.stdout)
        self.assertEqual(record["default_profile"], str(default))
        self.assertEqual(record["profiles"][str(project)], str(existing))
        incompatible = self.user_profile("old-user", supported=False)
        result = self.handoff("mcp", "--scope", "user", "--profile", str(incompatible))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("user", result.stderr)
        self.assertEqual(
            json.loads((self.state / "owner.json").read_text())["default_profile"],
            str(default),
        )

    def test_pending_default_blocks_handoff_without_discarding_ownership(self):
        default = self.user_profile("default")
        self.register_profiles({}, default=default)
        config = json.loads((default / "capture-profile.json").read_text())
        runtime = Path(config["bundle"]) / "bin/obsidian-mcp-native"
        runtime.write_text(
            runtime.read_text().replace(
                "print('{\"quiescent\":true}')", "print('{\"quiescent\":false}')"
            )
        )
        result = self.handoff("disabled")
        self.assertNotEqual(result.returncode, 0)
        current = json.loads((self.state / "owner.json").read_text())
        self.assertEqual(current["owner"], "mcp")
        self.assertEqual(current["default_profile"], str(default))
        self.assertEqual(current["phase"], "draining")

    def test_exclusion_handoff_is_explicit_and_reversible(self):
        private = self.case / "private"
        private.mkdir()
        default = self.user_profile("default")
        self.register_profiles({})
        result = self.handoff(
            "mcp",
            "--scope",
            "user",
            "--profile",
            str(default),
            "--exclude-project",
            str(private),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["excluded_projects"], [str(private)])
        result = self.handoff("mcp", "--scope", "user", "--profile", str(default))
        self.assertEqual(json.loads(result.stdout)["excluded_projects"], [str(private)])
        result = self.handoff(
            "mcp", "--scope", "user", "--profile", str(default), "--clear-exclusions"
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["excluded_projects"], [])

    def test_runtime_failure_does_not_block_shell_or_misreport_saved_capture(self):
        self.mock_runtime("raise SystemExit(64)\n")
        pending = self.evidence("session-capture/old/activity.json", {"pending": ["old"]})
        original = pending.read_bytes()
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "PreToolUse",
                payload=json.dumps(
                    dict(
                        cwd=str(self.case),
                        tool_name="Bash",
                        tool_input={"command": "pwd"},
                    )
                ),
                owner=owner,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            output = json.loads(result.stdout)
            self.assertNotIn("permissionDecision", output["hookSpecificOutput"])
            self.assertNotIn("updatedInput", output["hookSpecificOutput"])
            self.assertNotIn("decision", output)
            self.assertNotEqual(output.get("continue"), False)
            self.assertIn(
                "unavailable", output["hookSpecificOutput"]["additionalContext"]
            )
            self.assertEqual(pending.read_bytes(), original)

    def test_successful_old_runtime_denials_are_advisory_only_for_pretool_bash(self):
        self.mock_runtime("print('{}')\n")
        pending = self.evidence("session-capture/old/activity.json", {"pending": ["old"]})
        original = pending.read_bytes()
        responses = (
            {"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": "Old pending capture",
                "updatedInput": {"command": "must not execute"},
            }},
            {"decision": "block", "reason": "Old pending capture"},
            {"continue": False, "stopReason": "Old pending capture"},
        )
        for owner in OWNERS:
            for response in responses:
                (self.case / "mock-bundle/bin/obsidian-mcp-native").write_text(
                    "print(" + repr(json.dumps(response)) + ")\n"
                )
                for tool in ("Bash", "Read", "mcp__obsidian_write__obsidian_keeper_save"):
                    with self.subTest(owner=owner, response=response, tool=tool):
                        result = self.run_owner(
                            "route", "--event", "PreToolUse", owner=owner,
                            payload=json.dumps(dict(
                                cwd=str(self.case), tool_name=tool,
                                tool_input={"command": "git commit -m fixture"},
                            )),
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        output = json.loads(result.stdout)
                        if tool == "Bash":
                            self.assertEqual(set(output), {"hookSpecificOutput"})
                            specific = output["hookSpecificOutput"]
                            self.assertEqual(set(specific), {"hookEventName", "additionalContext"})
                            self.assertIn("Old pending capture", specific["additionalContext"])
                            self.assertIn("no successful capture is inferred", specific["additionalContext"])
                        else:
                            self.assertEqual(output, response)
                        self.assertEqual(pending.read_bytes(), original)

    def test_successful_runtime_healthy_rewrite_and_other_event_block_are_preserved(self):
        self.mock_runtime("print('{}')\n")
        for event, response in (
            ("PreToolUse", {"hookSpecificOutput": {
                "hookEventName": "PreToolUse", "permissionDecision": "allow",
                "updatedInput": {"command": "healthy capture executor"},
            }}),
            ("Stop", {"decision": "block", "reason": "Pending capture"}),
        ):
            (self.case / "mock-bundle/bin/obsidian-mcp-native").write_text(
                "print(" + repr(json.dumps(response)) + ")\n"
            )
            for owner in OWNERS:
                result = self.run_owner(
                    "route", "--event", event, owner=owner,
                    payload=json.dumps(dict(cwd=str(self.case), tool_name="Bash")),
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), response)

    def test_empty_state_home_and_symlink_record_refuse(self):
        self.env["XDG_STATE_HOME"] = ""
        self.assertNotEqual(self.run_owner("status").returncode, 0)
        self.env["XDG_STATE_HOME"] = str(self.case / "state")
        self.run_owner("status")
        secret = self.case / "secret"
        secret.write_text("SENSITIVE VALUE")
        (self.state / "owner.json").symlink_to(secret)
        result = self.handoff()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("SENSITIVE VALUE", result.stderr)

    def attached_profile(
        self, project, name, mode="directory", supported=True, hosts=("claude-plugin",)
    ):
        bundle = self.case / ("bundle-" + name)
        (bundle / "bin").mkdir(parents=True)
        capabilities = dict(
            apiVersion=1, hosts=list(hosts) if hosts is not None else None
        )
        if supported:
            capabilities["projectModes"] = {"claude-plugin": ["git", "directory"]}
        (bundle / "bin/obsidian-mcp-native").write_text(
            "import json,sys,pathlib\n"
            "if sys.argv[1] == 'capabilities':\n"
            " print(" + repr(json.dumps(capabilities)) + ")\n"
            "elif sys.argv[1] == 'drain-status':\n"
            " print('{\"quiescent\":true}')\n"
            "else:\n"
            " event=json.load(sys.stdin)\n"
            " pathlib.Path(" + repr(str(self.case / ("hook-" + name))) + ").touch()\n"
            " print(json.dumps({'hookSpecificOutput':{'hookEventName':event['hook_event_name'],"
            "'additionalContext':" + repr(name) + "}}))\n"
        )
        profile = self.case / ("profile-" + name)
        profile.mkdir(mode=0o700)
        config = profile / "capture-profile.json"
        config.write_text(
            json.dumps(
                dict(
                    host="claude-plugin",
                    project=str(project),
                    projectMode=mode,
                    active=True,
                    bundle=str(bundle),
                    releaseSha256="a" * 64,
                )
            )
        )
        config.chmod(0o600)
        return profile

    def user_profile(self, name, supported=True):
        profile = self.attached_profile(self.case, name)
        config = profile / "capture-profile.json"
        value = json.loads(config.read_text())
        value["scope"] = "user"
        value.pop("project")
        value.pop("projectMode")
        config.write_text(json.dumps(value))
        runtime = Path(value["bundle"]) / "bin/obsidian-mcp-native"
        script = runtime.read_text()
        if supported:
            script = script.replace(
                '"apiVersion": 1',
                '"captureScopes": {"claude-plugin": ["project", "user"]}, "apiVersion": 1',
            )
        runtime.write_text(script)
        return profile

    def register_profiles(self, mapping, default=None, excluded=()):
        self.run_owner("status")
        self.evidence(
            "capture-ownership/owner.json",
            dict(
                schema=1,
                owner="mcp",
                phase="stable",
                generation=1,
                profiles={str(root): str(profile) for root, profile in mapping.items()},
                **({"default_profile": str(default)} if default else {}),
                excluded_projects=[str(root) for root in excluded],
            ),
        )

    def spy_on_git(self):
        tools = self.case / "no-git"
        tools.mkdir()
        spy = tools / "git"
        spy.write_text(
            "#!/bin/sh\n: > " + str(self.case / "git-probed") + "\nexit 99\n"
        )
        spy.chmod(0o755)
        self.env["PATH"] = str(tools) + os.pathsep + self.env["PATH"]

    def test_plain_directory_session_routes_without_git_in_both_packages(self):
        project = self.case / "plain"
        nested = project / "nested"
        nested.mkdir(parents=True)
        profile = self.attached_profile(project, "plain")
        self.register_profiles({project: profile})
        self.spy_on_git()
        for owner in OWNERS:
            for cwd in (project, nested):
                for event in ("SessionStart", "UserPromptSubmit", "Stop"):
                    with self.subTest(owner=owner, cwd=cwd, event=event):
                        result = self.run_owner(
                            "route",
                            "--event",
                            event,
                            payload=json.dumps(dict(cwd=str(cwd))),
                            owner=owner,
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        output = json.loads(result.stdout)
                        self.assertEqual(
                            output.get("hookSpecificOutput", {}).get(
                                "additionalContext"
                            ),
                            "plain",
                        )
                        self.assertNotIn("decision", output)
        self.assertFalse((self.case / "git-probed").exists())

    def test_directory_mapping_refuses_sibling_prefix_and_symlink_escape(self):
        project, outside = self.case / "plain", self.case / "plain-sibling"
        project.mkdir()
        outside.mkdir()
        escape = project / "escape"
        escape.symlink_to(outside, target_is_directory=True)
        self.register_profiles({project: self.attached_profile(project, "plain")})
        for owner in OWNERS:
            for cwd in (outside, escape):
                result = self.run_owner(
                    "route",
                    "--event",
                    "Stop",
                    payload=json.dumps(dict(cwd=str(cwd))),
                    owner=owner,
                )
                self.assertNotIn("decision", json.loads(result.stdout))
                self.assertIn("no legacy fallback", result.stdout)
        self.assertFalse((self.case / "hook-plain").exists())

    def test_most_specific_directory_profile_is_independent_of_registration_order(self):
        outer = self.case / "plain"
        inner = outer / "nested"
        inner.mkdir(parents=True)
        outer_profile = self.attached_profile(outer, "outer")
        inner_profile = self.attached_profile(inner, "inner")
        for mapping in (
            {outer: outer_profile, inner: inner_profile},
            {inner: inner_profile, outer: outer_profile},
        ):
            self.register_profiles(mapping)
            for owner in OWNERS:
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(inner))),
                    owner=owner,
                )
                self.assertEqual(
                    json.loads(result.stdout)
                    .get("hookSpecificOutput", {})
                    .get("additionalContext"),
                    "inner",
                )

    def test_directory_mode_is_validated_before_dispatch(self):
        project = self.case / "plain"
        project.mkdir()
        profile = self.attached_profile(project, "plain")
        self.register_profiles({project: profile})
        config = profile / "capture-profile.json"
        value = json.loads(config.read_text())
        for mode in ("", None, "direcotry"):
            value["projectMode"] = mode
            config.write_text(json.dumps(value))
            for owner in OWNERS:
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(project))),
                    owner=owner,
                )
                self.assertNotIn("decision", json.loads(result.stdout))
                self.assertIn("project mode", result.stderr)
        self.assertFalse((self.case / "hook-plain").exists())

    def test_directory_profile_requires_advertised_pinned_runtime_capability(self):
        project = self.case / "plain"
        project.mkdir()
        profile = self.attached_profile(project, "old", supported=False)
        self.register_profiles({project: profile})
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(project))),
                owner=owner,
            )
            self.assertNotIn("decision", json.loads(result.stdout))
            self.assertIn("does not advertise directory", result.stderr)
        self.assertFalse((self.case / "hook-old").exists())

    @unittest.skipUnless(
        os.environ.get("OBSIDIAN_PUBLIC_CLIENT_SOURCE"),
        "set OBSIDIAN_PUBLIC_CLIENT_SOURCE to the CI-pinned public capture source",
    )
    def test_capabilities_reports_untrusted_release(self):
        profile = self.user_profile("untrusted")
        source = Path(os.environ["OBSIDIAN_PUBLIC_CLIENT_SOURCE"])
        bundle = self.case / "public-release"
        subprocess.run(
            [
                sys.executable, "-B", str(source / "scripts/pack-obsidian-mcp-client.py"),
                "--output", str(bundle),
            ],
            check=True,
            capture_output=True,
            timeout=30,
        )
        config = profile / "capture-profile.json"
        value = json.loads(config.read_text())
        value.update(
            bundle=str(bundle),
            releaseSha256=hashlib.sha256((bundle / "release.json").read_bytes()).hexdigest(),
        )
        config.write_text(json.dumps(value))
        self.register_profiles({}, default=profile)
        (bundle / "bin/unlisted").touch()

        for owner in OWNERS:
            with self.subTest(owner=owner):
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(self.case))),
                    owner=owner,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("BUNDLE_UNTRUSTED", result.stderr)
                self.assertNotIn("does not advertise", result.stderr)

    @unittest.skipUnless(
        os.environ.get("OBSIDIAN_PUBLIC_CLIENT_SOURCE"),
        "set OBSIDIAN_PUBLIC_CLIENT_SOURCE to the CI-pinned public capture source",
    )
    def test_shipped_verifier_accepts_the_pinned_public_release(self):
        source = Path(os.environ["OBSIDIAN_PUBLIC_CLIENT_SOURCE"])
        bundle = self.case / "public-release"
        subprocess.run(
            [
                sys.executable, "-B", str(source / "scripts/pack-obsidian-mcp-client.py"),
                "--output", str(bundle),
            ],
            check=True,
            capture_output=True,
            timeout=30,
        )
        release = (bundle / "release.json").read_bytes()
        scripts = ROOT / "packages/codex/skills/setup/scripts"
        (pin_path,) = scripts.glob("client-v*.pin.json")
        published = json.loads(pin_path.read_bytes())["assets"]
        self.assertEqual(
            hashlib.sha256(release).hexdigest(),
            published["obsidian-mcp-client.release.json"]["sha256"],
            "public source does not reproduce the release in " + pin_path.name,
        )
        for owner in OWNERS:
            with self.subTest(owner=owner):
                metadata = runpy.run_path(str(owner))["codex_verify"](
                    {
                        "bundle": str(bundle),
                        "externalReleaseSha256": hashlib.sha256(release).hexdigest(),
                    }
                )
                self.assertEqual(metadata["releaseId"], json.loads(release)["releaseId"])

    def test_failed_capabilities_probe_does_not_expose_raw_output(self):
        profile = self.user_profile("unavailable")
        self.register_profiles({}, default=profile)
        runtime = self.case / "bundle-unavailable/bin/obsidian-mcp-native"
        runtime.write_text(
            "import sys\n"
            "print('obsidian-mcp-native: PRIVATE_VALUE', file=sys.stderr)\n"
            "print('BUNDLE_UNTRUSTED PRIVATE_VALUE')\n"
            "raise SystemExit(64)\n"
        )
        result = self.run_owner(
            "route",
            "--event",
            "UserPromptSubmit",
            payload=json.dumps(dict(cwd=str(self.case))),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("public runtime capabilities probe failed (exit 64)", result.stderr)
        self.assertNotIn("PRIVATE_VALUE", result.stderr + result.stdout)

    def test_directory_capability_requires_declared_host_before_route_and_handoff(self):
        project = self.case / "plain"
        project.mkdir()
        for index, hosts in enumerate((None, ["codex"])):
            name = "host-" + str(index)
            profile = self.attached_profile(project, name, hosts=hosts)
            for owner in OWNERS:
                self.register_profiles({project: profile})
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(project))),
                    owner=owner,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("decision", json.loads(result.stdout))
                refused = self.run_owner(
                    "handoff",
                    "--owner",
                    "mcp",
                    "--project",
                    str(project),
                    "--profile",
                    str(profile),
                    "--verification",
                    "legacy-writers-stopped-and-history-inspected",
                    owner=owner,
                )
                self.assertNotEqual(refused.returncode, 0)
            self.assertFalse((self.case / ("hook-" + name)).exists())

    def test_nonobject_profile_or_capability_is_an_explicit_refusal(self):
        project = self.case / "plain"
        project.mkdir()
        profile = self.attached_profile(project, "plain")
        self.register_profiles({project: profile})
        config = profile / "capture-profile.json"
        original = config.read_bytes()
        runtime = self.case / "bundle-plain/bin/obsidian-mcp-native"
        for damaged in ("profile", "capability"):
            if damaged == "profile":
                config.write_text("[]")
            else:
                config.write_bytes(original)
                runtime.write_text("print('[]')\n")
            for owner in OWNERS:
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(project))),
                    owner=owner,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("decision", json.loads(result.stdout))
                self.assertNotIn("Traceback", result.stderr)

    def test_capability_and_hook_share_one_execution_deadline(self):
        project = self.case / "plain"
        project.mkdir()
        profile = self.attached_profile(project, "plain")
        output = json.dumps(
            dict(
                hookSpecificOutput=dict(
                    hookEventName="UserPromptSubmit", additionalContext="context"
                )
            )
        ).encode()
        for owner in OWNERS:
            module = runpy.run_path(str(owner))
            function = module["public_hook"]
            responses = [
                subprocess.CompletedProcess(
                    [],
                    0,
                    json.dumps(
                        dict(
                            apiVersion=1,
                            hosts=["claude-plugin"],
                            projectModes={"claude-plugin": ["directory"]},
                        )
                    ).encode(),
                ),
                subprocess.CompletedProcess([], 0, output),
            ]
            with mock.patch.object(
                module["subprocess"], "run", side_effect=responses
            ) as runner, mock.patch.object(
                module["time"], "monotonic", side_effect=[0, 3]
            ), mock.patch.dict(
                os.environ, self.env
            ):
                self.assertEqual(function(profile, 1, {}, "UserPromptSubmit", 5), 0)
            self.assertEqual(
                [call.kwargs["timeout"] for call in runner.call_args_list], [5, 2]
            )

    def test_symlink_loops_do_not_bypass_explicit_hook_results(self):
        project = self.case / "plain"
        project.mkdir()
        profile = self.attached_profile(project, "plain")
        first, second = self.case / "loop-a", self.case / "loop-b"
        first.symlink_to(second)
        second.symlink_to(first)
        for mapping, cwd, must_refuse in (
            ({project: profile, first: profile}, project, False),
            ({project: profile}, first, True),
            ({project: first}, project, True),
        ):
            self.register_profiles(mapping)
            for owner in OWNERS:
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(cwd))),
                    owner=owner,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                output = json.loads(result.stdout)
                self.assertNotIn("decision", output)
                if must_refuse:
                    self.assertIn(
                        "unavailable", output["hookSpecificOutput"]["additionalContext"]
                    )
                else:
                    self.assertTrue(
                        "unavailable"
                        in output.get("hookSpecificOutput", {}).get(
                            "additionalContext", ""
                        )
                        or output.get("hookSpecificOutput", {}).get("additionalContext")
                        == "plain"
                    )
                self.assertNotIn("Traceback", result.stderr)

    def test_noncanonical_duplicate_project_registration_is_refused(self):
        project = self.case / "plain"
        project.mkdir()
        profile = self.attached_profile(project, "plain")
        self.register_profiles({project: profile, str(project) + "/.": profile})
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(project))),
                owner=owner,
            )
            self.assertNotIn("decision", json.loads(result.stdout))
            self.assertIn("canonical project registration", result.stderr)

    def test_nested_git_remains_directory_session_only_until_explicitly_mapped(self):
        project = self.case / "plain"
        inner = project / "repository"
        inner.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(inner)], check=True)
        outer_profile = self.attached_profile(project, "outer")
        self.register_profiles({project: outer_profile})
        self.spy_on_git()
        result = self.run_owner(
            "route",
            "--event",
            "UserPromptSubmit",
            payload=json.dumps(dict(cwd=str(inner))),
        )
        self.assertEqual(
            json.loads(result.stdout)
            .get("hookSpecificOutput", {})
            .get("additionalContext"),
            "outer",
        )
        self.assertFalse((self.case / "git-probed").exists())
        self.env["PATH"] = self.env["PATH"].split(os.pathsep, 1)[1]
        inner_profile = self.attached_profile(inner, "git", mode="git")
        self.register_profiles({project: outer_profile, inner: inner_profile})
        for owner in OWNERS:
            result = self.run_owner(
                "route",
                "--event",
                "UserPromptSubmit",
                payload=json.dumps(dict(cwd=str(inner))),
                owner=owner,
            )
            self.assertEqual(
                json.loads(result.stdout)
                .get("hookSpecificOutput", {})
                .get("additionalContext"),
                "git",
            )

    def mock_runtime(self, program):
        subprocess.run(["git", "init", "-q", str(self.case)], check=True)
        bundle = self.case / "mock-bundle"
        (bundle / "bin").mkdir(parents=True)
        (bundle / "bin/obsidian-mcp-native").write_text(program)
        profile = self.case / "mock-profile"
        profile.mkdir(mode=0o700)
        path = profile / "capture-profile.json"
        path.write_text(
            json.dumps(
                dict(
                    host="claude-plugin",
                    project=str(self.case),
                    active=True,
                    bundle=str(bundle),
                )
            )
        )
        path.chmod(0o600)
        self.run_owner("status")
        self.evidence(
            "capture-ownership/owner.json",
            dict(
                schema=1,
                owner="mcp",
                phase="stable",
                generation=1,
                profiles={str(self.case): str(profile)},
            ),
        )

    def test_failed_public_runtime_becomes_explicit_event_refusal(self):
        self.mock_runtime(
            "import sys\nprint('SENSITIVE STDERR', file=sys.stderr)\nraise SystemExit(64)\n"
        )
        for event in (
            "UserPromptSubmit",
            "PreToolUse",
            "Stop",
            "PostToolUse",
            "PostToolUseFailure",
        ):
            with self.subTest(event=event):
                result = self.run_owner(
                    "route",
                    "--event",
                    event,
                    payload=json.dumps(dict(cwd=str(self.case))),
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                output = json.loads(result.stdout)
                if event == "Stop":
                    self.assertNotIn("decision", output)
                    self.assertIn("systemMessage", output)
                elif event == "PreToolUse":
                    self.assertEqual(
                        output["hookSpecificOutput"]["permissionDecision"], "deny"
                    )
                else:
                    self.assertIn(
                        "failed", output["hookSpecificOutput"]["additionalContext"]
                    )
                self.assertNotIn("SENSITIVE STDERR", result.stdout + result.stderr)
        again = self.run_owner(
            "route",
            "--event",
            "Stop",
            payload=json.dumps(dict(cwd=str(self.case), stop_hook_active=True)),
        )
        self.assertIn("systemMessage", json.loads(again.stdout))
        self.assertNotIn("decision", json.loads(again.stdout))
        self.assertFalse((self.base / "session-capture").exists())

    def test_malformed_public_hook_output_cannot_allow_tool(self):
        self.mock_runtime("print('[]')\n")
        for response in (
            "[]",
            "{not json",
            '{"hookSpecificOutput":{"hookEventName":"PostToolUse"}}',
            '{"hookSpecificOutput":{"hookEventName":"PreToolUse","updatedInput":"not an object"}}',
        ):
            (self.case / "mock-bundle/bin/obsidian-mcp-native").write_text(
                "print(" + repr(response) + ")\n"
            )
            result = self.run_owner(
                "route",
                "--event",
                "PreToolUse",
                payload=json.dumps(dict(cwd=str(self.case))),
            )
            self.assertEqual(
                json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"],
                "deny",
            )


class RebindTests(unittest.TestCase):
    """rebind moves every live setup to another client release, or changes nothing."""

    NEW_ID = "2" * 64
    NEW_SHA = "3" * 64
    FIELDS = {"bundle", "releaseSha256", "releaseId"}

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="capture-rebind-")
        self.addCleanup(temporary.cleanup)
        self.case = Path(temporary.name).resolve()
        patch = mock.patch.dict(
            os.environ,
            {"HOME": str(self.case / "home"), "XDG_STATE_HOME": str(self.case / "state")},
        )
        patch.start()
        self.addCleanup(patch.stop)
        os.environ.pop("OBSIDIAN_CAPTURE_LEASE_FD", None)
        self.old = self.bundle("old")
        self.new = self.bundle("new")

    def bundle(self, name):
        path = self.case / "releases" / name
        (path / "bin").mkdir(parents=True)
        capabilities = dict(
            apiVersion=1,
            release_id=self.NEW_ID,
            hosts=["claude-plugin", "codex"],
            captureScopes={"claude-plugin": ["project", "user"], "codex": ["user"]},
            attachedCaptureScopes={"codex": ["user"]},
            userWorkspaceModes={"codex": ["git", "directory"]},
            promptIdentities={"codex": "native-turn-id"},
            projectModes={"claude-plugin": ["git", "directory"]},
            operations=["attach", "profile-status", "drain-status", "hook",
                        "prepare", "retry", "request"],
        )
        # A setup directory holding "reject" fails validation under this client.
        (path / "bin/obsidian-mcp-native").write_text(
            "import json,sys,pathlib\n"
            "if sys.argv[1] == 'capabilities':\n"
            " print(" + repr(json.dumps(capabilities)) + ")\n"
            "else:\n"
            " home=pathlib.Path(sys.argv[sys.argv.index('--home')+1])\n"
            " if (home/'reject').exists(): sys.exit('bad folder setting')\n"
            " d=json.loads((home/'capture-profile.json').read_text())\n"
            # "stale": exits 0 while still reporting the release it replaced.
            " rid='1'*64 if (home/'stale').exists() else d['releaseId']\n"
            " print(json.dumps(dict(status='validated',apiVersion=1,release_id=rid)))\n"
        )
        return path

    def profile(self, home, **extra):
        home.mkdir(parents=True, mode=0o700)
        value = dict(
            schemaVersion=1,
            host="claude-plugin",
            scope="user",
            active=True,
            bundle=str(self.old),
            releaseSha256="a" * 64,
            releaseId="1" * 64,
            python=os.path.realpath(sys.executable),
            folder="Projects",
        )
        value.update(extra)
        path = home / "capture-profile.json"
        path.write_text(json.dumps(value, sort_keys=True, separators=(",", ":")))
        path.chmod(0o600)
        return path

    def install(self, module):
        parent = self.case / "claude"
        files = [
            self.profile(parent),
            self.profile(parent / "workspaces/w1", parentHome=str(parent)),
        ]
        state = parent / "workspaces/w1/capture-state/s.json"
        state.parent.mkdir()
        state.write_text('{"disposition":"pending"}')
        codex = self.case / "codex"
        files.append(self.profile(codex, host="codex", profileMode="attached", files={}))
        base = module["state_path"]()
        module["write"](
            base / "owner.json",
            dict(schema=1, owner="mcp", phase="stable", generation=3,
                 profiles={}, default_profile=str(parent)),
        )
        home = str(self.case / "codex-home")
        binding = dict(
            profile=str(codex), bundle=str(self.old), externalReleaseSha256="a" * 64,
            releaseId="1" * 64, python=os.path.realpath(sys.executable),
        )
        record = module["codex_path"](home)
        module["directory"](record.parent)
        module["write"](
            record,
            dict(binding, schema=1, host="codex", codex_home=home, owner="mcp",
                 delivery="plugin", phase="stable", generation=1,
                 retained_profiles=[dict(binding)]),
        )
        return files, record, state

    def load(self, owner):
        module = runpy.run_path(str(owner), run_name="rebind_test")
        # Release authentication has its own tests; these cover what rebind writes.
        module["rebind"].__globals__["codex_verify"] = lambda binding: {
            "releaseId": self.NEW_ID
        }
        return module

    def run_rebind(self, module, apply):
        return module["rebind"](
            argparse.Namespace(bundle=str(self.new), release_sha256=self.NEW_SHA, apply=apply)
        )

    def snapshot(self, paths):
        return {str(p): p.read_bytes() for p in paths}

    def test_preview_reports_the_setups_and_writes_nothing(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        before = self.snapshot([*files, record, state])
        result = self.run_rebind(module, apply=False)
        self.assertEqual(
            (result["status"], result["setups"], result["codexRecords"]),
            ("preview", 3, 1),
        )
        self.assertEqual(self.snapshot([*files, record, state]), before)

    def test_apply_changes_only_release_fields_and_keeps_records(self):
        for owner in OWNERS:
            with self.subTest(owner=owner):
                self.setUp()
                module = self.load(owner)
                files, record, state = self.install(module)
                originals = {p: json.loads(p.read_text()) for p in files}
                unfinished = state.read_bytes()
                result = self.run_rebind(module, apply=True)
                self.assertEqual((result["status"], result["setups"]), ("rebound", 3))
                for path in files:
                    value = json.loads(path.read_text())
                    changed = {k for k in value if value[k] != originals[path].get(k)}
                    self.assertEqual(changed, self.FIELDS)
                    self.assertEqual(
                        (value["bundle"], value["releaseSha256"], value["releaseId"]),
                        (str(self.new), self.NEW_SHA, self.NEW_ID),
                    )
                self.assertEqual(state.read_bytes(), unfinished)
                saved = sorted(
                    p.read_text() for p in Path(result["backup"]).glob("*.orig")
                )
                self.assertEqual(len(saved), 4)
                backup = Path(result["backup"])
                manifest = json.loads((backup / "manifest.json").read_text())
                for name, target in manifest.items():
                    if Path(target) in originals:
                        self.assertEqual(
                            json.loads((backup / name).read_text()),
                            originals[Path(target)],
                        )
                self.assertEqual(
                    set(manifest.values()), {str(p) for p in [*files, record]}
                )
                self.assertIn(
                    json.dumps(originals[files[0]], sort_keys=True, separators=(",", ":")),
                    saved,
                )

    def test_apply_leaves_the_codex_record_valid_for_the_production_reader(self):
        module = self.load(OWNER)
        self.install(module)
        self.run_rebind(module, apply=True)
        [value] = module["codex_inventory"]()
        self.assertEqual(value["releaseId"], self.NEW_ID)
        self.assertEqual(
            [r["releaseId"] for r in value["retained_profiles"]], [self.NEW_ID]
        )

    def test_a_setup_the_new_client_rejects_restores_every_file(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        (files[1].parent / "reject").touch()
        before = self.snapshot([*files, record, state])
        with self.assertRaisesRegex(ValueError, "restored.*workspaces/w1"):
            self.run_rebind(module, apply=True)
        self.assertEqual(self.snapshot([*files, record, state]), before)

    def test_an_unauthenticated_release_changes_nothing(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        before = self.snapshot([*files, record, state])

        def refuse(binding):
            raise module["OwnershipError"]("public bundle verification failed")

        module["rebind"].__globals__["codex_verify"] = refuse
        with self.assertRaisesRegex(ValueError, "verification failed"):
            self.run_rebind(module, apply=True)
        self.assertEqual(self.snapshot([*files, record, state]), before)

    def test_rebind_is_refused_while_a_handoff_is_draining(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        path = module["state_path"]() / "owner.json"
        module["write"](path, dict(module["read"](path), phase="draining"))
        before = self.snapshot([*files, record, state])
        with self.assertRaisesRegex(ValueError, "resume"):
            self.run_rebind(module, apply=True)
        self.assertEqual(self.snapshot([*files, record, state]), before)

    def assert_restored(self, module, files, record, state, pattern):
        before = self.snapshot([*files, record, state])
        with self.assertRaisesRegex(ValueError, pattern):
            self.run_rebind(module, apply=True)
        self.assertEqual(self.snapshot([*files, record, state]), before)

    def edit_record(self, module, record, **changes):
        module["write"](record, dict(module["read"](record), **changes))

    def test_a_draining_codex_record_is_refused(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        self.edit_record(module, record, phase="draining")
        self.assert_restored(module, files, record, state, "Codex.*draining")

    def test_a_rejection_includes_the_client_reason(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        (files[1].parent / "reject").touch()
        self.assert_restored(module, files, record, state, "bad folder setting")

    def test_a_client_that_reports_another_release_is_rejected(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        (files[1].parent / "stale").touch()
        self.assert_restored(module, files, record, state, "restored.*workspaces/w1")

    def test_a_check_that_cannot_run_names_the_setup(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        value = json.loads(files[1].read_text())
        files[1].write_text(json.dumps(dict(value, python=str(self.case / "none"))))
        self.assert_restored(
            module, files, record, state, "restored.*workspaces/w1.*FileNotFoundError"
        )

    def test_a_client_without_the_needed_capture_scope_is_rejected(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        executable = self.new / "bin/obsidian-mcp-native"
        text = executable.read_text()
        old = '"claude-plugin": ["project", "user"]'
        self.assertIn(old, text)
        executable.write_text(text.replace(old, '"claude-plugin": ["project"]'))
        self.assert_restored(module, files, record, state, "restored.*user-scope capture")

    def test_a_codex_reader_rejection_restores_every_file(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)

        def refuse(binding, deadline=None):
            raise module["OwnershipError"]("codex reader refused")

        module["rebind"].__globals__["codex_profile"] = refuse
        self.assert_restored(module, files, record, state, "codex reader refused")

    def test_an_interrupt_restores_every_file(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        before = self.snapshot([*files, record, state])

        def interrupt(*args):
            raise KeyboardInterrupt

        module["rebind"].__globals__["rebind_check"] = interrupt
        with self.assertRaises(KeyboardInterrupt):
            self.run_rebind(module, apply=True)
        self.assertEqual(self.snapshot([*files, record, state]), before)

    def test_a_failed_restore_continues_and_reports_the_file_and_backup(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        before = self.snapshot([*files, record, state])
        (files[1].parent / "reject").touch()
        real = module["replace_bytes"]
        stuck = files[0]

        def fail_one_restore(path, data):
            if path == stuck and data == before[str(stuck)]:
                raise OSError("disk full")
            real(path, data)

        module["rebind"].__globals__["replace_bytes"] = fail_one_restore
        with self.assertRaises(ValueError) as caught:
            self.run_rebind(module, apply=True)
        message = str(caught.exception)
        self.assertIn("not restored: " + str(stuck), message)
        self.assertIn("rebind-backups", message)
        after = self.snapshot([*files, record, state])
        self.assertEqual(
            [path for path in before if after[path] != before[path]], [str(stuck)]
        )

    def test_replacing_a_file_syncs_its_directory(self):
        module = self.load(OWNER)
        synced = []
        real = os.fsync

        def record_sync(descriptor):
            synced.append(stat.S_ISDIR(os.fstat(descriptor).st_mode))
            real(descriptor)

        with mock.patch.object(os, "fsync", record_sync):
            module["replace_bytes"](self.case / "file", b"x")
        self.assertEqual(synced, [False, True])

    def test_preview_runs_beside_a_capture_but_apply_waits(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        with module["admission"]():
            self.assertEqual(self.run_rebind(module, apply=False)["status"], "preview")
            self.assert_restored(module, files, record, state, "admission busy")

    def test_retained_bindings_that_become_identical_are_merged(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        retained = module["read"](record)["retained_profiles"]
        self.edit_record(
            module,
            record,
            retained_profiles=[dict(retained[0], releaseId="4" * 64), *retained],
        )
        self.run_rebind(module, apply=True)
        [value] = module["codex_inventory"]()
        self.assertEqual(len(value["retained_profiles"]), 1)

    def test_a_missing_retained_profile_is_named_and_nothing_changes(self):
        module = self.load(OWNER)
        files, record, state = self.install(module)
        retained = module["read"](record)["retained_profiles"]
        gone = str(self.case / "gone")
        self.edit_record(
            module,
            record,
            retained_profiles=[*retained, dict(retained[0], profile=gone)],
        )
        self.assert_restored(
            module, files, record, state, "capture setup missing: .*gone"
        )

    def test_both_shipped_copies_are_identical(self):
        self.assertEqual(len({Path(owner).read_bytes() for owner in OWNERS}), 1)

    def test_a_second_apply_reports_unchanged(self):
        module = self.load(OWNER)
        self.install(module)
        self.run_rebind(module, apply=True)
        self.assertEqual(self.run_rebind(module, apply=True)["status"], "unchanged")


class AddCommitTests(unittest.TestCase):
    """add-commit reaches the client only through ownership, exclusion, and the lease."""

    setUp_owner = OwnershipTests.setUp
    run_owner = OwnershipTests.run_owner
    HASH = "a" * 40

    def setUp(self):
        self.setUp_owner()
        self.record = self.case / "client-ran.json"
        bundle = self.case / "bundle"
        (bundle / "bin").mkdir(parents=True)
        (bundle / "bin/obsidian-mcp-native").write_text(
            "import fcntl,json,os,sys,pathlib\n"
            "if sys.argv[1] == 'hook':\n"
            " pathlib.Path(" + repr(str(self.record)) + ").write_text(\n"
            "  os.environ.get('OBSIDIAN_CAPTURE_ADD_COMMIT', 'null'))\n"
            " print('{}'); sys.exit(0)\n"
            "fd = int(os.environ['OBSIDIAN_CAPTURE_LEASE_FD'])\n"
            "held = False\n"
            "try:\n"
            " fcntl.flock(os.open(os.environ['LOCK_PATH'], os.O_RDWR),\n"
            "  fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
            "except BlockingIOError:\n"
            " held = True\n"
            "pathlib.Path(" + repr(str(self.record)) + ").write_text(json.dumps(\n"
            " dict(argv=sys.argv[1:], inode=os.fstat(fd).st_ino, held=held,\n"
            "      git_dir=os.environ.get('GIT_DIR'))))\n"
            "print('{\"status\":\"pending\"}')\n"
            "sys.exit(int(os.environ.get('FAKE_EXIT', '0')))\n"
        )
        self.bundle = bundle
        self.env["LOCK_PATH"] = str(self.state / "admission.lock")
        self.project = self.repository("project")
        self.home = self.profile(self.case / "parent", self.project)
        self.owner_record()

    def repository(self, name):
        path = self.case / name
        path.mkdir(parents=True)
        self.git(path, "init", "-q")
        self.git(path, "commit", "-q", "--allow-empty", "-m", "first")
        return path

    def git(self, path, *arguments):
        subprocess.run(
            ["git", "-C", str(path), *arguments],
            env=self.env,
            check=True,
            capture_output=True,
        )

    def profile(self, home, project, **extra):
        home.mkdir(parents=True, mode=0o700)
        value = dict(
            host="claude-plugin",
            active=True,
            scope="project",
            project=None if project is None else str(project),
            bundle=str(self.bundle),
        )
        value.update(extra)
        path = home / "capture-profile.json"
        path.write_text(json.dumps(value))
        path.chmod(0o600)
        return home

    def owner_record(self, **changes):
        for path in (self.base, self.state):
            path.mkdir(parents=True, exist_ok=True)
            path.chmod(0o700)
        value = dict(
            schema=1,
            owner="mcp",
            phase="stable",
            generation=1,
            profiles={str(self.project): str(self.home)},
        )
        value.update(changes)
        path = self.state / "owner.json"
        path.write_text(json.dumps(value))
        path.chmod(0o600)

    def add(self, repo, *extra, home=None, owner=OWNER):
        return self.run_owner(
            "add-commit",
            "--home",
            str(home or self.home),
            "--session",
            "b" * 64,
            "--repo",
            str(repo),
            "--commit",
            self.HASH,
            *extra,
            owner=owner,
        )

    def assert_reached_client(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"status": "pending"})
        return json.loads(self.record.read_text())

    def assert_never_ran(self, result, message):
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.record.exists(), "the client must not run")

    def test_hook_passes_the_add_commit_prefix(self):
        for owner in OWNERS:
            with self.subTest(owner=owner):
                result = self.run_owner(
                    "route",
                    "--event",
                    "UserPromptSubmit",
                    payload=json.dumps(dict(cwd=str(self.project))),
                    owner=owner,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    json.loads(self.record.read_text()),
                    [sys.executable, str(owner), "add-commit"],
                )

    def test_add_commit_passes_the_lease_and_arguments_through(self):
        other = self.repository("other")
        self.env["GIT_DIR"] = str(self.project / ".git")
        for owner in OWNERS:
            with self.subTest(owner=owner):
                ran = self.assert_reached_client(
                    self.add(other, "--path", "Projects/Development/x.md", owner=owner)
                )
                self.assertEqual(
                    ran["argv"],
                    [
                        "add-commit",
                        "--home",
                        str(self.home),
                        "--session",
                        "b" * 64,
                        "--repo",
                        str(other),
                        "--commit",
                        self.HASH,
                        "--path",
                        "Projects/Development/x.md",
                    ],
                )
                self.assertEqual(
                    ran["inode"], (self.state / "admission.lock").stat().st_ino
                )
                self.assertIsNone(ran["git_dir"])
                self.assertTrue(ran["held"], "the lock must be held while it runs")
        self.env["FAKE_EXIT"] = "64"
        self.assertEqual(self.add(other).returncode, 64)

    def user_default(self):
        parent = self.profile(self.case / "user", None, scope="user")
        self.owner_record(profiles={}, default_profile=str(parent))
        return parent

    def test_add_commit_accepts_a_workspace_setup_of_the_default(self):
        parent = self.user_default()
        child = self.profile(
            parent / "workspaces" / ("c" * 64), self.project, parentHome=str(parent)
        )
        self.assert_reached_client(self.add(self.repository("other"), home=child))

    def test_add_commit_refuses_a_setup_that_only_names_a_registered_parent(self):
        parent = self.user_default()
        other = self.repository("other")
        foreign = self.case / "foreign-bundle"
        shutil.copytree(self.bundle, foreign)
        for name, home, extra in (
            ("outside the parent", self.case / "elsewhere" / ("c" * 64), {}),
            ("not a workspace key", parent / "workspaces/w1", {}),
            (
                "another bundle",
                parent / "workspaces" / ("d" * 64),
                dict(bundle=str(foreign)),
            ),
        ):
            with self.subTest(name=name):
                child = self.profile(
                    home, self.project, parentHome=str(parent), **extra
                )
                self.assert_never_ran(self.add(other, home=child), "not registered")

    def test_add_commit_refuses_excluded_root_subfolder_and_foreign_worktree(
        self,
    ):
        private = self.repository("Private")
        nested = self.repository("Private/inner")
        outside = self.case / "outside-worktree"
        self.git(private, "worktree", "add", "-q", "--detach", str(outside))
        (private / "sub").mkdir()
        self.owner_record(excluded_projects=[str(private)])
        cases = [private, private / "sub", nested, outside]
        for repo in cases:
            with self.subTest(repo=repo):
                self.assert_never_ran(self.add(repo), "excluded")
        self.assert_reached_client(self.add(self.repository("Private-sibling")))

    def test_add_commit_withholds_a_repository_containing_an_excluded_repository(
        self,
    ):
        outer = self.repository("outer")
        inner = self.repository("outer/secret")
        self.owner_record(excluded_projects=[str(inner)])
        # The excluded folder is a project of its own with its own history, so
        # the outer commit record carries paths into it. That is the leak.
        self.assert_never_ran(self.add(outer), "excluded but sits inside")
        # The excluded repository on its own is still refused by the existing
        # check, unchanged by this one.
        self.assert_never_ran(self.add(inner), "excluded for this repository")

    def test_add_commit_withholds_an_excluded_subfolder_inside_a_repository(
        self,
    ):
        outer = self.repository("outer")
        (outer / "vendor").mkdir()
        self.owner_record(excluded_projects=[str(outer / "vendor")])
        # The operator excluded a path inside this repository. Its contents are
        # not to be captured, and the whole commit record is withheld rather
        # than narrowed to the paths outside the exclusion.
        self.assert_never_ran(self.add(outer), "excluded but sits inside")
        # Removing the exclusion restores capture; nothing else about the
        # repository changed.
        self.owner_record(excluded_projects=[])
        self.assert_reached_client(self.add(outer))

    def test_add_commit_matches_an_exclusion_typed_in_another_case(self):
        private = self.repository("Private")
        typed = self.case / "private"
        if not (typed.exists() and os.path.samefile(typed, private)):
            self.skipTest("needs a case-insensitive filesystem")
        self.owner_record(excluded_projects=[str(typed)])
        self.assert_never_ran(self.add(private), "excluded")

    def test_add_commit_withholds_an_exclusion_with_a_case_aliased_ancestor(self):
        outer = self.repository("Outer")
        typed = self.case / "outer"
        if not (typed.exists() and typed.samefile(outer)):
            self.skipTest("needs a case-insensitive filesystem")
        vendor = outer / "vendor"
        vendor.mkdir()
        (vendor / "tracked.txt").write_text("fixture\n")
        self.git(outer, "add", "vendor/tracked.txt")
        self.git(outer, "commit", "-qm", "track vendor fixture")
        self.owner_record(excluded_projects=[str(typed / "vendor")])
        for owner in OWNERS:
            with self.subTest(owner=owner):
                self.assert_never_ran(
                    self.add(outer, owner=owner), "excluded but sits inside"
                )

    def test_add_commit_checks_exclusions_under_each_registered_worktree(self):
        main = self.repository("main checkout")
        linked = self.case / "linked checkout\nfixture"
        self.git(main, "worktree", "add", "-q", "--detach", str(linked))
        (main / "vendor").mkdir()
        (linked / "vendor").mkdir()
        other = self.repository("other checkout\nfixture")
        for owner in OWNERS:
            for excluded_root, requested_root in ((main, linked), (linked, main)):
                with self.subTest(owner=owner, requested=requested_root):
                    self.owner_record(excluded_projects=[str(excluded_root / "vendor")])
                    self.assert_never_ran(
                        self.add(requested_root, owner=owner), "excluded but sits inside"
                    )
            self.assert_reached_client(self.add(other, owner=owner))
            self.record.unlink()

    def test_add_commit_refuses_linked_capture_when_primary_root_is_unavailable(self):
        primary = self.case / "primary checkout"
        metadata = self.case / "separate metadata"
        self.git(
            self.case, "init", "-q", "--separate-git-dir", str(metadata), str(primary)
        )
        self.git(primary, "commit", "-q", "--allow-empty", "-m", "fixture")
        linked = self.case / "linked checkout"
        self.git(primary, "worktree", "add", "-q", "--detach", str(linked))
        excluded = primary / "vendor"
        excluded.mkdir()

        bare = self.case / "bare repository"
        bare_linked = self.case / "bare linked checkout"
        self.git(self.case, "clone", "-q", "--bare", str(primary), str(bare))
        self.git(bare, "worktree", "add", "-q", "--detach", str(bare_linked))

        for owner in OWNERS:
            with self.subTest(owner=owner):
                self.owner_record(excluded_projects=[str(excluded)])
                self.assert_never_ran(
                    self.add(linked, owner=owner), "primary worktree identity unavailable"
                )
                self.assert_reached_client(self.add(bare_linked, owner=owner))
                self.owner_record(excluded_projects=[str(bare)])
                self.assert_reached_client(self.add(primary, owner=owner))
                self.record.unlink()

    def test_add_commit_checks_the_primary_git_pointer_when_git_lists_metadata(self):
        primary = self.case / "primary checkout"
        metadata = self.case / "separate metadata"
        metadata.mkdir()
        self.git(
            self.case, "init", "-q", "--separate-git-dir",
            str(metadata / ".git"), str(primary),
        )
        self.git(primary, "commit", "-q", "--allow-empty", "-m", "fixture")
        linked = self.case / "linked checkout"
        self.git(primary, "worktree", "add", "-q", "--detach", str(linked))
        other = self.repository("unrelated")

        for owner in OWNERS:
            with self.subTest(owner=owner):
                self.owner_record(excluded_projects=[str(primary / "missing vendor")])
                self.assert_never_ran(
                    self.add(linked, owner=owner), "excluded but sits inside"
                )
                self.assert_reached_client(self.add(other, owner=owner))
                self.record.unlink()

    def test_add_commit_requires_updating_the_exclusion_after_moving_the_folder(self):
        outer = self.repository("outer")
        excluded = outer / "vendor"
        excluded.mkdir()
        moved = self.case / "vendor"
        self.owner_record(excluded_projects=[str(excluded)])
        excluded.rename(moved)
        self.assert_never_ran(self.add(outer), "update or remove the configured exclusion")
        self.owner_record(excluded_projects=[str(moved)])
        self.assert_reached_client(self.add(outer))

    def test_add_commit_ignores_git_variables_when_checking_exclusions(self):
        private = self.repository("Private")
        allowed = self.repository("allowed")
        self.owner_record(excluded_projects=[str(private)])
        self.env["GIT_DIR"] = str(allowed / ".git")
        self.env["GIT_WORK_TREE"] = str(allowed)
        self.assert_never_ran(self.add(private), "excluded")

    def test_add_commit_with_a_deleted_excluded_folder_still_allows_others(self):
        self.owner_record(excluded_projects=[str(self.case / "gone")])
        self.assert_reached_client(self.add(self.repository("other")))

    def test_add_commit_names_why_a_repository_cannot_be_checked(self):
        self.owner_record(excluded_projects=[str(self.case / "gone")])
        plain = self.case / "plain"
        plain.mkdir()
        self.assert_never_ran(self.add(plain), "repository identity unavailable")
        self.assert_never_ran(self.add(plain), "not a git repository")

    def test_add_commit_refuses_an_incomplete_worktree_list(self):
        other = self.repository("other")
        self.owner_record(excluded_projects=[str(self.case / "gone")])
        real_git = shutil.which("git")
        self.assertIsNotNone(real_git)
        tools = self.case / "tools"
        tools.mkdir()
        fake = tools / "git"
        fake.write_text(
            "#!" + sys.executable + "\n"
            "import os, sys\n"
            "if sys.argv[3:5] == ['worktree', 'list']:\n"
            "    print('worktree ' + sys.argv[2])\n"
            "    sys.exit(0)\n"
            "os.execv(" + repr(real_git) + ", sys.argv)\n"
        )
        fake.chmod(0o700)
        self.env["PATH"] = str(tools) + os.pathsep + self.env["PATH"]
        for owner in OWNERS:
            with self.subTest(owner=owner):
                self.assert_never_ran(
                    self.add(other, owner=owner), "worktree identity unavailable"
                )

    def test_add_commit_names_a_missing_git(self):
        other = self.repository("other")
        self.owner_record(excluded_projects=[str(self.case / "gone")])
        empty = self.case / "no-tools"
        empty.mkdir()
        self.env["PATH"] = str(empty)
        self.assert_never_ran(self.add(other), "git could not be run")

    def test_add_commit_names_an_unreadable_setup(self):
        bare = self.case / "bare"
        bare.mkdir(mode=0o700)
        self.assert_never_ran(
            self.add(self.repository("other"), home=bare), "capture setup unreadable"
        )

    def test_add_commit_stops_a_client_that_hangs(self):
        other = self.repository("other")
        client = self.bundle / "bin/obsidian-mcp-native"
        client.write_text("import time\ntime.sleep(30)\n")
        shortened = (
            "import runpy,sys\n"
            "module = runpy.run_path(sys.argv.pop(1))\n"
            "module['add_commit'].__globals__['ADD_COMMIT_TIMEOUT'] = 1\n"
            "sys.exit(module['main']())\n"
        )
        result = subprocess.run(
            [
                sys.executable,
                "-c",
                shortened,
                str(OWNER),
                "add-commit",
                "--home",
                str(self.home),
                "--session",
                "b" * 64,
                "--repo",
                str(other),
                "--commit",
                self.HASH,
            ],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not finish within 1 seconds", result.stderr)
        self.assertIn("PUBLICATION_AMBIGUOUS", result.stderr)

    def test_add_commit_refused_while_draining_disabled_or_legacy(self):
        other = self.repository("other")
        for changes in (
            dict(phase="draining"),
            dict(owner="disabled"),
            dict(owner="legacy"),
        ):
            with self.subTest(changes=changes):
                self.owner_record(**changes)
                self.assert_never_ran(self.add(other), "writer owner is")

    def test_add_commit_refuses_an_unregistered_home(self):
        other = self.repository("other")
        stray = self.profile(
            self.case / "stray", self.project, parentHome=str(self.case / "unknown")
        )
        self.assert_never_ran(self.add(other, home=stray), "not registered")
        orphan = self.profile(self.case / "orphan", self.project)
        self.assert_never_ran(self.add(other, home=orphan), "not registered")


if __name__ == "__main__":
    unittest.main()
