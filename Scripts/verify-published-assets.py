#!/usr/bin/env python3
"""Read back both public release assets without credentials or publication privileges."""

from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

REPOSITORY = "Alexsvensson99/PkgLift"
ARCHIVE = "pkglift-macos-arm64.tar.gz"
CHECKSUM = ARCHIVE + ".sha256"
DOWNLOAD_HOSTS = {"release-assets.githubusercontent.com", "objects.githubusercontent.com"}


class InvalidRelease(Exception):
    pass


def require(condition, message):
    if not condition:
        raise InvalidRelease(message)


class AssetRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        target = urllib.parse.urlsplit(new_url)
        require(
            urllib.parse.urlsplit(request.full_url).netloc == "github.com"
            and target.scheme == "https"
            and target.netloc in DOWNLOAD_HOSTS,
            "Unexpected download redirect",
        )
        return super().redirect_request(request, response, code, message, headers, new_url)


def read_public(url, limit):
    # No GITHUB_TOKEN. Fetch exactly what a public release consumer can download.
    with urllib.request.build_opener(AssetRedirect()).open(url, timeout=30) as response:
        require(
            response.status == 200 and not response.headers.get("Link"),
            "Incomplete public response",
        )
        raw = response.read(limit + 1)
        require(len(raw) <= limit, "Oversized public response")
        return raw


def verify(env, get=read_public):
    repo, tag, commit = env["GITHUB_REPOSITORY"], env["RELEASE_TAG"], env["TARGET_COMMITISH"]
    require(
        repo == REPOSITORY
        and re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?", tag)
        and re.fullmatch(r"[a-f0-9]{40}", commit)
        and commit == env["GITHUB_SHA"]
        and re.fullmatch(r"[1-9][0-9]*", env["RELEASE_ID"]),
        "Invalid release identity",
    )
    sha = env["ARCHIVE_SHA256"]
    require(
        re.fullmatch(r"[0-9a-f]{64}", sha) and re.fullmatch(r"[1-9][0-9]*", env["ARCHIVE_SIZE"]),
        "Missing staged archive identity",
    )
    sidecar = f"{sha}  {ARCHIVE}\n".encode("ascii")
    expected = {
        ARCHIVE: (int(env["ARCHIVE_SIZE"]), sha),
        CHECKSUM: (len(sidecar), hashlib.sha256(sidecar).hexdigest()),
    }
    api = f"https://api.github.com/repos/{repo}"
    public = f"https://github.com/{repo}/releases"

    def snapshot():
        ref = json.loads(get(f"{api}/git/ref/tags/{tag}", 65536))
        require(
            ref["ref"] == "refs/tags/" + tag
            and ref["object"]["type"] == "commit"
            and ref["object"]["sha"] == commit,
            "Published tag changed",
        )
        release = json.loads(get(f"{api}/releases/tags/{tag}", 2_000_000))
        require(
            type(release["id"]) is int
            and str(release["id"]) == env["RELEASE_ID"]
            and release["draft"] is False
            and release["prerelease"] is ("-" in tag)
            and release["tag_name"] == tag
            and release["html_url"] == f"{public}/tag/{tag}",
            "Unexpected public release identity",
        )
        assets = release["assets"]
        require(
            type(assets) is list
            and len(assets) == 2
            and {a["name"] for a in assets} == set(expected),
            "Unexpected published assets",
        )
        ids = {}
        for asset in assets:
            name = asset["name"]
            size, digest = expected[name]
            require(
                type(asset["id"]) is int
                and asset["id"] > 0
                and asset["id"] not in ids.values()
                and asset["state"] == "uploaded"
                and type(asset["size"]) is int
                and asset["size"] == size
                and asset["digest"] == "sha256:" + digest
                and asset["browser_download_url"] == f"{public}/download/{tag}/{name}",
                "Published asset metadata mismatch for " + name,
            )
            ids[name] = asset["id"]
        return ids

    original = snapshot()
    for name, (size, digest) in expected.items():
        data = get(f"{public}/download/{tag}/{name}", size)
        require(
            len(data) == size and hashlib.sha256(data).hexdigest() == digest,
            "Downloaded asset differs from staged input for " + name,
        )
    require(snapshot() == original, "Published assets changed during readback")
    return (
        f"### Verified public release [{tag}]({public}/tag/{tag})\n\n"
        f"- Commit {commit}\n- Release ID {env['RELEASE_ID']}\n"
        + "".join(
            f"- {name} (asset {original[name]}) SHA-256 {digest}\n"
            for name, (_, digest) in expected.items()
        )
    )


def main():
    try:
        summary = verify(os.environ)
        with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a", encoding="utf-8") as output:
            output.write(summary)
    except InvalidRelease as exc:
        print(str(exc), file=sys.stderr)
        return 1
    except (OSError, KeyError, ValueError, TypeError, RuntimeError):
        print("Public release response is unavailable or malformed.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
