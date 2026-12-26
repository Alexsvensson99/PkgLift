"""Reuse or dispatch one exact-commit distribution; never publish or approve it."""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import time
from typing import NamedTuple
import urllib.request

ACTIVE = {"queued", "waiting", "in_progress", "requested", "pending"}


class DistributionError(RuntimeError):
    pass


class GitHub:
    def __init__(self, repository, token):
        self.root = f"https://api.github.com/repos/{repository}"
        self.headers = {"Authorization": f"Bearer {token}",
                        "Accept": "application/vnd.github+json",
                        "X-GitHub-Api-Version": "2022-11-28"}

    def request(self, path, data=None):
        request = urllib.request.Request(
            self.root + path, headers=self.headers,
            data=None if data is None else json.dumps(data).encode())
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response) if response.status != 204 else None

    def runs(self):
        runs = []
        for page in range(1, 11):
            document = self.request(
                f"/actions/workflows/release.yml/runs?event=workflow_dispatch&branch=main&per_page=100&page={page}")
            batch = document["workflow_runs"]
            runs.extend(batch)
            if len(batch) < 100:
                return runs
        raise DistributionError("Distribution history exceeds bounded search; refusing dispatch")

    def run(self, run_id):
        return self.request(f"/actions/runs/{run_id}")

    def artifacts(self, run_id):
        document = self.request(f"/actions/runs/{run_id}/artifacts?per_page=100")
        if (type(document["total_count"]) is not int or not isinstance(document["artifacts"], list)
                or not 0 <= document["total_count"] <= 100
                or document["total_count"] != len(document["artifacts"])):
            raise DistributionError("Incomplete or oversized artifact listing")
        return document["artifacts"]

    def main_sha(self):
        return self.request("/git/ref/heads/main")["object"]["sha"]

    def dispatch(self):
        self.request("/actions/workflows/release.yml/dispatches", {"ref": "main"})


def matches(run, sha, repository):
    return (run.get("head_sha") == sha and run.get("head_branch") == "main"
            and run.get("event") == "workflow_dispatch"
            and run.get("path") == ".github/workflows/release.yml"
            and run.get("repository", {}).get("full_name", "").lower() == repository.lower()
            and type(run.get("id")) is int and run["id"] > 0
            and type(run.get("run_attempt")) is int and run["run_attempt"] > 0)


class Selection(NamedTuple):
    run_id: int
    attempt: int
    package_id: int
    package_sha256: str
    evidence_id: int
    evidence_sha256: str


def select_artifacts(api, run, sha):
    artifacts = api.artifacts(run["id"])
    packages = [a for a in artifacts if a["name"] == f"pkglift-macos-arm64-{sha}"]
    if len(packages) > 1:
        raise DistributionError("Ambiguous distribution artifacts")
    if not packages or packages[0].get("expired") is True:
        return None
    expected = f"pkglift-release-runtime-macos14-{sha}-attempt-{run['run_attempt']}"
    receipts = [a for a in artifacts if a["name"] == expected]
    if len(receipts) != 1:
        raise DistributionError("Missing or ambiguous Sonoma evidence for selected attempt")
    package, receipt = packages[0], receipts[0]
    for artifact, label in ((package, "distribution"), (receipt, "Sonoma evidence")):
        if (artifact.get("expired") is not False
                or type(artifact.get("id")) is not int or artifact["id"] <= 0
                or type(artifact.get("size_in_bytes")) is not int or artifact["size_in_bytes"] <= 0
                or not re.fullmatch(r"sha256:[0-9a-f]{64}", artifact.get("digest") or "")):
            raise DistributionError(f"Invalid or expired {label} artifact")
    if package["id"] == receipt["id"]:
        raise DistributionError("Distribution and Sonoma evidence must be distinct")
    return Selection(run["id"], run["run_attempt"], package["id"], package["digest"][7:],
                     receipt["id"], receipt["digest"][7:])


def ensure_distribution(api, sha, repository, *, clock=time.monotonic,
                        sleep=time.sleep, timeout=9000):
    deadline = clock() + timeout
    runs = api.runs()
    baseline = {r["id"] for r in runs}
    candidates = sorted((r for r in runs if matches(r, sha, repository)),
                        key=lambda r: r["id"], reverse=True)
    selected = None
    original = None
    # An in-flight validation takes precedence over a historic success.
    active = [r for r in candidates if r.get("status") in ACTIVE]
    if active:
        selected = active[0]
    else:
        for run in candidates:
            if run.get("status") == "completed" and run.get("conclusion") == "success":
                original = select_artifacts(api, run, sha)
                if original is not None:
                    selected = run
                    break
    if selected is None:
        if api.main_sha() != sha:
            raise DistributionError("Main moved; refusing to dispatch another commit")
        api.dispatch()  # Never automatically retry an uncertain POST.
    previous = None
    while clock() < deadline:
        if selected is None:
            fresh = [r for r in api.runs() if r["id"] not in baseline
                     and matches(r, sha, repository)]
            if len(fresh) > 1:
                raise DistributionError("Multiple new distribution runs; refusing ambiguous selection")
            if fresh:
                selected = fresh[0]
        if selected is not None:
            run = api.run(selected["id"])
            if (run.get("id") != selected["id"]
                    or run.get("run_attempt") != selected["run_attempt"]
                    or not matches(run, sha, repository)):
                raise DistributionError("Selected distribution identity changed")
            state = (run.get("status"), run.get("conclusion"))
            if state != previous:
                print(f"Distribution workflow {run['id']}: {state}", flush=True)
                previous = state
            if run.get("status") == "completed":
                if run.get("conclusion") != "success":
                    raise DistributionError("Selected distribution did not succeed")
                result = select_artifacts(api, run, sha)
                if result is None:
                    raise DistributionError("Successful distribution has no live expected artifact")
                if original is not None and original != result:
                    raise DistributionError("Selected artifacts changed")
                return result
            if run.get("status") not in ACTIVE:
                raise DistributionError("Unknown distribution status")
        sleep(15)
    raise DistributionError("Timed out waiting for signed distribution validation")


def main():
    repository = os.environ["GITHUB_REPOSITORY"]
    sha = os.environ["GITHUB_SHA"]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
        raise DistributionError("Invalid repository")
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise DistributionError("Invalid commit")
    result = ensure_distribution(GitHub(repository, os.environ["GITHUB_TOKEN"]), sha, repository)
    url = f"https://github.com/{repository}/actions/runs/{result.run_id}"
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
        for key, value in result._asdict().items():
            output.write(f"{key}={value}\n")
        output.write(f"run_url={url}\n")
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
        summary.write(f"\n### Signed distribution validation\n\n- Workflow run: {url}\n- Conclusion: `success`\n")


if __name__ == "__main__":
    main()
