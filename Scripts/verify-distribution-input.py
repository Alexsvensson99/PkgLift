#!/usr/bin/env python3
"""Validate the selected package and Sonoma evidence before staging any public files."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
from types import SimpleNamespace
import zipfile

spec = importlib.util.spec_from_file_location(
    "sonoma", Path(__file__).with_name("sonoma-evidence.py")
)
sonoma = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sonoma)
require = sonoma.require
ARCHIVE = "pkglift-macos-arm64.tar.gz"
CHECKSUM = ARCHIVE + ".sha256"


def read_zip(path, digest, limits):
    require(
        path.is_file() and not path.is_symlink() and sonoma.shared.sha256_file(path) == digest,
        "Selected ZIP digest mismatch",
    )
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        require(
            len(entries) == len(limits) and set(archive.namelist()) == set(limits),
            "Expected exactly the selected artifact files",
        )
        files = {}
        for entry in entries:
            kind = stat.S_IFMT(entry.external_attr >> 16)
            require(
                kind in (0, stat.S_IFREG)
                and entry.orig_filename == entry.filename
                and 0 < entry.file_size <= limits[entry.filename],
                "Unexpected artifact file",
            )
            files[entry.filename] = archive.read(entry)
        return files


def stage(env, downloaded, release):
    package = read_zip(
        downloaded / "distribution.zip",
        env["PACKAGE_SHA256"],
        {ARCHIVE: sonoma.shared.MAX_ARCHIVE_BYTES, CHECKSUM: 256},
    )
    evidence = read_zip(
        downloaded / "evidence.zip",
        env["EVIDENCE_SHA256"],
        {"summary.json": 65536, "provenance.json": 65536},
    )
    sha = hashlib.sha256(package[ARCHIVE]).hexdigest()
    require(
        package[CHECKSUM] == f"{sha}  {ARCHIVE}\n".encode("ascii"), "Invalid archive checksum file"
    )
    summary = json.loads(evidence["summary.json"])
    provenance = json.loads(evidence["provenance.json"])
    review = provenance["review"]
    args = SimpleNamespace(
        run_id=int(env["RELEASE_RUN_ID"]),
        attempt=int(env["RELEASE_ATTEMPT"]),
        source_commit=env["GITHUB_SHA"],
        version=env["VERSION"],
        required_macos_major=14,
        archive_sha256=sha,
        binary_sha256=summary["binarySHA256"],
        archive=release / ARCHIVE,
    )
    expected = sonoma.comment(args, summary, review["structure"])
    receipt = sonoma.provenance(
        review,
        provenance["environmentID"],
        provenance["packageJobID"],
        provenance["packagedAt"],
        provenance["verifiedAt"],
    )
    require(
        sonoma.encoded(receipt) == evidence["provenance.json"]
        and sonoma.encoded(summary) == evidence["summary.json"]
        and json.dumps(review, separators=(",", ":"), sort_keys=True) == expected,
        "Sonoma review does not match the selected distribution",
    )
    release.mkdir(exist_ok=False)
    args.archive.write_bytes(package[ARCHIVE])
    sonoma.check_artifact(args)
    (release / CHECKSUM).write_bytes(package[CHECKSUM])
    return sha, len(package[ARCHIVE])


if __name__ == "__main__":
    digest, size = stage(os.environ, Path("downloaded"), Path("release"))
    with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
        output.write(f"archive_sha256={digest}\narchive_size={size}\n")
