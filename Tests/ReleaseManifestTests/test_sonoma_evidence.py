"""Offline policy tests. No signing keys, network, Actions approval or emulated host qualification."""
from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tarfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("sonoma", ROOT / "Scripts/sonoma-evidence.py")
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)
SHA = "1" * 40
BINARY = b"test fixture"
REPO = "Alexsvensson99/PkgLift"


class SonomaTests(unittest.TestCase):
    def setUp(self):
        self.now = datetime.now(timezone.utc) - timedelta(seconds=5)
        self.archive = io.BytesIO()
        with tarfile.open(fileobj=self.archive, mode="w:gz") as archive:
            for name, value in [("pkglift", BINARY), ("PkgLift_PkgLiftRegistry.bundle/file", b"registry")]:
                member = tarfile.TarInfo(name)
                member.size = len(value)
                archive.addfile(member, io.BytesIO(value))
        self.data = self.archive.getvalue()
        self.args = SimpleNamespace(
            run_id=123, attempt=2, required_macos_major=14, version="1.2.0", source_commit=SHA,
            archive_sha256=hashlib.sha256(self.data).hexdigest(), binary_sha256=hashlib.sha256(BINARY).hexdigest(),
            archive=MagicMock(), output_dir=MagicMock())
        self.args.archive.is_file.return_value = True
        self.args.archive.is_symlink.return_value = False
        self.args.archive.open.side_effect = lambda *_: io.BytesIO(self.data)
        self.env = {
            "GITHUB_SERVER_URL": "https://github.com", "GITHUB_REPOSITORY": REPO,
            "GITHUB_REPOSITORY_ID": "1331273590", "GITHUB_REPOSITORY_OWNER_ID": "25175104",
            "GITHUB_ACTIONS": "true", "GITHUB_JOB": "runtime-macos14", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_WORKFLOW_REF": REPO + "/.github/workflows/release.yml@refs/heads/main",
            "GITHUB_WORKFLOW_SHA": SHA, "GITHUB_SHA": SHA, "GITHUB_REF": "refs/heads/main",
            "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "2"}
        self.stubs = [patch.dict(os.environ, self.env, clear=True),
                      patch.object(gate, "inputs_hash", return_value="3" * 64),
                      patch.object(gate, "github", side_effect=lambda path: self.api[path])]
        original_open = tarfile.open
        self.stubs.append(patch.object(gate.tarfile, "open", side_effect=lambda *_:
                                       original_open(fileobj=io.BytesIO(self.data), mode="r:gz")))
        for stub in self.stubs:
            stub.start()
            self.addCleanup(stub.stop)
        self.summary = gate.expected_summary(self.args, self.now.isoformat(), "14.8.9", "23J631")
        self.line = gate.comment(self.args, self.summary, "4" * 64)
        user = {"type": "User", "id": 25175104, "login": "Alexsvensson99"}
        self.rule = {"type": "required_reviewers", "reviewers": [{"type": "User", "reviewer": user}]}
        self.review = {"state": "approved", "comment": self.line, "user": dict(user),
                       "environments": [{"name": "sonoma-runtime", "id": 17}]}
        self.job = {"name": "package", "id": 99, "run_id": 123, "run_attempt": 2,
                    "head_sha": SHA, "status": "completed",
                    "conclusion": "success", "completed_at": self.stamp(-30)}
        self.api = {
            "environments/sonoma-runtime": {
                "id": 17, "name": "sonoma-runtime", "protection_rules": [self.rule], "can_admins_bypass": False,
                "deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True}},
            "environments/sonoma-runtime/deployment-branch-policies?per_page=100": {
                "total_count": 1, "branch_policies": [{"id": 31, "name": "main", "type": "branch"}]},
            "actions/runs/123/approvals": [self.review],
            "actions/runs/123/attempts/2/jobs?per_page=100": {"total_count": 1, "jobs": [self.job]}}

    def stamp(self, seconds):
        return (self.now + timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%SZ")

    def refuse(self):
        with self.assertRaises((gate.Error, ValueError, KeyError)):
            gate.verify(self.args)
        self.args.output_dir.mkdir.assert_not_called()

    def test_protected_review_recreates_complete_summary(self):
        self.assertLessEqual(len(self.line), 1000)
        gate.verify(self.args)
        self.args.output_dir.mkdir.assert_called_once_with(parents=True, exist_ok=False)
        writes = self.args.output_dir.__truediv__.return_value.write_bytes.call_args_list
        self.assertEqual(writes[0].args[0], gate.encoded(self.summary))
        provenance = json.loads(writes[1].args[0])
        self.assertEqual(provenance["review"], json.loads(self.line))
        self.assertEqual(provenance["reviewerID"], 25175104)

    def test_changed_receipt_or_unexpected_fields(self):
        original = json.loads(self.line)
        for key, value in dict(repository=798, run=1, attempt=1, commit="b"*40, version="1.2.0-rc.2",
                               archive="0"*64, binary="0"*64, inputs="0"*64, arch="x86_64", result="ad-hoc",
                               macos="15.0", build="24A123", summary="0"*64, structure="absent", schema="other", bypass=True).items():
            with self.subTest(field=key):
                self.review["comment"] = json.dumps({**original, key: value}, sort_keys=True, separators=(",", ":"))
                self.refuse()
        for line in ("", "{}", self.line + "\n", '{"run":123,' + self.line[1:], "x" * 1001):
            with self.subTest(malformed=line[:12]):
                self.review["comment"] = line
                self.refuse()

    def test_exact_product_and_structural_report_are_required(self):
        checks = [{"name": name, "passed": True} for name in (
            "project_parses", "package_https://github.com/SDWebImage/SDWebImage",
            "product_SDWebImage_PkgLiftMixedFixture", "cocoapods_removed", "pod_removed_SDWebImage")]
        raw = gate.encoded({"passed": True, "checks": checks})
        self.assertEqual(gate.checked_structure(raw), hashlib.sha256(raw).hexdigest())
        for invalid in ([], [checks[2]], checks[:-1], checks + [checks[2]], checks[:-1] + [checks[0]],
                        checks[:-1] + [dict(checks[-1], passed=False)], [dict(checks[0], passed=1)] + checks[1:],
                        checks[:2] + [dict(checks[2], name="product_SDWebImage_WrongTarget")] + checks[3:],
                        checks[:1] + [dict(checks[1], name="package_https://github.com/other/SDWebImage")] + checks[2:]):
            with self.subTest(checks=invalid), self.assertRaises(gate.Error):
                gate.checked_structure(gate.encoded({"passed": True, "checks": invalid}))
        with self.assertRaises(gate.Error):
            gate.checked_structure(gate.encoded({"passed": False, "checks": checks}))

    def test_sonoma_environment_requires_disabled_admin_bypass_and_custom_branch_rules(self):
        env = self.api["environments/sonoma-runtime"]
        for changes in ({"can_admins_bypass": True}, {"can_admins_bypass": 0},
                        {"deployment_branch_policy": None},
                        {"deployment_branch_policy": {"protected_branches": True, "custom_branch_policies": True}},
                        {"deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": False}}):
            with self.subTest(changes=changes), patch.dict(env, changes):
                self.refuse()
        del env["can_admins_bypass"]
        self.refuse()

    def test_only_the_literal_main_branch_can_deploy_to_sonoma(self):
        listing = self.api["environments/sonoma-runtime/deployment-branch-policies?per_page=100"]
        main = listing["branch_policies"][0]
        for count, rules in ((0, []), (2, [main]), (True, [main]), (1, [main, main]),
                             (2, [main, dict(main, name="other")]), (1, [dict(main, name="main*")]),
                             (1, [dict(main, type="tag")]), (1, [{"name": "main"}])):
            with self.subTest(count=count, rules=rules), patch.dict(listing, total_count=count, branch_policies=rules):
                self.refuse()

    def test_forged_local_result_cannot_be_encoded(self):
        for patch_values in ({"status": "failed"}, {"commands": {}}, {"signaturePassed": False},
                             {"dryRunUnchanged": False}, {"consumerBuildTested": True}, {"quarantinePresent": 1},
                             {"metadataOnly": True}, {"host": dict(self.summary["host"], cpu="x86_64")}):
            with self.subTest(keys=patch_values.keys()), self.assertRaises(gate.Error):
                gate.comment(self.args, {**self.summary, **patch_values}, "4" * 64)
        del self.summary["commands"]["developerIDApplication"]
        with self.assertRaises(gate.Error):
            gate.comment(self.args, self.summary, "4" * 64)

    def test_cannot_relabel_ad_hoc_candidate_as_stable(self):
        self.args.version = "1.1.0-rc.2"
        self.refuse()
        gate.github.assert_not_called()

    def test_bytes_checked_independently_of_receipt(self):
        self.data += b"x"
        self.refuse()
        self.data = self.data[:-1]
        self.args.binary_sha256 = "0" * 64
        self.refuse()
        gate.github.assert_not_called()

    def test_rejects_missing_bypassed_other_reviewer_and_ambiguous(self):
        key = "actions/runs/123/approvals"
        for reviews in ([], [self.review, self.review], [dict(self.review, state="rejected")],
                        [dict(self.review, state="bypassed")], [dict(self.review, user=dict(self.review["user"], id=5))],
                        [dict(self.review, environments=[{"name": "sonoma-runtime", "id": 18}])],
                        [dict(self.review, environments=[{"name": "other", "id": 17}])]):
            with self.subTest(count=len(reviews)):
                self.api[key] = reviews
                self.refuse()
        self.api[key] = [self.review]
        self.rule["reviewers"] = []
        self.refuse()

    def test_fork_wrong_workflow_event_ref_or_attempt(self):
        for key in self.env:
            with self.subTest(variable=key), patch.dict(os.environ, {key: "unexpected"}):
                self.refuse()
        gate.github.assert_not_called()

    def test_refuses_previous_package_attempt_even_at_same_run_and_commit(self):
        self.job["run_attempt"] = 1
        self.refuse()

    def test_refuses_unattributed_package_attempt(self):
        del self.job["run_attempt"]
        self.refuse()

    def test_inactive_or_wrong_package(self):
        for changes in ({"status": "pending"}, {"conclusion": "failure"}, {"name": "other"},
                        {"run_id": 122}, {"head_sha": "b" * 40}, {"completed_at": self.stamp(-5500)}):
            with self.subTest(change=changes), patch.dict(self.job, changes):
                self.refuse()

    def test_times_rejected_even_with_matching_summary_digest(self):
        for seconds in (-60, 3600):
            summary = dict(self.summary, recordedAt=(self.now + timedelta(seconds=seconds)).isoformat())
            self.review["comment"] = gate.comment(self.args, summary, "4" * 64)
            self.refuse()

    def test_missing_context_fails_at_cli_entry_without_reading_local_receipts(self):
        argv = ["sonoma-evidence.py", "verify", "--archive", "unused", "--output-dir", "unused",
                "--archive-sha256", self.args.archive_sha256, "--binary-sha256", self.args.binary_sha256,
                "--version", "1.2.0", "--source-commit", SHA, "--run-id", "123", "--attempt", "2"]
        with patch.dict(os.environ, {}, clear=True), patch.object(sys, "argv", argv), patch("sys.stderr"):
            self.assertEqual(gate.main(), 1)
        gate.github.assert_not_called()


if __name__ == "__main__":
    unittest.main()
