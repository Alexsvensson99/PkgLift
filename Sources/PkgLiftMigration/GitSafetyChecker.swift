//
//  GitSafetyChecker.swift
//  PkgLiftMigration
//

import Foundation
import PkgLiftCore

public struct GitSafetyResult: Sendable, Equatable {
    public let isRepository: Bool
    public let isClean: Bool
    public let changedFiles: [String]
    
    public init(isRepository: Bool, isClean: Bool, changedFiles: [String]) {
        self.isRepository = isRepository
        self.isClean = isClean
        self.changedFiles = changedFiles
    }
}

public enum GitSafetyError: LocalizedError, Sendable {
    case statusFailed(String)

    public var errorDescription: String? {
        switch self {
        case .statusFailed(let detail):
            return "Could not determine Git working-tree safety: \(detail)"
        }
    }
}

/// Checks Git working tree state
public struct GitSafetyChecker: Sendable {
    private let processRunner = ProcessRunner()

    public init() {}
    
    public func check(directory: URL) throws -> GitSafetyResult {
        let executable = "/usr/bin/git"
        // Observe untracked files even if the user's Git configuration hides
        // them, without the optional index refresh performed by git status.
        let args = [
            "-C", directory.path, "--no-optional-locks", "status",
            "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none",
        ]

        let result = try processRunner.run(
            executable: executable, arguments: args,
            environment: ["LC_ALL": "C", "LANGUAGE": "C"]
        )
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            // A broken submodule can also return 128 with "not a git repository: <path>".
            // Only allow Git's standalone discovery failure for a non-repository.
            if result.exitCode == 128 && result.stdout.isEmpty && Self.isDiscoveryFailure(detail) {
                return GitSafetyResult(isRepository: false, isClean: true, changedFiles: [])
            }
            throw GitSafetyError.statusFailed(detail.isEmpty ? "git status exited with code \(result.exitCode)" : detail)
        }
        
        let lines = result.stdout.components(separatedBy: .newlines).filter { !$0.isEmpty }
        
        if lines.isEmpty {
            return GitSafetyResult(isRepository: true, isClean: true, changedFiles: [])
        } else {
            let changedFiles = lines.compactMap { line -> String? in
                guard line.count > 3 else { return nil }
                let start = line.index(line.startIndex, offsetBy: 3)
                return String(line[start...])
            }
            return GitSafetyResult(isRepository: true, isClean: false, changedFiles: changedFiles)
        }
    }

    private static func isDiscoveryFailure(_ detail: String) -> Bool {
        if detail == "fatal: not a git repository (or any of the parent directories): .git" {
            return true
        }
        // Git stops at a mount point when the project is on an external volume.
        let lines = detail.components(separatedBy: "\n")
        return lines.count == 2
            && lines[0].hasPrefix("fatal: not a git repository (or any parent up to mount point /")
            && lines[0].hasSuffix(")")
            && lines[1] == "Stopping at filesystem boundary (GIT_DISCOVERY_ACROSS_FILESYSTEM not set)."
    }
}
