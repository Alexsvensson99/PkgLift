//
//  MigrateCommand.swift
//  PkgLiftCLI
//

import ArgumentParser
import Foundation
import PkgLiftCore
import PkgLiftCocoaPods
import PkgLiftMigration
import PkgLiftXcode

struct MigrateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "migrate", abstract: "Execute the migration plan.")

    @OptionGroup var common: CommonOptions

    @Flag(name: .long, help: "Apply the migration.")
    var apply: Bool = false

    @Flag(name: .long, help: "Allow running on a dirty git working tree.")
    var allowDirty: Bool = false

    @Flag(help: "Check proposed Podfile and Xcode edits in memory. Does not resolve packages or build.")
    var checkEdits = false

    mutating func validate() throws {
        if checkEdits && (apply || allowDirty || common.json) {
            throw ValidationError("--check-edits cannot be combined with --apply, --allow-dirty, or --json.")
        }
    }

    mutating func run() async throws {
        try await run(checkpoint: { _ in })
    }

    /// Internal deterministic seams for testing interruption at actual writes
    /// and on either side of signal-handler finalization.
    mutating func run(
        checkpoint: (MigrationStage) throws -> Void,
        beforeSignalRestore: (MigrationSignals) throws -> Void = { _ in },
        afterSignalRestore: () throws -> Void = {}
    ) async throws {
        if apply || checkEdits {
            // Recovery refusal must precede parsing a possibly half-written
            // project, stale plan, empty AUTO list, or --allow-dirty handling.
            let root = URL(fileURLWithPath: common.path).standardizedFileURL.resolvingSymlinksInPath()
            try AtomicMigration.checkForIncompleteMigration(
                backupDir: root.appendingPathComponent(".pkglift/backup")
            )
        }
        let context = try await CommandContext.load(from: common)
        let plan = try loadPlan(at: context.planURL)

        let autoEntries = plan.entries.filter { $0.classification == .auto && !$0.podName.isEmpty }

        guard !autoEntries.isEmpty else {
            print(checkEdits
                ? "No AUTO entries in the saved plan. No edits to check."
                : "No AUTO entries in plan. Nothing to migrate.")
            return
        }

        let availableTargetInfos = context.xcodeAnalysis?.projectInfo.targets ?? []
        let prepared = try MigrationPlanPreflight().prepare(
            plan: plan,
            currentPlan: context.buildMigrationPlan(),
            availableTargetInfos: availableTargetInfos
        )

        if checkEdits {
            let input = try migrationInput(context: context, plan: plan)
            try MigrationEngine().checkEdits(prepared: prepared, podfileURL: input.podfile, projectPath: input.project)
            print(MigrationEditCheckReport.render(prepared, entries: plan.entries))
            return
        }

        if !apply {
            print("Dry run mode. Add --apply to execute the migration plan.")
            print("\(autoEntries.count) AUTO migration(s):")
            for entry in autoEntries {
                if let package = entry.packageCandidate {
                    print("- \(entry.podName) -> \(package.repositoryURL)")
                } else {
                    print("- \(entry.podName)")
                }
            }
            return
        }

        if !allowDirty {
            let safetyChecker = GitSafetyChecker()
            let safety = try safetyChecker.check(directory: URL(fileURLWithPath: context.discovery.rootPath))

            if !safety.isClean {
                print("Refusing to run migration on a dirty working tree.")
                for file in safety.changedFiles.prefix(20) {
                    print("- \(file)")
                }
                if safety.changedFiles.contains(".pkglift/plan.json") {
                    print("If the generated plan is untracked, you can exclude only .pkglift/plan.json in .git/info/exclude. Do not ignore other changes.")
                }
                print("Review and commit or stash your changes before rerunning. Use --allow-dirty only if you intend to override this check.")
                throw MigrateError.unsafeWorkingTree
            }
        }

        let input = try migrationInput(context: context, plan: plan)
        let backupDir = URL(fileURLWithPath: context.discovery.rootPath, isDirectory: true)
            .appendingPathComponent(".pkglift/backup")
        let signals = try MigrationSignals()
        var failure: Error?
        var completed = false
        do {
            try MigrationEngine().execute(
                prepared: prepared,
                podfileURL: input.podfile,
                projectPath: input.project,
                backupDir: backupDir,
                checkCancellation: signals.checkCancellation,
                checkpoint: checkpoint
            )
            completed = true
            try signals.checkCancellation()
        } catch {
            failure = error
        }
        do {
            try beforeSignalRestore(signals)
        } catch {
            if failure == nil { failure = error }
            else { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)) }
        }
        do {
            if let interruption = try signals.finish(succeeded: failure == nil) {
                failure = interruption
            }
        } catch {
            // Preserve an unrelated migration/rollback error if both fail.
            if failure == nil { failure = error }
            else { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)) }
        }
        do {
            try afterSignalRestore()
        } catch {
            if failure == nil { failure = error }
            else { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)) }
        }
        if let failure {
            let interruption: MigrationInterrupted?
            if case AtomicMigration.MigrationError.actionFailed(let underlying) = failure {
                interruption = underlying as? MigrationInterrupted
            } else {
                interruption = failure as? MigrationInterrupted
            }
            if let interruption {
                let message = completed
                    ? "Migration completed before the interruption was observed; files are fully migrated."
                    : failure.localizedDescription
                FileHandle.standardError.write(Data("\(message)\n".utf8))
                throw ExitCode(interruption.exitCode)
            }
            throw failure
        }

        print("Applied \(autoEntries.count) validated AUTO migration(s).")
        print("Run `pod install` to update the remaining CocoaPods integration, then run `pkglift verify`.")
    }

    private func migrationInput(
        context: CommandContext, plan: PkgLiftCore.MigrationPlan
    ) throws -> (podfile: URL, project: String) {
        let podfileURL = context.discovery.podfilePath.map { URL(fileURLWithPath: $0) }
        let projectPath = context.resolvedProjectPath

        guard let podfileURL, let projectPath else {
            throw MigrateError.noProject
        }

        guard URL(fileURLWithPath: plan.projectPath).standardized.path == URL(fileURLWithPath: projectPath).standardized.path else {
            throw MigrateError.planProjectMismatch(planned: plan.projectPath, current: projectPath)
        }

        return (podfileURL, projectPath)
    }

    private func loadPlan(at url: URL) throws -> PkgLiftCore.MigrationPlan {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PkgLiftCore.MigrationPlan.self, from: data)
    }
}

private enum MigrateError: LocalizedError {
    case noProject
    case unsafeWorkingTree
    case planProjectMismatch(planned: String, current: String)

    var errorDescription: String? {
        switch self {
        case .noProject:
            return "Automatic migration requires both a Podfile and a concrete Xcode project."
        case .unsafeWorkingTree:
            return "Working tree has uncommitted changes."
        case .planProjectMismatch(let planned, let current):
            return "Plan targets '\(planned)', but the current Xcode project is '\(current)'. Regenerate the plan for this project."
        }
    }
}
