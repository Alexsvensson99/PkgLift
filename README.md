# PkgLift

[![CI](https://github.com/Alexsvensson99/PkgLift/actions/workflows/positive-e2e.yml/badge.svg)](https://github.com/Alexsvensson99/PkgLift/actions/workflows/positive-e2e.yml)
[![CodeQL](https://github.com/Alexsvensson99/PkgLift/actions/workflows/codeql.yml/badge.svg)](https://github.com/Alexsvensson99/PkgLift/actions/workflows/codeql.yml)
[![Latest Release](https://img.shields.io/github/v/release/Alexsvensson99/PkgLift)](https://github.com/Alexsvensson99/PkgLift/releases/latest)

**Modernize Apple dependencies safely.**

PkgLift analyzes native Xcode projects, builds a dependency migration plan, and safely moves the supported subset of CocoaPods dependencies to Swift Package Manager.

No blind conversions. No guesswork.

**Analyze → Plan → Migrate → Verify**

[Project website](https://www.svensson.design/PkgLift/) · [Five-minute fixture](#try-pkglift-without-your-project) · [Installation](#installation) · [Quick Start](#quick-start) · [Compatibility](#compatibility) · [Safety Philosophy](#safety-philosophy) · [Pilot Evidence](https://www.svensson.design/PkgLift/pilots/) · [Diagnostics](Documentation/Diagnostics.md) · [Support](SUPPORT.md) · [First Pilot feedback](https://github.com/Alexsvensson99/PkgLift/issues/new?template=first_pilot_report.yml) · [Propose a Registry Mapping](https://github.com/Alexsvensson99/PkgLift/issues/new?template=registry_mapping_request.yml)

![PkgLift 1.0.1 analyzing, planning, and dry-running the repository-owned PartialSwift fixture](Documentation/Assets/pkglift-terminal-demo.gif)

_Condensed from the [verified PkgLift 1.0.1 First Pilot](Documentation/FirstPilot-1.0.1-Verification.md) on the repository-owned `PartialSwift` fixture. It generated `.pkglift/plan.json`, classified KeychainAccess as `AUTO`, kept SDWebImage `BLOCKED` by explicit policy, and left tracked and staged content unchanged after dry run. No apply was performed. See the [portable receipt](Documentation/Evidence/FirstPilot-1.0.1.json)._

If PkgLift helps, [star the repository](https://github.com/Alexsvensson99/PkgLift). If you try the dry run, share the four classification counts through the short [First Pilot feedback form](https://github.com/Alexsvensson99/PkgLift/issues/new?template=first_pilot_report.yml). A safe refusal or early stop is useful evidence too. If you only ran the repository fixture, identify it as a fixture result rather than a result from your project.

## Try PkgLift without your project

The source repository includes a five-minute path that works only on a fresh copy of the public `PartialSwift` fixture. Install PkgLift, clone this repository, and run:

```bash
bash Scripts/run-five-minute-fixture.sh
```

The script runs registry validation, analysis, plan generation, and `migrate` in dry-run mode. It verifies the reviewed plan stays unchanged, tracked and staged content stay clean, and that plan is the only untracked file. It then removes the disposable copy after a successful run. It never runs `--apply`, CocoaPods, `xcodebuild`, a simulator, or code from your project. Pass `--keep` to inspect the copy afterward or `--pkglift /absolute/path/to/pkglift` to use a locally built executable.

If you built the unreleased 1.1.0 source with `swift build -c release`, use
that executable explicitly to include the in-memory edit check.

```bash
bash Scripts/run-five-minute-fixture.sh --pkglift .build/release/pkglift --check-edits
```

This is a source-checkout demonstration, not a compatibility result for your app. Continue with the [First Pilot guide](Documentation/FirstPilot.md) when you are ready to test a recoverable copy of your own project.

## What PkgLift Does

The [unreleased 1.1.0 source](Documentation/ReleaseNotes-1.1.0.md) adds two
ways to review a migration. Run `pkglift plan --preview` for a fresh assessment
without creating, replacing or validating a saved plan. After saving a plan
with `pkglift plan` and reviewing it, run `pkglift migrate --check-edits` to
rehearse the Podfile and Xcode edits in memory. Neither command resolves
packages or builds the project. The signed 1.0.1 release lacks both flags.

PkgLift automates the evidence-backed parts of moving a native iOS or macOS Xcode project from CocoaPods to Swift Package Manager (SwiftPM), while preserving uncertain dependencies under CocoaPods for human review.

For a first look with the published CLI, start in a recoverable copy with
a successful baseline build. Check the version and project selection.

```bash
pkglift version
pkglift registry validate --path .
pkglift analyze --path .
```

With a 1.1.0 source build, you can now run `pkglift plan --preview --path .`.
When ready to save a plan, follow the [review steps](#quick-start). Stop
after the dry run for a first evaluation.

## A Reviewed Migration, Not a Conversion Guess

A project might begin with direct CocoaPods declarations such as:

```ruby
target 'MyApp' do
  pod 'Alamofire', '5.9.1'
  pod 'InternalAnalytics'
end
```

PkgLift can produce a plan where the exact, version-supported Alamofire mapping is executable while the unknown internal dependency is preserved:

```text
Alamofire 5.9.1      AUTO     exact verified mapping
InternalAnalytics   UNKNOWN  no registry evidence
```

After review, only the `AUTO` entry may be added as a Swift package. The unknown pod and the remaining CocoaPods integration stay in place. PkgLift does not invent a package URL, product name, target, or compatible version.

## Why PkgLift Exists

CocoaPods [set December 2, 2026 as the permanent cutoff for new submissions to public Trunk](https://blog.cocoapods.org/CocoaPods-Specs-Repo/). Existing public versions are intended to remain installable; the cutoff is not a shutdown of CocoaPods or of private spec repositories. If you need a newer SDK version, check how the vendor distributes it and start by assessing your direct dependencies. PkgLift provides a reviewable path to moving the supported subset to SwiftPM without interrupting the rest.

## 1.0.1 — Project-format safety and dependency maintenance

[PkgLift 1.0.1](https://github.com/Alexsvensson99/PkgLift/releases/tag/v1.0.1)
was published on 2026-10-02 Europe/Stockholm and is available through the
[Homebrew tap](https://github.com/Alexsvensson99/homebrew-tap/blob/0f1faf8805b00c575f1989075235b3609c89a7ea/Formula/pkglift.rb). See the
[release notes](Documentation/ReleaseNotes-1.0.1.md),
[qualification record](Documentation/Qualification-1.0.1.md) and
[environment evidence](Documentation/Environments-1.0.md#101-maintenance-evidence-2026-10-02).

Version 1.0.1 fails closed on unsupported `.xcproj` definitions before analysis,
migration or a direct migration-library write, including bundles that contain
both PBX and JSON definitions. XcodeProj 9.17.5 required fresh exact-binary
acceptance; it does not expand PkgLift's supported project-format boundary or
add JSON-project migration.

The documented 1.x CLI, JSON and six public Swift library contracts remain
unchanged. Positive external multi-target/workspace migration remains deferred;
discovery, explicit selection and conservative refusal keep their existing
boundaries. Regenerate analysis and executable plans with 1.0.1 before dry run
or apply, including plans created by 1.0.0.

The signed and notarized archive passed core runtime acceptance on Apple Silicon
macOS 14.8.9. Hosted release acceptance passed complete and partial consumer
builds on macOS 15.7.9/Xcode 16.4. Separate local validation passed core runtime
and four migration/build cases on macOS 27.0/Xcode 27.0. These observations do
not define a continuous Xcode range or imply support for untested macOS patches.

[PkgLift 1.0.0](https://github.com/Alexsvensson99/PkgLift/releases/tag/v1.0.0)
and its [release notes](Documentation/ReleaseNotes-1.0.0.md) remain the historical
initial 1.0 publication record.

## 0.10.0 — CryptoSwift mapping

[PkgLift 0.10.0](https://github.com/Alexsvensson99/PkgLift/releases/tag/v0.10.0)
was published at `7d976d70e66a584e2e25db9852ac0e53bb6201b9` and distributed
through the [Homebrew tap](https://github.com/Alexsvensson99/homebrew-tap/blob/main/Formula/pkglift.rb).
It added an exact CryptoSwift mapping for Swift-only
iOS consumers targeting iOS 15 or later. The concrete evidence builds
CryptoSwift 1.10.0 through CocoaPods and SwiftPM, binds all 113 compiled core
Swift source files, and verifies the named built privacy resources. The mapping
uses the existing `swiftpm.minimumVersion` threshold policy: later stable
lockfile versions at or above 1.10.0 remain subject to every other `AUTO` gate;
the concrete build does not establish broader version, language or platform
support. It makes no runtime cryptographic or privacy claim.

Plans created by 0.9.0 must be regenerated before applying them with 0.10.0.
See the [release notes](Documentation/ReleaseNotes-0.10.0.md),
[verified mapping evidence](Documentation/VerifiedConsumerMappings.md), and
[0.10 plan](Documentation/Plan-0.10.md).

## Verified Swift consumer mappings — 0.9.0 released

[PkgLift 0.9.0](https://github.com/Alexsvensson99/PkgLift/releases/tag/v0.9.0)
was published and distributed through the
[Homebrew tap](https://github.com/Alexsvensson99/homebrew-tap/blob/main/Formula/pkglift.rb).
It added exact
registry mappings for KeychainAccess 4.2.2 and DeviceKit 5.8.0, limited to
Swift-only iOS consumers targeting iOS 15 or later. The mappings were admitted
through CocoaPods and SwiftPM consumer builds, then exercised through full
migration and build coverage. DeviceKit additionally checks generated source
and built privacy resources. The release was prepared by
[PR #111](https://github.com/Alexsvensson99/PkgLift/pull/111) and its reviewed
manifest [PR #112](https://github.com/Alexsvensson99/PkgLift/pull/112).

The mappings use registry schema 2 to bind consumer platform and deployment
target evidence. The existing `swiftpm.minimumVersion` policy is unchanged:
later stable lockfile versions at or above the minimum can qualify for `AUTO`
when all other checks pass. The concrete consumer builds prove only the two
pinned versions above. Older clients reject schema-2 mappings, while schema-1 mappings
retain their existing behavior. See [verified consumer mappings](Documentation/VerifiedConsumerMappings.md)
and the [0.9.0 release notes](Documentation/ReleaseNotes-0.9.0.md).

## Local source inspection — 0.8.0 released

[PkgLift 0.8.0](https://github.com/Alexsvensson99/PkgLift/releases/tag/v0.8.0) is published.
The
`pkglift podspec inspect --podspec <file> --source-root <directory>`
command reports observed local root-source bytes from literal Swift paths under
`pkglift.local-source-inspection/v1`. Version 0.8.0 adds the explicit
`--source-selection flat-swift-globs` option for immediate Swift files selected by
a pattern such as `Sources/*.swift`, using a separate v2 report. Its
`ascii-relative-path/v2` profile also accepts literal `+` in path components,
including filenames such as `Constraint+Layout.swift`. The default command
retains the v1 path grammar, JSON and text contract. Recursive patterns,
exclusions and subspec selection remain unsupported.

Local inspection is separate from the released,
synthetic `pkglift.synthetic-local/v1` S1 API: it does not create or supply S1
evidence, prove SwiftPM compatibility or provenance, or affect package validity,
migration eligibility, or `AUTO`. See [Local source inspection](Documentation/LocalSourceInspection.md),
the [0.8.0 release notes](Documentation/ReleaseNotes-0.8.0.md), and the
[0.7.1 release notes](Documentation/ReleaseNotes-0.7.1.md).

## What Is New in v0.5.0

- `PkgLiftCocoaPods` can inspect an already available Podspec JSON document through an offline, in-memory API pinned to CocoaPods Core 1.17.0 semantics.
- The recursive model preserves supported root, library-subspec, and raw Apple-platform declarations with exact RFC 6901 evidence paths; it never guesses CocoaPods inheritance or merge behavior.
- A versioned SwiftPM declaration assessment pinned to Swift tools 6.0 produces deterministic `declarationCompatible`, `requiresGeneratedMetadata`, `indeterminate`, or `unsupported` outcomes with privacy-bounded reason codes.
- Immutable, checksum-documented fixtures plus an explicit malformed public-model regression exercise supported declaration categories, all assessment reasons, root/subspec/platform scopes, deterministic Codable output, and fail-closed downgrade ordering without runtime network access.
- The new APIs are analysis-only. They are not used by the CLI, registry, classifier, planner, preflight, migration engine, Xcode mutation, or `AUTO` eligibility, and they do not generate `Package.swift`.

See the [v0.5.0 release notes](Documentation/ReleaseNotes-0.5.0.md), [complete release-evidence matrix](Documentation/PodspecV05ReleaseEvidence.md), [Podspec semantic-model contract](Documentation/PodspecSemanticModel.md), [changelog](CHANGELOG.md), and [migration-safety guide](Documentation/MigrationSafety.md) for the exact capability and refusal boundaries.

## Safety Philosophy

PkgLift operates on a strict safety model. Every dependency is classified before migration:

| Classification | Meaning | Executed automatically |
|---|---|---:|
| **AUTO** | Exact pod or subspec mapping, supported locked version, verified package product, exact destination target, and complete supported consumer-language evidence | Yes, after plan review and `--apply` |
| **REVIEW** | A plausible migration exists, but human judgment or unsupported project context is involved | No |
| **BLOCKED** | A known incompatibility or unsafe project construct prevents automatic migration | No |
| **UNKNOWN** | PkgLift lacks exact registry evidence | No |

`REVIEW`, `BLOCKED`, and `UNKNOWN` are not failed conversions. They are safe outcomes that prevent PkgLift from changing a project without sufficient evidence.

We never guess. We never blindly edit project files without a reviewed plan.

## Compatibility

PkgLift targets partial CocoaPods-to-SwiftPM migration in native Xcode projects. A language or ecosystem listed as detected is not necessarily eligible for automatic migration.

| Project or integration | Current behavior |
|---|---|
| Swift-only target | `AUTO`-eligible when the complete target profile and exact registry mapping both support Swift |
| Objective-C-only target | `AUTO`-eligible only when the exact mapping explicitly supports Objective-C |
| Mixed Swift/Objective-C target | `AUTO`-eligible only when the same mapping explicitly supports both languages |
| Objective-C++, C, or C++ target | Detected from PBX metadata; currently `REVIEW` unless a mapping explicitly supports every detected language |
| Carthage | Root metadata and confirmed Xcode integration are detected; Carthage dependencies are not parsed, migrated, or modified, and confirmed presence prevents `AUTO` |
| React Native | `use_react_native!` is detected as an unsupported project integration and prevents `AUTO` |
| Flutter | `flutter_install_all_ios_pods` is detected as an unsupported project integration and prevents `AUTO` |
| Capacitor | `capacitor_pods` is detected as an unsupported project integration and prevents `AUTO` |
| Kotlin Multiplatform (KMP) | No heuristic detection is claimed; local pods and dynamic generation remain non-automatic under existing safety rules |
| External Git pod | Since v0.4.0, PkgLift can analyze bounded literal repository/ref provenance, but the dependency remains `REVIEW`, `BLOCKED`, or `UNKNOWN` and is never migrated automatically |
| Local `:path` pod | Detected as an external source; typed local provenance and automatic migration are not implemented |
| Podspec JSON declarations | Released v0.5.0/v0.6.0 APIs inspect caller-supplied in-memory declarations and one synthetic S1 blueprint shape. The local-report command is separate, observes only explicitly selected bytes, and cannot authorize migration |

The distribution requires Apple Silicon (`arm64`) and declares macOS 14 as its
package minimum. Exact 1.0 runtime acceptance was performed on macOS 14.8.9;
consumer builds have separately recorded host/toolchain cells. Use the
[qualified environment matrix](Documentation/Environments-1.0.md) for tested
versions, and [Limitations](#limitations) for the migration boundaries. Package
metadata does not establish that macOS 14.0 or every later environment was tested.

## Installation

PkgLift stable releases are distributed as Developer ID-signed and
Apple-notarized Apple Silicon binaries. The package minimum is macOS 14; check
the [tested runtime and consumer environments](Documentation/Environments-1.0.md)
when selecting a host and Xcode toolchain.

Install the stable version with Homebrew and check which executable your
shell runs. The [tap formula](https://github.com/Alexsvensson99/homebrew-tap/blob/main/Formula/pkglift.rb)
currently installs 1.0.1.

```bash
brew install Alexsvensson99/tap/pkglift
command -v pkglift
pkglift version
pkglift registry validate
```

Release archives are also available from [GitHub Releases](https://github.com/Alexsvensson99/PkgLift/releases). Maintainer signing, notarization, and release instructions are documented in [Distribution](Documentation/Distribution.md).

Verify and extract a downloaded archive before installing it:

```bash
shasum -a 256 -c pkglift-macos-arm64.tar.gz.sha256
tar -xzf pkglift-macos-arm64.tar.gz
sudo mkdir -p /usr/local/libexec/pkglift /usr/local/bin
sudo cp pkglift /usr/local/libexec/pkglift/
sudo cp -R PkgLift_PkgLiftRegistry.bundle /usr/local/libexec/pkglift/
sudo ln -sf /usr/local/libexec/pkglift/pkglift /usr/local/bin/pkglift
```

From a source checkout:

```bash
swift build -c release
sudo mkdir -p /usr/local/libexec/pkglift /usr/local/bin
sudo cp .build/release/pkglift /usr/local/libexec/pkglift/
sudo cp -R .build/release/PkgLift_PkgLiftRegistry.bundle /usr/local/libexec/pkglift/
sudo ln -sf /usr/local/libexec/pkglift/pkglift /usr/local/bin/pkglift
```

## Quick Start

Trying PkgLift for the first time? Start with the [repository-owned five-minute fixture](#try-pkglift-without-your-project), then follow the [First Pilot guide](Documentation/FirstPilot.md) for a reviewed workflow on a recoverable copy of your project that ends at dry run.

1. Navigate to the repository root containing the `Podfile`; Xcode projects and workspaces may be nested beneath it.
2. Run `pkglift analyze` to see what PkgLift can classify.
3. With the 1.1.0 source build, optionally run `pkglift plan --preview` first. Run `pkglift plan` when you are ready to create or replace `.pkglift/plan.json`.
4. Review every entry in the plan.
5. Run `pkglift migrate` for a validated dry run. With the same 1.1.0 source build, optionally run `pkglift migrate --check-edits`. Confirm that the plan and project did not change.

### Applying a reviewed plan

Continue only after reviewing the proposed edits and confirming you have a recoverable baseline.

1. Keep the generated `.pkglift/plan.json` from appearing as an untracked change. For a one-off test, add only that file to the repository-local Git exclude; for a shared policy, add it to `.gitignore` and commit the policy change. See [Testing PkgLift on a Real Project](Documentation/RealWorldTesting.md) for the safe commands and review flow.
2. Confirm that `git status --short` is empty, then run `pkglift migrate --apply`.
3. If pods remain, run `pod install` to refresh CocoaPods integration. Inspect `git status --short` and the complete diff.
4. Run `pkglift verify` and repeat the baseline build. For a build through PkgLift, add `--build --scheme <scheme>`.

PkgLift deliberately refuses `--apply` when Git reports a dirty worktree. Do not bypass that safeguard to work around the generated plan file.

PkgLift discovers projects and workspaces recursively while excluding generated dependency and build trees. If a workspace references multiple projects, select both the workspace and project explicitly:

```bash
pkglift analyze --path . \
  --workspace Workspaces/Products.xcworkspace \
  --project Projects/App.xcodeproj
```

Selection paths are standardized and resolved through symlinks beneath `--path`. Workspace references that escape that root or use unsupported location schemes are refused rather than guessed.

For a reproducible full build, pass the same explicit settings used by the project or CI:

```bash
pkglift verify \
  --path . \
  --workspace MyApp.xcworkspace \
  --project MyApp.xcodeproj \
  --build \
  --scheme MyApp \
  --configuration Debug \
  --destination 'generic/platform=iOS Simulator' \
  --derived-data-path .pkglift/DerivedData
```

## Commands

- `analyze`: Scans the project and dependencies.
- `plan`: Generates a migration plan.
- `migrate`: Validates the saved plan and previews it; `--apply` performs only typed `AUTO` actions.
- `verify`: Verifies the project after migration and can optionally resolve packages and run a build.
- `diagnostics`: Writes a local, privacy-preserving JSON report without uploading it.
- `registry validate`: Validates local and bundled registry mappings.
- `podspec inspect`: Reads only explicit `--podspec` and `--source-root` inputs and reports observed local source bytes. PkgLift 0.8.0 offers `--source-selection flat-swift-globs`; the default retains the literal-only v1 behavior. It does not discover a project or authorize migration. See [Local source inspection](Documentation/LocalSourceInspection.md).
- `version`: Prints the current version.

`analyze` and `plan` accept `--portable-json` as an alternative to `--json`. Portable output removes local paths and URL credentials and adds `portableOutput.version = 1`, but still contains dependency and target names. External Git literals are already canonicalized and stripped of credentials, queries, and fragments before either standard or portable JSON is constructed. `plan --portable-json` prints the portable representation while keeping the standard executable plan in `.pkglift/plan.json`.

`analyze` also accepts a CI policy without changing its normal behavior:

```bash
pkglift analyze --json --fail-on unresolved > pkglift-analysis.json
```

PkgLift writes the complete result before exiting with status `1`. Only direct dependencies affect the policy: `blocked` matches `BLOCKED`; `unresolved` matches `BLOCKED` or `UNKNOWN`; and `non-auto` matches every direct dependency that is not `AUTO`. Analysis never creates or changes a migration plan.

## Share a Real-World Result

Testing on varied public and private project layouts helps PkgLift improve without weakening its safety model.

Generate a minimized report when it helps reproduce the result:

```bash
pkglift diagnostics \
  --path . \
  --output pkglift-diagnostics.json
```

Review the JSON before sharing it. The report contains counts, flags, tool versions, Git state, and typed failure stages; it excludes source code, complete Podfiles, dependency and target names, repository URLs, changed filenames, arbitrary error messages, and absolute user paths. See [Privacy-Preserving Diagnostics](Documentation/Diagnostics.md).

- Use the short [First Pilot feedback form](https://github.com/Alexsvensson99/PkgLift/issues/new?template=first_pilot_report.yml) for installation, analysis, plan-review, and dry-run results.
- Use the detailed [real-world migration report](https://github.com/Alexsvensson99/PkgLift/issues/new?template=migration_report.yml) for apply, verification, or a fuller reproduction.
- Use the [registry mapping proposal](https://github.com/Alexsvensson99/PkgLift/issues/new?template=registry_mapping_request.yml) when an exact CocoaPods-to-SwiftPM mapping can be supported by official upstream evidence.
- Read [Testing PkgLift on a Real Project](Documentation/RealWorldTesting.md) before applying changes, and remove private or proprietary information before publishing a report.

## Registry

The PkgLift Registry is an open-source database mapping exact CocoaPods identifiers to verified SwiftPM repositories and products. It handles module naming, version requirements, and compatibility evidence.

See [Registry](Documentation/Registry.md) and [Contributing Registry Mappings](Documentation/ContributingMappings.md) to learn how mappings are verified.

## Configuration

Customize PkgLift using a `.pkglift.yml` file in the project root:

```yaml
schemaVersion: 1
migration:
  allow:
    - Alamofire
  deny:
    - SomeInternalPod
```

An invalid configuration is an error; PkgLift does not silently ignore it.

## Limitations

PkgLift retains these safety boundaries:

- Only CocoaPods-to-SwiftPM migration is supported.
- Migration is partial: non-automatic pods and their CocoaPods integration are preserved.
- A stable `major.minor.patch` lockfile version at or above the exact mapping's verified SwiftPM minimum, exactly one matching Xcode target, a complete non-empty target language profile, and mapping support for every detected language are required for `AUTO`.
- Schema-2 mappings also require a matching, statically resolved consumer platform and a deployment target at or above their verified minimum. The published KeychainAccess, DeviceKit, and CryptoSwift mappings are limited to Swift consumers targeting iOS 15 or later; see [consumer build evidence](Documentation/VerifiedConsumerMappings.md).
- Dynamic Ruby, install hooks, `script_phase`, `use_frameworks!`, `inherit! :search_paths`, `abstract_target`, external pod sources, and ambiguous target mappings are non-automatic. PkgLift analyzes only bounded literal `:git` provenance; every external dependency still resolves to `REVIEW`, `BLOCKED`, or `UNKNOWN`, never `AUTO`.
- Local `:path` provenance, repository network resolution, Podspec generation, and automatic external-source migration are not implemented.
- The pure Podspec assessment library accepts caller-supplied in-memory JSON. It does not read Podspec files, execute Ruby or CocoaPods, resolve effective inheritance, inspect filesystem paths or artifacts, generate package metadata, or change migration classification. The v0.6 S1 API validates supplied paths and digest bindings but does not verify source-file existence, source contents, source-content digest assertions, or provenance.
- Local source inspection observes bytes only through explicit CLI paths. The default refuses all wildcards; PkgLift 0.8.0 supports only bounded, nonrecursive `<literal-directory>/*.swift` selections in its explicit v2 mode. Both modes refuse symlink paths, unsupported selectors, unsafe filesystem inputs, limits, and observed changes. Neither establishes compatibility, provenance, package validity, or migration eligibility.
- Confirmed Carthage integration and React Native, Flutter, or Capacitor Podfile markers prevent `AUTO`; PkgLift does not migrate or remove those integrations.
- KMP is not detected through speculative file or name heuristics.
- Base pod mappings never apply automatically to undeclared subspecs.
- Parenthesized target and pod calls are accepted only for bounded literal forms in balanced static Ruby scopes. Interpolation, variables, raw control characters, non-ASCII whitespace, excessive scope nesting, multiline literals or continuations, unrecognized executable statements, CocoaPods DSL method shadowing, unsupported enclosing blocks or heredocs, external or extra options and expression tails, postfix conditions, semicolons, and unbalanced syntax remain non-automatic. Ruby block comments and `__END__` data are ignored only at valid column-zero markers and cannot create dependencies.
- Project and workspace selection never follows a reference outside `--path`; widen `--path` explicitly if a legitimate workspace spans a broader repository root.
- PkgLift removes only exact migrated pod declarations. It deliberately preserves target blocks, unrelated Ruby, and CocoaPods integration for pods that remain.
- PkgLift does not run `pod install` automatically.
- Objective-C and mixed targets are automatic only for mappings with explicit matching consumer-language evidence. Current bundled C-family coverage is intentionally limited.

## Roadmap

See [ROADMAP.md](ROADMAP.md), the analysis-only [Podspec semantic model](Documentation/PodspecSemanticModel.md), the [v0.6.0 release evidence](Documentation/GeneratedPackageV06ReleaseEvidence.md), the [v0.6 generated-package evidence contract](Documentation/GeneratedPackageEvidence.md), the [Stage 1 validation record](Documentation/GeneratedPackageStage1Validation.md), the [local source-inspection contract](Documentation/LocalSourceInspection.md), and the [changelog](CHANGELOG.md) for shipped scope, safety boundaries, and the next direction. v0.6.0 models a synthetic, read-only Swift-library blueprint with explicit caller evidence; it does not add package generation or migration support.

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) to get started and [SUPPORT.md](SUPPORT.md) to choose the correct support or reporting path.

## License

PkgLift is licensed under the MIT License. See [LICENSE](LICENSE).

---

**Note:** PkgLift is an independent open-source project and is not affiliated with Apple Inc. or the CocoaPods organization.
