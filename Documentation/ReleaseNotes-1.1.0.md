# PkgLift 1.1.0 — Preview a migration and check proposed edits

**Unreleased source preparation.** The [published release](ReleaseNotes-1.0.1.md)
and [Homebrew formula](https://github.com/Alexsvensson99/homebrew-tap/blob/main/Formula/pkglift.rb)
remain at 1.0.1. A source build reporting `1.1.0` does not establish that a
signed distribution is available.

## Review a migration before applying it

Use the same 1.1.0 executable throughout. Start in a recoverable copy of a
project with a working baseline build. Repeat any `--project` and
`--workspace` selection on each project command.

```bash
pkglift version
pkglift registry validate --path .
pkglift analyze --path .
pkglift plan --path . --preview
```

In the repository's `PartialSwift` fixture, KeychainAccess is proposed
for migration and the explicit deny policy keeps SDWebImage under CocoaPods.
If a saved plan came from 1.0.1, the 1.1.0 dry run and edit check refuse
it. Regenerate it before continuing.

The preview computes fresh classifications and explains the proposed `AUTO`
actions. It leaves any saved plan untouched and does not check it. Preview
is text only and cannot be combined with `--json` or `--portable-json`.

To continue, run `pkglift plan --path .`. This writes or replaces
`.pkglift/plan.json`. Regenerate executable plans from older versions,
including 1.0.1, and review the new file before running either command below.

```bash
pkglift migrate --path .
pkglift migrate --path . --check-edits
```

The first command performs a dry run. The second rehearses the Podfile
removals, package requirements and Xcode product links in memory. With no
`AUTO` entries there are no edits to check. The edit check does not write
files, check for a clean Git worktree, resolve packages or build the project.
It rejects `--apply`, `--allow-dirty` and `--json`. Keep both reports local
until you have removed private paths, URLs and names.

## Safety and compatibility

- Structural verification checks that the target's Frameworks phase links
  the correct SwiftPM product exactly once. A declaration alone or a
  same-named unrelated item cannot satisfy that check.
- The default apply check detects untracked files and dirty submodules even
  when Git display settings hide them. Explicit ignore rules still apply.
- Applying remains a separate decision and repeats recovery and plan checks.
  Follow the [real-project guide](RealWorldTesting.md) for a clean worktree,
  CocoaPods refresh and build verification. The [1.x compatibility rules](Compatibility-1.0.md)
  still govern which entries can migrate.

## Distribution status

The release packager excludes AppleDouble metadata from the archive.
[Distribution](Distribution.md) requires acceptance of the exact signed,
notarized package, including macOS 15 consumer builds, a physical Sonoma consumer build
and the protected [Sonoma runtime review](SonomaRuntime.md) on Apple Silicon. These notes
record no completed 1.1.0 acceptance, public tag or tap update.
