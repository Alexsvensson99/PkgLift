# Offline Sonoma acceptance

A trusted operator tests the exact signed archive on macOS 14 arm64. The hosted
job verifies the operator's authenticated GitHub deployment review. Ubuntu
only verifies evidence. The signing and full macOS 15 consumer jobs stay separate.
[GitHub retired its macOS 14 images](https://github.com/actions/runner-images/issues/13518).

## Before activation

Review the patch and configure a separate protected environment named
`sonoma-runtime` in the official public repository. Restrict deployments to
`main`, disable administrator bypass, set the owner (GitHub user ID `25175104`)
as its only required reviewer and give it no secrets. If a self-review
restriction blocks the owner, stop and arrange a separately reviewed release
operator policy. Keep the existing signing and production protections.
Do not register a runner. An absent rule, other reviewer, bypass or empty
comment fails verification. GitHub settings and live review delivery must be
rehearsed separately before relying on this change.

## Physical consumer acceptance for 1.1.0

For this release, use a physical Apple Silicon Mac running Sonoma for the
offline observation below. Also qualify a consumer build on physical
Sonoma before owner approval. A guest rehearsal, hosted macOS 15 build or
green Ubuntu verifier cannot satisfy that separate requirement. The
runtime receipt explicitly records `consumerBuildTested: false`.

Use a separate, clean consumer workspace and an approved compatible Xcode
and CocoaPods toolchain. Keep the offline runtime environment isolated.
From the reviewed checkout at M, verify the extracted executable and its
adjacent registry bundle against the package hashes, retain quarantine and
use only that executable. Set `SIGNED_BIN` to its absolute path and
`OUTPUT` to a new absolute directory outside the checkout with an existing
parent. Run the disposable repository fixture separately from the runtime
observation, with access to the pinned dependencies.

```sh
python3 -B Scripts/run-partial-migration-pilot.py \
  --case PartialMixed --output "$OUTPUT" --pkglift "$SIGNED_BIN" \
  --check-edits --jobs 2
```

Record the physical host check, OS build, CPU, Xcode, CocoaPods, M, run,
attempt and package hashes. Confirm the resulting `report/summary.json`
and logs meet the [signed PartialMixed criteria](Distribution.md#110-decision-order).
Require SDWebImage linked exactly once, KeychainAccess retained in CocoaPods
and successful baseline and fresh migrated builds. Recheck the executable
and bundle hashes. Preserve this local record separately from the canonical
review line. A failed build, mismatched package or missing physical evidence
blocks approval. Prepare the host before packaging so both deadlines below
can be met.

## Observe the signed package

1. Start only from the reviewed `Release` workflow on `main` in
   `Alexsvensson99/PkgLift` (repository ID `1331273590`). Wait for `package`
   to succeed. Check the event is `workflow_dispatch`, confirm the exact
   manifest commit M, run ID and attempt and download
   `pkglift-macos-arm64-M` from that run while the Sonoma job waits.
   Extract the outer Actions ZIP. Keep the tarball intact. Check the sidecar
   SHA-256 and record the corresponding binary SHA-256 and stable CLI version
   from the reviewed package. Never rebuild, re-sign or strip quarantine.
2. Use a clean, isolated offline Sonoma Apple Silicon Mac with Python 3.9+
   and Git. For 1.1.0, use guests only for rehearsal. Check `sw_vers` and
   `uname -m`. Transfer only the exact tarball, the three scripts
   `Scripts/sonoma-evidence.py`, `Scripts/verify-candidate-runtime.py`,
   `Scripts/verify-runtime-environment.py` and the tracked
   `Fixtures/MixedLanguageSDWebImage` tree at M. Use reviewed source,
   no PR code, tokens, signing keys, host disks, shared home or inherited
   runner environment. Set the variables below to the independently checked
   values. Use a new output path outside the fixture.

```sh
/usr/bin/python3 -I -B Scripts/sonoma-evidence.py observe \
  --archive pkglift-macos-arm64.tar.gz --archive-sha256 "$ARCHIVE_SHA256" \
  --binary-sha256 "$BINARY_SHA256" --source-commit "$M" --version "$VERSION" \
  --run-id "$RUN_ID" --attempt "$ATTEMPT" --output-dir "$OUTPUT"
```

3. Stop on any error. Export only `summary.json`, `structural-verification.json`
   and `review.txt` to the operator. If rehearsing in a disposable guest, shut it down
   and confirm it has stopped. Inspect all command results, observed 14.x version,
   23-series build, CPU, quarantine, Developer ID Application verification,
   registry validation, analysis, plan, dry run, apply, changed files and
   structural report. Check both package hashes and compare the SHA-256 of
   the exact summary bytes with the `summary` field. Check the structural
   report against `structure` and confirm SDWebImage is linked to
   PkgLiftMixedFixture. Require five passing checks covering project parsing,
   the SDWebImage repository, target product linkage, CocoaPods integration
   removal and removal of the migrated pod. Never approve preliminary, historical, ad-hoc
   or partially completed runs.
4. The authorized owner may attest only after verifying this evidence
   and the separate physical consumer record for 1.1.0.
   In the same run's [deployment review](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/review-deployments)
   select only `sonoma-runtime`, paste the exact single line of `review.txt`
   as the approval comment, without the final newline, and approve.
   Treat the entire comment as public. It contains no credentials.
   Finish within 90 minutes of packaging and within the manifest workflow's
   existing 9,000-second overall wait. Keep the Sonoma clock synchronized.

## What passes

The verifier checks the official workflow context, the sole owner reviewer,
disabled admin bypass, the single literal `main` branch policy,
[review history](https://docs.github.com/en/rest/actions/workflow-runs#get-the-review-history-for-a-workflow-run)
and successful package job for the exact attempt over HTTPS. It rehashes
the same-run archive and executable without running them. The canonical
receipt binds M, run, attempt, version, both hashes, verifier and fixture
bytes, OS, CPU, observation time and the complete expected summary digest.
It reconstructs the exact passed summary and stores it alongside provenance.
Acceptance depends on the owner's observation of the isolated Sonoma host.
This is a manual attestation. It provides no independent hardware attestation.

A review from another attempt cannot be reused. Start a fresh reviewed
dispatch after a failed or ambiguous review. Never bypass the job. A live
distribution without matching nonexpired evidence stops manifest selection.
Keep the local structural report with the release records. The hosted evidence
artifact is retained for 14 days. Production approval remains a separate step.

## Rehearsal and handoff

Run `python3 -m unittest discover -s Tests/ReleaseManifestTests` for the
offline contract tests. The partial migration pilot also runs
`pkglift plan --preview` with an existing plan before checking edits.
It checks the proposed and retained dependencies, the project tree and
whether the saved plan was rewritten. Source CI and the signed PartialMixed job both request these checks.
Only the latter uses the staged distribution executable.

For a future signed run, keep the original package, review and job records.
The manifest job downloads the selected evidence ZIP and requires exactly
`summary.json` and `provenance.json`. It reconstructs the review from the
selected run and attempt, source, version and package, and checks both
IDs and the original 90-minute observation window. Reusing a successful
run preserves its original timestamps. The clock never restarts on reuse.

Offline tests cannot establish how GitHub delivers an actual review or
qualify signed bytes on Sonoma. Keep both items open until the protected
workflow, exact archive and consumer acceptance have been observed together.
