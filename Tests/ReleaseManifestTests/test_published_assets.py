"""Offline release readback contract tests. Never publish or contact GitHub."""

import hashlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
import urllib.request
from pathlib import Path
from unittest.mock import patch

script = Path(__file__).resolve().parents[2] / "Scripts/verify-published-assets.py"
spec = importlib.util.spec_from_file_location("reader", script)
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class ReadbackTests(unittest.TestCase):
    def setUp(self):
        self.tag = "v1.1.0"
        self.repo = "Alexsvensson99/PkgLift"
        self.sha = "a" * 40
        self.archive = b"fixture for the accepted archive"
        self.checksum = f"{digest(self.archive)}  {reader.ARCHIVE}\n".encode()
        self.env = dict(
            RELEASE_ID="678",
            GITHUB_SHA=self.sha,
            TARGET_COMMITISH=self.sha,
            RELEASE_TAG=self.tag,
            GITHUB_REPOSITORY=self.repo,
            ARCHIVE_SHA256=digest(self.archive),
            ARCHIVE_SIZE=str(len(self.archive)),
        )
        self.ref = dict(ref="refs/tags/v1.1.0", object=dict(type="commit", sha=self.sha))
        self.base = f"https://github.com/{self.repo}/releases"
        self.files = {reader.ARCHIVE: self.archive, reader.CHECKSUM: self.checksum}
        self.release = dict(
            id=678,
            draft=False,
            prerelease=False,
            tag_name=self.tag,
            html_url=f"{self.base}/tag/{self.tag}",
            assets=[
                dict(
                    id=i,
                    name=n,
                    state="uploaded",
                    size=len(v),
                    digest="sha256:" + digest(v),
                    browser_download_url=f"{self.base}/download/{self.tag}/{n}",
                )
                for i, (n, v) in enumerate(self.files.items(), 1)
            ],
        )
        self.urls = []

    def get(self, url, limit):
        self.urls.append(url)
        api = f"https://api.github.com/repos/{self.repo}"
        if url == f"{api}/git/ref/tags/{self.tag}":
            return json.dumps(self.ref).encode()
        if url == f"{api}/releases/tags/{self.tag}":
            return json.dumps(self.release).encode()
        name = url.rsplit("/", 1)[1]
        self.assertEqual(url, f"{self.base}/download/{self.tag}/{name}")
        return self.files[name]

    def test_public_readback(self):
        self.release["assets"].reverse()
        result = reader.verify(self.env, self.get)
        for data in self.files.values():
            self.assertIn(digest(data), result)
        self.assertEqual(len(self.urls), 6)
        self.assertEqual(self.urls[:2], self.urls[-2:])

    def test_each_download_must_match_even_when_metadata_matches(self):
        for name, value in list(self.files.items()):
            for bad in (b"", value[:-1], value + b"x", b"!" + value[1:]):
                with self.subTest(asset=name, size=len(bad)), patch.dict(self.files, {name: bad}):
                    with self.assertRaises(reader.InvalidRelease):
                        reader.verify(self.env, self.get)

    def test_consistent_but_different_pair_fails(self):
        self.files[reader.ARCHIVE] = b"x" * len(self.archive)
        self.files[reader.CHECKSUM] = (
            f"{digest(self.files[reader.ARCHIVE])}  {reader.ARCHIVE}\n".encode()
        )
        for asset in self.release["assets"]:
            asset["digest"] = "sha256:" + digest(self.files[asset["name"]])
        with self.assertRaises(reader.InvalidRelease):
            reader.verify(self.env, self.get)

    def test_rejects_mismatched_release_identity(self):
        for key, bad in [
            ("id", 679),
            ("id", True),
            ("tag_name", "v1.0.1"),
            ("draft", True),
            ("draft", 0),
            ("prerelease", True),
            ("html_url", "https://invalid.example/"),
        ]:
            with (
                self.subTest(key=key),
                patch.dict(self.release, {key: bad}),
                self.assertRaises(reader.InvalidRelease),
            ):
                reader.verify(self.env, self.get)

    def test_rejects_ambiguous_names(self):
        a, b = self.release["assets"]
        for assets in (
            [],
            [a],
            [a, b, a],
            [a, a],
            [b, b],
            [a, b, dict(b, name="third")],
            [a, dict(b, name=".extra")],
        ):
            with (
                self.subTest(assets=assets),
                patch.dict(self.release, assets=assets),
                self.assertRaises(reader.InvalidRelease),
            ):
                reader.verify(self.env, self.get)

    def test_rejects_wrong_metadata(self):
        a, b = self.release["assets"]
        for field, bad in [
            ("id", b["id"]),
            ("id", True),
            ("id", 0),
            ("state", "starter"),
            ("size", True),
            ("size", 0),
            ("size", 1),
            ("digest", "sha256:" + "0" * 64),
            ("digest", None),
            ("browser_download_url", "https://invalid.example/"),
        ]:
            with (
                self.subTest(field=field),
                patch.dict(a, {field: bad}),
                self.assertRaises(reader.InvalidRelease),
            ):
                reader.verify(self.env, self.get)

    def test_ref_must_be_exact_lightweight_tag(self):
        for change in (dict(sha="0" * 40), dict(type="tag")):
            with patch.dict(self.ref["object"], change), self.assertRaises(reader.InvalidRelease):
                reader.verify(self.env, self.get)

    def test_changed_release_after_download(self):
        def replace(url, limit):
            if len(self.urls) == 4:
                self.release["assets"][0]["id"] = 6
            return self.get(url, limit)

        with self.assertRaises(reader.InvalidRelease):
            reader.verify(self.env, replace)

    def test_rejects_foreign_or_incomplete_context_without_requests(self):
        for key, bad in [
            ("GITHUB_REPOSITORY", "fork/PkgLift"),
            ("TARGET_COMMITISH", "b" * 40),
            ("RELEASE_TAG", "../"),
            ("ARCHIVE_SHA256", ""),
            ("ARCHIVE_SIZE", "-1"),
            ("RELEASE_ID", "0"),
        ]:
            with (
                self.subTest(key=key),
                patch.dict(self.env, {key: bad}),
                self.assertRaises(reader.InvalidRelease),
            ):
                reader.verify(self.env, self.get)
        self.assertEqual(self.urls, [])

    def test_rejects_insecure_or_unknown_redirect(self):
        handler = reader.AssetRedirect()
        original = urllib.request.Request(self.release["assets"][0]["browser_download_url"])
        for url in (
            "http://release-assets.githubusercontent.com/asset",
            "https://invalid.example/file",
            "https://release-assets.githubusercontent.com@invalid.example/a",
        ):
            with self.assertRaises(reader.InvalidRelease):
                handler.redirect_request(original, None, 302, "", {}, url)
        dest = "https://release-assets.githubusercontent.com/asset"
        self.assertEqual(handler.redirect_request(original, None, 302, "", {}, dest).full_url, dest)

    def test_cli_mocks_all_public_gets_and_only_writes_a_summary_on_success(self):
        def response(url, timeout):
            result = io.BytesIO(self.get(url, 0))
            result.headers = {}
            result.status = 200
            return result

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(urllib.request, "build_opener") as opener,
        ):
            output = Path(tmp) / "summary"
            opener.return_value.open.side_effect = response
            with patch.dict(
                os.environ, dict(self.env, GITHUB_STEP_SUMMARY=str(output)), clear=True
            ):
                with patch.dict(self.files, {reader.CHECKSUM: b"bad"}), patch("sys.stderr"):
                    self.assertEqual(reader.main(), 1)
                self.assertFalse(output.exists())
                self.assertEqual(reader.main(), 0)
                self.assertIn(digest(self.archive), output.read_text())
                self.assertIn(digest(self.checksum), output.read_text())
                self.assertTrue(
                    all(
                        isinstance(call.args[0], str)
                        for call in opener.return_value.open.call_args_list
                    )
                )


if __name__ == "__main__":
    unittest.main()
