#!/usr/bin/env python3
"""Observe an exact release on Sonoma or verify its protected GitHub review."""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import urllib.request

sys.dont_write_bytecode = True
SCRIPT = Path(__file__).resolve()
CHECK = SCRIPT.with_name("verify-candidate-runtime.py")
FIXTURE = SCRIPT.parents[1] / "Fixtures/MixedLanguageSDWebImage"
SPEC = importlib.util.spec_from_file_location("candidate_runtime", CHECK)
runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime)
shared = runtime.shared
require = runtime.require
Error = runtime.VerificationError
REPO = "Alexsvensson99/PkgLift"
REPO_ID = 1331273590
OWNER_ID = 25175104
ENVIRONMENT = "sonoma-runtime"
WORKFLOW = f"{REPO}/.github/workflows/release.yml@refs/heads/main"
COMMANDS = (
    "macOSBuildVersion setQuarantine readQuarantine codesignVerify developerIDApplication "
    "version registryValidate gitInit gitAdd gitBaseline analyze plan gitClean dryRun apply structuralVerify"
).split()


def encoded(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def inputs_hash():
    files = shared.fixture_hashes(FIXTURE)
    scripts = (SCRIPT, CHECK, CHECK.with_name("verify-runtime-environment.py"))
    for script in scripts:
        require(not script.is_symlink(), "Unexpected script link")
        files["Scripts/" + script.name] = shared.sha256_file(script)
    return hashlib.sha256(encoded(files)).hexdigest()


def identity(args):
    runtime.validate_identity(args)
    require(args.required_macos_major == 14 and args.run_id > 0 and args.attempt > 0,
            "Expected Sonoma and positive run and attempt IDs")
    return dict(schema="pkglift-sonoma-v1", repository=REPO_ID, run=args.run_id, attempt=args.attempt,
                commit=args.source_commit, version=args.version, archive=args.archive_sha256,
                binary=args.binary_sha256, inputs=inputs_hash(), arch="arm64", result="Developer ID Application passed")


def expected_summary(args, at, macos, build):
    """Losslessly reconstruct a passed summary from its variable fields, including all command results."""
    require(re.fullmatch(r"14\.[0-9]{1,2}(?:\.[0-9]{1,2})?", macos)
            and re.fullmatch(r"23[A-Z][0-9]{1,5}[a-z]?", build), "Expected a Sonoma version and build")
    require(re.fullmatch(r"[0-9T:.-]{19,26}\+00:00", at)
            and datetime.fromisoformat(at).isoformat() == at, "Invalid observation time")
    return {
        "schemaVersion": 1, "recordedAt": at, "status": "passed", "metadataOnly": False,
        "acceptanceScope": "signed-core-runtime-structural-apply", "consumerBuildTested": False,
        "sourceCommit": args.source_commit, "version": args.version,
        "expectedArchiveSHA256": args.archive_sha256, "expectedBinarySHA256": args.binary_sha256,
        "archiveSHA256": args.archive_sha256, "binarySHA256": args.binary_sha256,
        "host": {"system": "Darwin", "macOSVersion": macos, "macOSBuild": build, "cpu": "arm64",
                 "requiredMacOSMajor": 14, "qualifiesRequiredHost": True},
        "runner": {"imageOS": "unknown", "imageVersion": "unknown"},
        "commands": {name: {"status": "passed", "exitCode": 0} for name in COMMANDS},
        "quarantinePresent": True, "signaturePassed": True, "repositoryFixtureUnchanged": True,
        "dryRunUnchanged": True, "changedProjectFiles": ["PkgLiftMixedFixture.xcodeproj/project.pbxproj", "Podfile"],
    }


def checked_structure(raw):
    runtime.validate_structure(json.loads(raw))
    return hashlib.sha256(raw).hexdigest()


def comment(args, summary, structure):
    require(re.fullmatch("[0-9a-f]{64}", structure), "Invalid structural report digest")
    host = summary["host"]
    at, os_version, build = summary["recordedAt"], host["macOSVersion"], host["macOSBuild"]
    expected = expected_summary(args, at, os_version, build)
    require(encoded(summary) == encoded(expected), "Runtime result differs from strict Sonoma contract")
    record = dict(identity(args), at=at, macos=os_version, build=build, structure=structure,
                  summary=hashlib.sha256(encoded(summary)).hexdigest())
    line = json.dumps(record, separators=(",", ":"), sort_keys=True)
    require(len(line) <= 1000, "Unexpected review size")
    return line


def observe(args):
    """Only the guest runs the CLI. This mode never reads an Actions token or approves anything."""
    require("GITHUB_TOKEN" not in os.environ and "GH_TOKEN" not in os.environ, "Use a clean offline guest")
    before = identity(args)
    subprocess.run([
        sys.executable, "-I", "-B", str(CHECK), "--archive", str(args.archive),
        "--archive-sha256", args.archive_sha256, "--binary-sha256", args.binary_sha256,
        "--source-commit", args.source_commit, "--version", args.version, "--required-macos-major", "14",
        "--fixture", str(FIXTURE), "--output-dir", str(args.output_dir)
    ], check=True, stdout=subprocess.DEVNULL, timeout=900)
    raw = (args.output_dir / "summary.json").read_bytes()
    summary = json.loads(raw)
    require(identity(args) == before and encoded(summary) == raw, "Inputs or report changed")
    structure = checked_structure((args.output_dir / "structural-verification.json").read_bytes())
    line = comment(args, summary, structure)
    with (args.output_dir / "review.txt").open("x", encoding="ascii") as review:
        review.write(line + "\n")
    print("Inspect summary.json and structural-verification.json before reviewing the deployment.")


def check_artifact(args):
    """Re-read the same-run archive on the hosted verifier without executing any packaged code."""
    require(args.archive.is_file() and not args.archive.is_symlink()
            and shared.sha256_file(args.archive) == args.archive_sha256, "Archive SHA-256 mismatch")
    with tarfile.open(args.archive, "r:gz") as archive:
        shared.validate_archive(archive)
        with archive.extractfile("pkglift") as binary:
            require(hashlib.sha256(binary.read()).hexdigest() == args.binary_sha256, "Binary SHA-256 mismatch")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise Error("Unexpected API redirect")


def github(path):
    token = os.environ["GITHUB_TOKEN"]
    require(token, "Missing read-only workflow token")
    request = urllib.request.Request(f"https://api.github.com/repos/{REPO}/{path}", headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    with urllib.request.build_opener(NoRedirect()).open(request, timeout=20) as response:
        data = response.read(2_000_001)
        require(response.status == 200 and len(data) <= 2_000_000 and not response.headers.get("Link"),
                "Incomplete GitHub API response")
        return json.loads(data)


def context(args):
    expected = {
        "GITHUB_ACTIONS": "true", "GITHUB_SERVER_URL": "https://github.com",
        "GITHUB_REPOSITORY": REPO, "GITHUB_REPOSITORY_ID": str(REPO_ID),
        "GITHUB_REPOSITORY_OWNER_ID": str(OWNER_ID), "GITHUB_EVENT_NAME": "workflow_dispatch",
        "GITHUB_WORKFLOW_REF": WORKFLOW, "GITHUB_WORKFLOW_SHA": args.source_commit,
        "GITHUB_REF": "refs/heads/main", "GITHUB_SHA": args.source_commit,
        "GITHUB_RUN_ID": str(args.run_id), "GITHUB_RUN_ATTEMPT": str(args.attempt),
        "GITHUB_JOB": "runtime-macos14",
    }
    require(all(os.environ.get(k) == v for k, v in expected.items()), "Unexpected release workflow context")


def owner(user):
    return (user.get("type") == "User" and user.get("id") == OWNER_ID
            and user.get("login") == REPO.split("/")[0])


def review_for_run(args):
    # Query the live protection rule and the actual GitHub review, never a local JSON substitute.
    env = github("environments/" + ENVIRONMENT)
    rules = [p for p in env["protection_rules"] if p["type"] == "required_reviewers"]
    require(env["name"] == ENVIRONMENT and type(env["id"]) is int and env["id"] > 0
            and len(rules) == 1 and len(rules[0]["reviewers"]) == 1
            and rules[0]["reviewers"][0]["type"] == "User"
            and owner(rules[0]["reviewers"][0]["reviewer"]), "Missing protected owner review rule")
    policy = env.get("deployment_branch_policy")
    require(env.get("can_admins_bypass") is False and isinstance(policy, dict)
            and policy.get("protected_branches") is False and policy.get("custom_branch_policies") is True,
            "Sonoma requires disabled admin bypass and explicit deployment branch rules")
    listing = github(f"environments/{ENVIRONMENT}/deployment-branch-policies?per_page=100")
    branches = listing.get("branch_policies")
    require(type(listing.get("total_count")) is int and listing["total_count"] == 1
            and isinstance(branches, list) and len(branches) == 1 and isinstance(branches[0], dict)
            and branches[0].get("type") == "branch" and branches[0].get("name") == "main",
            "Only the main branch may deploy to Sonoma")
    run = f"actions/runs/{args.run_id}"
    reviews = [r for r in github(run + "/approvals")
               if any(e["name"] == ENVIRONMENT for e in r["environments"])]
    require(len(reviews) == 1, "Missing or ambiguous Sonoma review")
    review = reviews[0]
    require(review["state"] == "approved" and owner(review["user"])
            and len(review["environments"]) == 1 and review["environments"][0]["id"] == env["id"],
            "Untrusted reviewer or environment")
    line = review["comment"]
    require(type(line) is str and 0 < len(line) <= 1000, "Missing or oversized review comment")
    jobs = github(run + f"/attempts/{args.attempt}/jobs?per_page=100")
    packages = [j for j in jobs["jobs"] if j["name"] == "package"]
    require(len(jobs["jobs"]) == jobs["total_count"] and len(packages) == 1,
            "Missing or ambiguous package job for this attempt")
    package = packages[0]
    require(type(package.get("run_attempt")) is int and package["run_attempt"] == args.attempt
            and package["run_id"] == args.run_id and package["head_sha"] == args.source_commit
            and package["status"] == "completed" and package["conclusion"] == "success",
            "Package provenance mismatch")
    return line, env["id"], package


def provenance(review, environment_id, job_id, completed, verified):
    """Use the same receipt contract during verification and later artifact reuse."""
    require(all(type(value) is int and value > 0 for value in (environment_id, job_id)),
            "Invalid environment or package job ID")
    packaged = datetime.strptime(completed, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    end = datetime.fromisoformat(verified)
    require(packaged.strftime("%Y-%m-%dT%H:%M:%SZ") == completed
            and verified.endswith("+00:00") and end.isoformat() == verified
            and packaged <= datetime.fromisoformat(review["at"]) <= end <= packaged + timedelta(minutes=90),
            "Observation predates packaging, is in the future or is stale")
    return {"workflow": WORKFLOW, "environment": ENVIRONMENT, "environmentID": environment_id,
            "reviewerID": OWNER_ID, "review": review, "packageJobID": job_id,
            "packagedAt": completed, "verifiedAt": verified}


def verify(args):
    context(args)
    identity(args)
    check_artifact(args)
    line, env_id, package = review_for_run(args)
    received = json.loads(line)
    summary = expected_summary(args, received["at"], received["macos"], received["build"])
    require(line == comment(args, summary, received["structure"]),
            "Review does not bind the exact package and successful runtime")
    receipt = provenance(received, env_id, package["id"], package["completed_at"], datetime.now(timezone.utc).isoformat())
    args.output_dir.mkdir(parents=True, exist_ok=False)
    (args.output_dir / "summary.json").write_bytes(encoded(summary))
    (args.output_dir / "provenance.json").write_bytes(encoded(receipt))
    print("Verified the owner's protected Sonoma review and both package hashes.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("operation", choices=("observe", "verify"))
    for field in ("archive", "output-dir"):
        parser.add_argument("--" + field, type=Path, required=True)
    for field in ("archive-sha256", "binary-sha256", "source-commit", "version"):
        parser.add_argument("--" + field, required=True)
    for field in ("run-id", "attempt"):
        parser.add_argument("--" + field, type=int, required=True)
    parser.set_defaults(required_macos_major=14)
    args = parser.parse_args()
    try:
        if args.operation == "observe":
            observe(args)
        else:
            verify(args)
    except (Error, KeyError, TypeError, AttributeError, OSError, ValueError, subprocess.SubprocessError,
            tarfile.TarError) as exc:
        print(str(exc) if isinstance(exc, Error) else "Sonoma evidence unavailable or malformed.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
