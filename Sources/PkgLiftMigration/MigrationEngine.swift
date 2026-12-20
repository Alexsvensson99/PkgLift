import Foundation
import PkgLiftCore
import PkgLiftCocoaPods
import PkgLiftXcode

public enum MigrationEngineError: LocalizedError, Sendable, Equatable {
    case projectContextRequired
    case missingPodDeclarations([String])
    case podRemovalNotVerified

    public var errorDescription: String? {
        switch self {
        case .podRemovalNotVerified:
            return "Migrated Podfile declarations remain or cannot be verified statically. Migration cannot be completed."
        case .projectContextRequired:
            return "Applying a migration requires a validated Xcode project and target context. Use the full migration execution API."
        case .missingPodDeclarations(let dependencies):
            return "Automatic migration refused because these exact Podfile declarations were not found: \(dependencies.joined(separator: ", ")). No files were changed."
        }
    }
}

/// Executes only operations that have already passed `MigrationPlanPreflight`.
public struct MigrationEngine: Sendable {
    public init() {}

    /// Backward-compatible plan preview. Applying through this legacy overload
    /// is refused because it has no Xcode project/target context.
    public func execute(planURL: URL, podfileURL: URL, isDryRun: Bool = true) throws {
        let plan = try loadPlan(at: planURL)
        if !isDryRun {
            throw MigrationEngineError.projectContextRequired
        }

        let autoEntries = plan.autoEntries
        if autoEntries.isEmpty {
            print("No AUTO migrations planned.")
            return
        }
        print("DRY RUN: The following pods would be migrated after full preflight:")
        for entry in autoEntries {
            print("- \(entry.podName)")
        }
    }

    /// Checks the static Podfile and PBX edits without writing either file,
    /// creating recovery state, resolving packages, or running a build.
    package func checkEdits(
        prepared: PreparedMigration,
        podfileURL: URL,
        projectPath: String
    ) throws {
        let proposed = try preparePodfileEdit(prepared: prepared, podfileURL: podfileURL)
        try verifyPodRemoval(in: proposed, pods: prepared.podsToRemove)
        try checkXcodeEdits(prepared, at: projectPath)
    }

    private func checkXcodeEdits(_ prepared: PreparedMigration, at projectPath: String) throws {
        try XcodeProjectEditor().checkEdits(
            at: projectPath,
            packages: prepared.packagesToAdd.map { ($0.repositoryURL, $0.requirement) },
            links: prepared.productsToLink.map { ($0.repositoryURL, $0.productName, $0.targetName) }
        )
    }

    /// Applies a validated contract with rollback across the Podfile and project.
    /// Checkpoints run on the normal call stack, never in a signal handler.
    public func execute(
        prepared: PreparedMigration,
        podfileURL: URL,
        projectPath: String,
        backupDir: URL,
        checkCancellation: () throws -> Void = {},
        checkpoint: (MigrationStage) throws -> Void = { _ in }
    ) throws {
        try AtomicMigration.checkForIncompleteMigration(backupDir: backupDir)
        try checkCancellation()
        // A library caller can enter here without the CLI's analyzer. Refuse
        // unsupported formats before creating recovery state or changing Podfile.
        try XcodeProjectFormatGuard.validate(at: projectPath)
        let proposedPodfile = try preparePodfileEdit(prepared: prepared, podfileURL: podfileURL)

        // Rehearse product links before creating backups or removing any pod.
        // The editor also validates each link again against the graph it writes.
        if !prepared.productsToLink.isEmpty {
            try checkXcodeEdits(prepared, at: projectPath)
        }

        let projectURL = URL(fileURLWithPath: projectPath)
        let xcodeEditor = XcodeProjectEditor()
        try AtomicMigration().perform(
            files: [podfileURL, projectURL],
            backupDir: backupDir,
            checkCancellation: checkCancellation
        ) {
            try checkpoint(.beforeMutation)
            try checkCancellation()
            try proposedPodfile.write(to: podfileURL, atomically: true, encoding: .utf8)
            try checkpoint(.podfileWritten)
            try checkCancellation()

            for (index, package) in prepared.packagesToAdd.enumerated() {
                try checkCancellation()
                try xcodeEditor.addSwiftPMPackage(
                    repositoryURL: package.repositoryURL,
                    requirement: package.requirement,
                    to: projectPath
                )
                try checkpoint(.packageAdded(index))
                try checkCancellation()
            }

            for (index, link) in prepared.productsToLink.enumerated() {
                try checkCancellation()
                try xcodeEditor.linkSwiftPMProduct(
                    productName: link.productName,
                    toTarget: link.targetName,
                    repositoryURL: link.repositoryURL,
                    in: projectPath
                )
                try checkpoint(.productLinked(index))
                try checkCancellation()
            }

            // Verify the actual written Podfile before finalizing recovery
            // state; any failed postcondition follows normal rollback.
            let written = try String(contentsOf: podfileURL, encoding: .utf8)
            try verifyPodRemoval(in: written, pods: prepared.podsToRemove)
        }
    }

    private func preparePodfileEdit(prepared: PreparedMigration, podfileURL: URL) throws -> String {
        let original = try String(contentsOf: podfileURL, encoding: .utf8)
        let edit = PodfileEditor().removeWithResult(pods: prepared.podsToRemove, from: original)
        let missing = prepared.podsToRemove.subtracting(edit.removedPods)
        guard missing.isEmpty else {
            throw MigrationEngineError.missingPodDeclarations(missing.sorted())
        }
        return edit.content
    }

    private func verifyPodRemoval(in podfile: String, pods: Set<String>) throws {
        let parsed = PodfileParser().parse(content: podfile)
        guard !parsed.features.hasDynamicRuby,
              pods.isDisjoint(with: parsed.directDependencies.map(\.name)) else {
            throw MigrationEngineError.podRemovalNotVerified
        }
    }

    private func loadPlan(at url: URL) throws -> MigrationPlan {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(MigrationPlan.self, from: data)
    }
}

public enum MigrationStage: Sendable, Equatable {
    case beforeMutation
    case podfileWritten
    case packageAdded(Int)
    case productLinked(Int)
}
