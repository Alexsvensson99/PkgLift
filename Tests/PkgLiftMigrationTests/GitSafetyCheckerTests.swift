import Foundation
import XCTest
@testable import PkgLiftMigration

final class GitSafetyCheckerTests: XCTestCase {
    func testNonGitDirectoryIsIntentionallyAllowed() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try GitSafetyChecker().check(directory: directory)

        XCTAssertFalse(result.isRepository)
        XCTAssertTrue(result.isClean)
        XCTAssertTrue(result.changedFiles.isEmpty)
    }

    func testCleanTemporaryRepository() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet"], in: directory)

        let result = try GitSafetyChecker().check(directory: directory)

        XCTAssertTrue(result.isRepository)
        XCTAssertTrue(result.isClean)
    }

    func testDirtyTemporaryRepositoryReportsChangedFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet"], in: directory)
        try "pod 'Alamofire'".write(
            to: directory.appendingPathComponent("Podfile"),
            atomically: true,
            encoding: .utf8
        )

        let result = try GitSafetyChecker().check(directory: directory)

        XCTAssertTrue(result.isRepository)
        XCTAssertFalse(result.isClean)
        XCTAssertEqual(result.changedFiles, ["Podfile"])
    }

    func testStatusIncludesUntrackedFilesHiddenByGitConfig() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet"], in: directory)
        try runGit(["config", "--local", "status.showUntrackedFiles", "no"], in: directory)
        let state = directory.appendingPathComponent(".pkglift")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        try Data("reviewed plan".utf8).write(to: state.appendingPathComponent("plan.json"))
        try Data("unrelated notes".utf8).write(to: state.appendingPathComponent("notes.txt"))

        let result = try GitSafetyChecker().check(directory: directory)
        XCTAssertFalse(result.isClean)
        XCTAssertEqual(Set(result.changedFiles), [".pkglift/plan.json", ".pkglift/notes.txt"])
    }

    func testStatusStillHonorsExplicitIgnoreForOnlyTheGeneratedPlan() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet"], in: directory)
        let excludes = directory.appendingPathComponent(".git/info/exclude")
        try Data("/.pkglift/plan.json\n".utf8).write(to: excludes)
        let state = directory.appendingPathComponent(".pkglift")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        try Data("reviewed plan".utf8).write(to: state.appendingPathComponent("plan.json"))
        XCTAssertTrue(try GitSafetyChecker().check(directory: directory).isClean)
        try Data("unrelated notes".utf8).write(to: state.appendingPathComponent("notes.txt"))
        XCTAssertEqual(try GitSafetyChecker().check(directory: directory).changedFiles, [".pkglift/notes.txt"])
    }

    func testStatusIncludesDirtySubmoduleHiddenByRepositoryConfig() throws {
        let directory = try makeTemporaryDirectory()
        let module = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { try? FileManager.default.removeItem(at: module) }
        try runGit(["init", "--quiet"], in: directory)
        try runGit(["init", "--quiet"], in: module)
        try Data("source".utf8).write(to: module.appendingPathComponent("source.txt"))
        try runGit(["add", "--", "source.txt"], in: module)
        try commit(in: module)
        try runGit(["-c", "protocol.file.allow=always", "submodule", "add", "--quiet", "--", module.path, "Vendor"], in: directory)
        try commit(in: directory)
        try runGit(["config", "--local", "submodule.Vendor.ignore", "all"], in: directory)
        try Data("edited source".utf8).write(to: directory.appendingPathComponent("Vendor/source.txt"))

        let result = try GitSafetyChecker().check(directory: directory)
        XCTAssertFalse(result.isClean)
        XCTAssertEqual(result.changedFiles, ["Vendor"])
    }

    func testStatusDoesNotWriteOptionalIndexRefresh() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try runGit(["init", "--quiet"], in: directory)
        let file = directory.appendingPathComponent("Podfile")
        try Data("pod 'Alamofire'".utf8).write(to: file)
        try runGit(["add", "--", "Podfile"], in: directory)
        try commit(in: directory)
        let index = directory.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file.path)

        XCTAssertTrue(try GitSafetyChecker().check(directory: directory).isClean)
        XCTAssertEqual(try Data(contentsOf: index), before)
    }

    private func commit(in directory: URL) throws {
        try runGit([
            "-c", "user.name=PkgLift Tests", "-c", "user.email=pkglift-tests@example.invalid",
            "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "-m", "Fixture",
        ], in: directory)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PkgLiftGitSafety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func runGit(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
