"""Use disposable, unsigned files to test the handoff from a successful distribution."""

import hashlib
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "Scripts" / "verify-distribution-input.py"
spec = importlib.util.spec_from_file_location("distribution_input", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
gate = module.sonoma


def sha(data):
    return hashlib.sha256(data).hexdigest()


class DistributionInputTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.inbox = self.root / "downloaded"
        self.inbox.mkdir()
        self.release = self.root / "release"
        binary = b"test-only fixture"
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
            for name, data in (
                ("pkglift", binary),
                ("PkgLift_PkgLiftRegistry.bundle/data", b"fixture"),
            ):
                item = tarfile.TarInfo(name)
                item.size = len(data)
                archive.addfile(item, io.BytesIO(data))
        self.package = {module.ARCHIVE: buffer.getvalue()}
        self.sha = sha(buffer.getvalue())
        self.package[module.CHECKSUM] = f"{self.sha}  {module.ARCHIVE}\n".encode()
        self.args = SimpleNamespace(
            source_commit="a" * 40,
            version="1.1.0",
            run_id=112,
            attempt=2,
            required_macos_major=14,
            archive_sha256=self.sha,
            binary_sha256=sha(binary),
        )
        self.env = dict(
            RELEASE_RUN_ID="112", RELEASE_ATTEMPT="2", VERSION="1.1.0", GITHUB_SHA="a" * 40
        )
        self.write_package()
        self.write_evidence()

    def write_zip(self, filename, files):
        path = self.inbox / filename
        with zipfile.ZipFile(path, "w") as archive:
            for name, data in files.items():
                archive.writestr(name, data)
        return sha(path.read_bytes())

    def write_package(self):
        self.env["PACKAGE_SHA256"] = self.write_zip("distribution.zip", self.package)

    def write_evidence(self, omit=None, **changes):
        summary = gate.expected_summary(self.args, "2026-12-20T01:00:00+00:00", "14.8.9", "23J631")
        review = json.loads(gate.comment(self.args, summary, "4" * 64))
        provenance = dict(
            workflow=gate.WORKFLOW,
            reviewerID=gate.OWNER_ID,
            environment=gate.ENVIRONMENT,
            environmentID=17,
            packageJobID=99,
            packagedAt="2026-12-20T00:58:00Z",
            verifiedAt="2026-12-20T01:01:00+00:00",
            review=review,
        )
        provenance.update(changes)
        if omit:
            del provenance[omit]
        files = {"summary.json": gate.encoded(summary), "provenance.json": gate.encoded(provenance)}
        self.env["EVIDENCE_SHA256"] = self.write_zip("evidence.zip", files)

    def test_entry_point_emits_verified_archive_identity(self):
        output = self.root / "outputs"
        result = subprocess.run(
            [sys.executable, "-I", "-B", str(SCRIPT)],
            cwd=self.root,
            env=dict(self.env, GITHUB_OUTPUT=str(output)),
            text=True,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            output.read_text(),
            f"archive_sha256={self.sha}\narchive_size={len(self.package[module.ARCHIVE])}\n",
        )
        self.assertEqual({p.name: p.read_bytes() for p in self.release.iterdir()}, self.package)

    def test_checks_both_zip_digests_and_the_attempt(self):
        for key, bad in (
            ("PACKAGE_SHA256", "0" * 64),
            ("EVIDENCE_SHA256", "0" * 64),
            ("RELEASE_ATTEMPT", "1"),
            ("RELEASE_RUN_ID", "321"),
            ("VERSION", "1.0.1"),
            ("GITHUB_SHA", "b" * 40),
        ):
            with (
                self.subTest(key=key),
                patch.dict(self.env, {key: bad}),
                self.assertRaises(gate.Error),
            ):
                module.stage(self.env, self.inbox, self.release)
            self.assertFalse(self.release.exists())

    def test_refuses_unexpected_provenance(self):
        for changes in (dict(workflow="other"), dict(reviewerID=1), dict(environment="other")):
            self.write_evidence(**changes)
            with self.assertRaises(gate.Error):
                module.stage(self.env, self.inbox, self.release)
            self.assertFalse(self.release.exists())

    def test_requires_complete_provenance_and_original_observation_window(self):
        for field in ("environmentID", "packageJobID", "packagedAt", "verifiedAt"):
            self.write_evidence(omit=field)
            with self.subTest(omit=field), self.assertRaises(KeyError):
                module.stage(self.env, self.inbox, self.release)
            self.assertFalse(self.release.exists())
        for changes in (
            dict(environmentID=True),
            dict(packageJobID=0),
            dict(extra=True),
            dict(packagedAt="2026-12-20T01:00:01Z"),
            dict(verifiedAt="2026-12-20T00:59:59+00:00"),
            dict(verifiedAt="2026-12-20T02:28:01+00:00"),
            dict(verifiedAt="2026-12-20T02:01:00+01:00"),
        ):
            self.write_evidence(**changes)
            with self.subTest(changes=changes), self.assertRaises(gate.Error):
                module.stage(self.env, self.inbox, self.release)
            self.assertFalse(self.release.exists())

    def test_refuses_noncanonical_sidecar_and_extra_entries(self):
        for changes in (
            {module.CHECKSUM: self.package[module.CHECKSUM] + b"\n"},
            {module.CHECKSUM: f"{self.sha}  other\n".encode()},
            {"other": b"unexpected"},
            {"subdir/" + module.ARCHIVE: b"duplicate"},
        ):
            with self.subTest(keys=list(changes)), patch.dict(self.package, changes):
                self.write_package()
                with self.assertRaises(gate.Error):
                    module.stage(self.env, self.inbox, self.release)
            self.assertFalse(self.release.exists())

    def test_replacement_with_matching_checksum_does_not_match_sonoma(self):
        self.package[module.ARCHIVE] += b"changed"
        digest = sha(self.package[module.ARCHIVE])
        self.package[module.CHECKSUM] = f"{digest}  {module.ARCHIVE}\n".encode()
        self.write_package()
        with self.assertRaises(gate.Error):
            module.stage(self.env, self.inbox, self.release)
        self.assertFalse(self.release.exists())

    def test_binary_must_match_the_receipt(self):
        self.args.binary_sha256 = "0" * 64
        self.write_evidence()
        with self.assertRaisesRegex(gate.Error, "Binary SHA-256"):
            module.stage(self.env, self.inbox, self.release)
        self.assertFalse((self.release / module.CHECKSUM).exists())


if __name__ == "__main__":
    unittest.main()
