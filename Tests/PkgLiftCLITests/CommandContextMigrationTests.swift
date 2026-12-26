import Darwin
import Dispatch
import Foundation
import PathKit
import XCTest
import XcodeProj
import PkgLiftCore
import PkgLiftMigration
import PkgLiftXcode
@testable import PkgLiftCLI

final class CommandContextMigrationTests: XCTestCase {
    private static let childApplyArgumentsEnvironment = "PKGLIFT_TEST_APPLY_ARGUMENTS_JSON"

    /// This is deliberately a normal no-op in the suite. Parent cases select
    /// it explicitly in a fresh XCTest process so each successful apply owns
    /// its signal handlers for the lifetime of that process.
    func testChildProcessRunsConfiguredApply() async throws {
        guard let encodedArguments = ProcessInfo.processInfo.environment[
            Self.childApplyArgumentsEnvironment
        ], let arguments = try? JSONDecoder().decode(
            [String].self,
            from: Data(encodedArguments.utf8)
        ) else {
            return
        }

        var command = try MigrateCommand.parse(arguments)
        try await command.run()
    }

    func testMixedDeclarationFormsApplyAndVerifyWithoutSelectingBackupProject() async throws {
        let original = "target 'App' do\n  pod 'Alamofire'\n  pod('Alamofire')\n  pod\t'Alamofire'\nend\n"
        let fixture = try makeFixture(
            podfile: original,
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path]
        var plan = try PlanCommand.parse(arguments)
        try await plan.run()
        try runApplyInFreshXCTestProcess(arguments + ["--apply"])
        let podfile = fixture.root.appendingPathComponent("Podfile")
        XCTAssertEqual(try String(contentsOf: podfile, encoding: .utf8), "target 'App' do\nend\n")
        XCTAssertEqual(
            try String(contentsOf: fixture.root.appendingPathComponent(".pkglift/backup/Podfile"), encoding: .utf8),
            original
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(".pkglift/migration-in-progress").path))
        var analyze = try AnalyzeCommand.parse(arguments)
        try await analyze.run()
        var verify = try VerifyCommand.parse(arguments)
        try await verify.run()
    }

    func testPlanDryRunApplyAndVerifyEndToEndInNonGitProject() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]

        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()
        let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
        let planData = try Data(contentsOf: planURL)
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: planData))

        let podfile = fixture.root.appendingPathComponent("Podfile")
        let beforeDryRun = try String(contentsOf: podfile)
        var dryRun = try MigrateCommand.parse(arguments)
        try await dryRun.run()
        XCTAssertEqual(try String(contentsOf: podfile), beforeDryRun)

        try runApplyInFreshXCTestProcess(arguments + ["--apply"])
        XCTAssertFalse(try String(contentsOf: podfile).contains("pod 'Alamofire'"))
        let analysis = try XcodeProjectAnalyzer().analyzeProject(at: fixture.project.path)
        XCTAssertEqual(analysis.swiftPMState.packages.count, 1)
        XCTAssertEqual(analysis.swiftPMState.packages[0].linkedProducts, [
            LinkedProduct(productName: "Alamofire", targetName: "App")
        ])

        var verify = try VerifyCommand.parse(arguments)
        try await verify.run()
    }

    func testEditCheckKeepsFilesAndPlanUnchanged() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\n  pod 'UnmappedPod'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\n  - UnmappedPod (1.0.0)\nDEPENDENCIES:\n  - Alamofire\n  - UnmappedPod\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let args = ["--path", fixture.root.path, "--project", fixture.project.path]
        var plan = try PlanCommand.parse(args)
        try await plan.run()

        let state = fixture.root.appendingPathComponent(".pkglift")
        let files = [
            fixture.root.appendingPathComponent("Podfile"),
            fixture.root.appendingPathComponent("Podfile.lock"),
            fixture.project.appendingPathComponent("project.pbxproj"),
            state.appendingPathComponent("plan.json"),
        ]
        let before = try files.map { try Data(contentsOf: $0) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode(MigrationPlan.self, from: try Data(contentsOf: files[3]))
        XCTAssertEqual(saved.autoEntries.map(\.podName), ["Alamofire"])
        XCTAssertEqual(saved.unknownEntries.map(\.podName), ["UnmappedPod"])

        var command = try MigrateCommand.parse(args + ["--check-edits"])
        try await command.run()

        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["plan.json"])
    }

    func testProductPlatformFiltersAreCheckedBeforeAnyMigrationWrite() async throws {
        let ios = "iphoneos iphonesimulator"
        let cases: [(single: String?, multiple: [String]?, platforms: String, allowed: Bool)] = [
            ("tvos", nil, ios, false),
            (nil, ["tvos"], ios, false),
            ("ios", nil, ios + " appletvos", false),
            ("ios", nil, ios, true),
            (nil, ["tvos", "ios"], ios, true),
            (nil, nil, ios, true),
        ]
        for (single, multiple, platforms, allowed) in cases {
            let fixture = try makeFixture(
                podfile: "target 'App' do\n  pod 'KeychainAccess'\n  pod 'UnmappedPod'\nend\n",
                lockfile: "PODS:\n  - KeychainAccess (4.2.2)\n  - UnmappedPod (1.0)\nDEPENDENCIES:\n  - KeychainAccess\n  - UnmappedPod\n",
                targetNames: ["App"]
            )
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let repo = "https://github.com/kishikawakatsumi/KeychainAccess"
            let editor = XcodeProjectEditor()
            try editor.addSwiftPMPackage(repositoryURL: repo, requirement: .exact("4.2.2"), to: fixture.project.path)
            try editor.linkSwiftPMProduct(productName: "KeychainAccess", toTarget: "App", repositoryURL: repo, in: fixture.project.path)
            let project = try XcodeProj(pathString: fixture.project.path)
            let target = try XCTUnwrap(project.pbxproj.nativeTargets.first)
            let configuration = try XCTUnwrap(target.buildConfigurationList?.buildConfigurations.first)
            configuration.buildSettings = [
                "SDKROOT": "iphoneos", "IPHONEOS_DEPLOYMENT_TARGET": "15.0", "SUPPORTED_PLATFORMS": .string(platforms),
            ]
            let phase = try XCTUnwrap(try target.frameworksBuildPhase())
            let file = try XCTUnwrap(phase.files?.first)
            file.platformFilter = single
            file.platformFilters = multiple
            try project.writePBXProj(path: Path(fixture.project.path), override: true, outputSettings: PBXOutputSettings())

            let args = ["--path", fixture.root.path, "--project", fixture.project.path]
            var plan = try PlanCommand.parse(args)
            try await plan.run()
            let state = fixture.root.appendingPathComponent(".pkglift")
            let podfile = fixture.root.appendingPathComponent("Podfile")
            let saved = state.appendingPathComponent("plan.json")
            let files = [
                podfile, fixture.root.appendingPathComponent("Podfile.lock"),
                fixture.project.appendingPathComponent("project.pbxproj"), saved,
            ]
            let before = try files.map { try Data(contentsOf: $0) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(MigrationPlan.self, from: Data(contentsOf: saved))
            XCTAssertEqual(decoded.autoEntries.map(\.podName), ["KeychainAccess"])
            var check = try MigrateCommand.parse(args + ["--check-edits"])
            if allowed {
                try await check.run()
                XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["plan.json"])
                try runApplyInFreshXCTestProcess(args + ["--apply"])
                XCTAssertEqual(try String(contentsOf: podfile, encoding: .utf8), "target 'App' do\n  pod 'UnmappedPod'\nend\n")
                var verify = try VerifyCommand.parse(args)
                try await verify.run()
                continue
            }
            let context = try await CommandContext.load(from: CommonOptions.parse(args))
            let prepared = try MigrationPlanPreflight().prepare(
                plan: decoded,
                currentPlan: context.buildMigrationPlan(),
                availableTargetInfos: try XCTUnwrap(context.xcodeAnalysis?.projectInfo.targets)
            )
            do {
                try await check.run()
                XCTFail("A platform filter must cover the entire target")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("platform"), error.localizedDescription)
            }
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["plan.json"])

            var stages: [MigrationStage] = []
            XCTAssertThrowsError(try MigrationEngine().execute(
                prepared: prepared, podfileURL: podfile, projectPath: fixture.project.path,
                backupDir: state.appendingPathComponent("backup"), checkpoint: { stages.append($0) }
            )) { error in
                XCTAssertTrue(error.localizedDescription.contains("platform"), error.localizedDescription)
            }
            XCTAssertTrue(stages.isEmpty)
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["plan.json"])
        }
    }

    func testEditCheckRejectsStalePlansWithoutWriting() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let args = ["--path", fixture.root.path, "--project", fixture.project.path]
        var plan = try PlanCommand.parse(args)
        try await plan.run()

        let state = fixture.root.appendingPathComponent(".pkglift")
        let saved = state.appendingPathComponent("plan.json")
        let planBefore = try Data(contentsOf: saved)
        let lockfile = fixture.root.appendingPathComponent("Podfile.lock")
        let latest = Data("PODS:\n  - Alamofire (5.1.0)\nDEPENDENCIES:\n  - Alamofire\n".utf8)
        try latest.write(to: lockfile)
        var command = try MigrateCommand.parse(args + ["--check-edits"])
        do {
            try await command.run()
            XCTFail("Expected stale plan refusal")
        } catch {
            XCTAssertEqual(error as? MigrationPlanPreflightError, .staleAutoEntry(dependency: "Alamofire"))
        }
        XCTAssertEqual(try Data(contentsOf: saved), planBefore)
        XCTAssertEqual(try Data(contentsOf: lockfile), latest)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["plan.json"])
    }

    func testEditCheckRejectsDifferentProjectWithIdenticalTargetNames() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var plan = try PlanCommand.parse(["--path", fixture.root.path, "--project", fixture.project.path])
        try await plan.run()

        let other = fixture.root.appendingPathComponent("Other.xcodeproj")
        try FileManager.default.copyItem(at: fixture.project, to: other)
        var command = try MigrateCommand.parse(["--path", fixture.root.path, "--project", other.path, "--check-edits"])
        do {
            try await command.run()
            XCTFail("Expected a project-selection refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Regenerate the plan for this project"), "\(error)")
        }
        let state = fixture.root.appendingPathComponent(".pkglift")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), ["plan.json"])
    }

    func testPortablePlanOutputRetainsFullExecutableSavedPlan() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]

        var planCommand = try PlanCommand.parse(arguments + ["--portable-json"])
        try await planCommand.run()

        let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
        let savedData = try Data(contentsOf: planURL)
        let savedJSON = try XCTUnwrap(String(data: savedData, encoding: .utf8))
        let savedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: savedData) as? [String: Any]
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let savedPlan = try decoder.decode(MigrationPlan.self, from: savedData)

        XCTAssertEqual(savedPlan.projectPath, fixture.project.path)
        XCTAssertEqual(savedPlan.autoEntries.count, 1)
        XCTAssertEqual(savedObject["projectPath"] as? String, fixture.project.path)
        XCTAssertFalse(savedJSON.contains("portableOutput"))
        XCTAssertFalse(savedJSON.contains(PortableJSON.redactedPath))

        var dryRun = try MigrateCommand.parse(arguments)
        try await dryRun.run()
    }

    func testApplyStopsBeforeWritesWhenSubmoduleMetadataIsBroken() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        let root = fixture.root
        defer { try? FileManager.default.removeItem(at: root) }
        let args = ["--path", root.path, "--project", fixture.project.path]
        var plan = try PlanCommand.parse(args)
        try await plan.run()

        try runGit(["init", "--quiet"], in: root)
        try runGit(["add", "--", "Podfile"], in: root)
        try runGit([
            "-c", "user.name=PkgLift Tests", "-c", "user.email=pkglift-tests@example.invalid",
            "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Fixture",
        ], in: root)
        let head = try ProcessRunner().run(
            executable: "/usr/bin/git", arguments: ["-C", root.path, "rev-parse", "HEAD"]
        )
        XCTAssertTrue(head.succeeded)
        try runGit(["update-index", "--add", "--cacheinfo", "160000,\(head.trimmedStdout),Vendor"], in: root)
        try runGit(["config", "--local", "submodule.Vendor.ignore", "all"], in: root)
        let vendor = root.appendingPathComponent("Vendor")
        try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: false)
        try Data("gitdir: ../.git/modules/missing\n".utf8).write(to: vendor.appendingPathComponent(".git"))

        let files = [
            root.appendingPathComponent("Podfile"), root.appendingPathComponent(".pkglift/plan.json"),
            fixture.project.appendingPathComponent("project.pbxproj"),
        ]
        let before = try files.map { try Data(contentsOf: $0) }
        var apply = try MigrateCommand.parse(args + ["--apply"])
        do {
            try await apply.run()
            XCTFail("An indeterminate Git status must stop apply")
        } catch GitSafetyError.statusFailed {
            // Expected even when Git is configured to hide changes under Vendor.
        }
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".pkglift/backup").path))
    }

    func testDirtyGitProjectRefusesBeforeMutationAndAllowDirtyOverrides() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]
        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()
        try runGit(["init", "--quiet"], in: fixture.root)
        try runGit(["config", "user.email", "pkglift-tests@example.invalid"], in: fixture.root)
        try runGit(["config", "user.name", "PkgLift Tests"], in: fixture.root)
        try runGit(["add", "."], in: fixture.root)
        try runGit(["commit", "--quiet", "-m", "fixture"], in: fixture.root)
        let podfile = fixture.root.appendingPathComponent("Podfile")
        try "\n# local change".append(to: podfile)
        let beforeRefusal = try String(contentsOf: podfile)

        var refused = try MigrateCommand.parse(arguments + ["--apply"])
        do {
            try await refused.run()
            XCTFail("Expected dirty repository refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("uncommitted"))
        }
        XCTAssertEqual(try String(contentsOf: podfile), beforeRefusal)

        try runApplyInFreshXCTestProcess(arguments + ["--apply", "--allow-dirty"])
        XCTAssertFalse(try String(contentsOf: podfile).contains("pod 'Alamofire'"))
    }

    func testApplyRefusesWhenSavedAutoPlanNoLongerMatchesCurrentPodfile() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]
        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()

        let podfile = fixture.root.appendingPathComponent("Podfile")
        let changedPodfile = "target 'App' do\n  pod 'Alamofire' if ENV['USE_ALAMOFIRE']\nend\n"
        try changedPodfile.write(to: podfile, atomically: true, encoding: .utf8)

        var apply = try MigrateCommand.parse(arguments + ["--apply"])
        do {
            try await apply.run()
            XCTFail("Expected stale plan refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("saved plan no longer matches"))
            XCTAssertTrue(error.localizedDescription.contains("Regenerate"))
        }

        XCTAssertEqual(try String(contentsOf: podfile), changedPodfile)
        let analysis = try XcodeProjectAnalyzer().analyzeProject(at: fixture.project.path)
        XCTAssertTrue(analysis.swiftPMState.packages.isEmpty)
    }

    func testExistingPackageRequirementConflictPlansReviewAndApplyDoesNotMutateInputs() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sourceURL = fixture.root.appendingPathComponent("AppSource0")
        try Data("import Foundation\nlet fixtureValue = 1\n".utf8).write(to: sourceURL)

        let editor = XcodeProjectEditor()
        try editor.addSwiftPMPackage(
            repositoryURL: "https://github.com/Alamofire/Alamofire.git/",
            requirement: .from("5.0.0"),
            to: fixture.project.path
        )
        try editor.linkSwiftPMProduct(
            productName: "Alamofire",
            toTarget: "App",
            repositoryURL: "https://github.com/Alamofire/Alamofire",
            in: fixture.project.path
        )

        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]
        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()

        let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let plan = try decoder.decode(MigrationPlan.self, from: Data(contentsOf: planURL))
        let entry = try XCTUnwrap(plan.entries.first)
        XCTAssertEqual(entry.classification, .review)
        XCTAssertTrue(try XCTUnwrap(entry.reasonDetails).contains {
            $0.code == .existingPackageRequirementConflict
        })
        XCTAssertTrue(entry.actions.allSatisfy { action in
            if case .manual = action { return true }
            return false
        })

        let podfileURL = fixture.root.appendingPathComponent("Podfile")
        let lockfileURL = fixture.root.appendingPathComponent("Podfile.lock")
        let projectFileURL = fixture.project.appendingPathComponent("project.pbxproj")
        let podfileBefore = try Data(contentsOf: podfileURL)
        let lockfileBefore = try Data(contentsOf: lockfileURL)
        let projectBefore = try Data(contentsOf: projectFileURL)
        let sourceBefore = try Data(contentsOf: sourceURL)
        let planBefore = try Data(contentsOf: planURL)

        var apply = try MigrateCommand.parse(arguments + ["--apply"])
        try await apply.run()

        XCTAssertEqual(try Data(contentsOf: podfileURL), podfileBefore)
        XCTAssertEqual(try Data(contentsOf: lockfileURL), lockfileBefore)
        XCTAssertEqual(try Data(contentsOf: projectFileURL), projectBefore)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBefore)
        XCTAssertEqual(try Data(contentsOf: planURL), planBefore)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".pkglift/migration-in-progress").path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".pkglift/backup").path
            )
        )
    }

    func testApplyRefusesWhenExistingPackageRequirementConflictsWithSavedAutoPlan() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sourceURL = fixture.root.appendingPathComponent("AppSource0")
        try Data("import Foundation\nlet fixtureValue = 1\n".utf8).write(to: sourceURL)
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]

        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()
        let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let savedPlan = try decoder.decode(MigrationPlan.self, from: Data(contentsOf: planURL))
        XCTAssertEqual(savedPlan.autoEntries.map(\.podName), ["Alamofire"])

        let editor = XcodeProjectEditor()
        try editor.addSwiftPMPackage(
            repositoryURL: "https://github.com/Alamofire/Alamofire.git/",
            requirement: .from("5.0.0"),
            to: fixture.project.path
        )
        try editor.linkSwiftPMProduct(
            productName: "Alamofire",
            toTarget: "App",
            repositoryURL: "https://github.com/Alamofire/Alamofire",
            in: fixture.project.path
        )

        let currentOptions = try CommonOptions.parse(arguments)
        let currentContext = try await CommandContext.load(from: currentOptions)
        let currentEntry = try XCTUnwrap(currentContext.buildMigrationPlan().entries.first)
        XCTAssertEqual(currentEntry.classification, .review)
        XCTAssertTrue(try XCTUnwrap(currentEntry.reasonDetails).contains {
            $0.code == .existingPackageRequirementConflict
        })

        let podfileURL = fixture.root.appendingPathComponent("Podfile")
        let lockfileURL = fixture.root.appendingPathComponent("Podfile.lock")
        let projectFileURL = fixture.project.appendingPathComponent("project.pbxproj")
        let podfileBefore = try Data(contentsOf: podfileURL)
        let lockfileBefore = try Data(contentsOf: lockfileURL)
        let projectBefore = try Data(contentsOf: projectFileURL)
        let sourceBefore = try Data(contentsOf: sourceURL)
        let planBefore = try Data(contentsOf: planURL)

        var apply = try MigrateCommand.parse(arguments + ["--apply"])
        do {
            try await apply.run()
            XCTFail("Expected stale AUTO plan refusal")
        } catch let error as MigrationPlanPreflightError {
            XCTAssertEqual(error, .staleAutoEntry(dependency: "Alamofire"))
        } catch {
            XCTFail("Unexpected stale AUTO plan error: \(error)")
        }

        XCTAssertEqual(try Data(contentsOf: podfileURL), podfileBefore)
        XCTAssertEqual(try Data(contentsOf: lockfileURL), lockfileBefore)
        XCTAssertEqual(try Data(contentsOf: projectFileURL), projectBefore)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBefore)
        XCTAssertEqual(try Data(contentsOf: planURL), planBefore)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".pkglift/migration-in-progress").path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(".pkglift/backup").path
            )
        )
    }

    func testApplyRefusesConflictingDuplicateExistingPackageRequirementsInEitherOrder() async throws {
        let requirementOrders: [[XCRemoteSwiftPackageReference.VersionRequirement?]] = [
            [.exact("5.0.0"), .branch("develop")],
            [.branch("develop"), .exact("5.0.0")],
        ]

        for requirements in requirementOrders {
            let fixture = try makeFixture(
                podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
                lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
                targetNames: ["App"]
            )
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let sourceURL = fixture.root.appendingPathComponent("AppSource0")
            try Data("import Foundation\nlet fixtureValue = 1\n".utf8).write(to: sourceURL)
            let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]

            var planCommand = try PlanCommand.parse(arguments)
            try await planCommand.run()
            let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let savedPlan = try decoder.decode(MigrationPlan.self, from: Data(contentsOf: planURL))
            XCTAssertEqual(savedPlan.autoEntries.map(\.podName), ["Alamofire"])

            try addExistingSwiftPMPackages(
                repositoryURL: "https://github.com/Alamofire/Alamofire.git/",
                requirements: requirements,
                to: fixture.project
            )

            let currentOptions = try CommonOptions.parse(arguments)
            let currentContext = try await CommandContext.load(from: currentOptions)
            let currentEntry = try XCTUnwrap(currentContext.buildMigrationPlan().entries.first)
            XCTAssertEqual(currentEntry.classification, .review)
            XCTAssertTrue(try XCTUnwrap(currentEntry.reasonDetails).contains {
                $0.code == .existingPackageRequirementConflict
            })

            let podfileURL = fixture.root.appendingPathComponent("Podfile")
            let lockfileURL = fixture.root.appendingPathComponent("Podfile.lock")
            let projectFileURL = fixture.project.appendingPathComponent("project.pbxproj")
            let podfileBefore = try Data(contentsOf: podfileURL)
            let lockfileBefore = try Data(contentsOf: lockfileURL)
            let projectBefore = try Data(contentsOf: projectFileURL)
            let sourceBefore = try Data(contentsOf: sourceURL)
            let planBefore = try Data(contentsOf: planURL)

            var apply = try MigrateCommand.parse(arguments + ["--apply"])
            do {
                try await apply.run()
                XCTFail("Expected stale AUTO plan refusal")
            } catch let error as MigrationPlanPreflightError {
                XCTAssertEqual(error, .staleAutoEntry(dependency: "Alamofire"))
            } catch {
                XCTFail("Unexpected stale AUTO plan error: \(error)")
            }

            XCTAssertEqual(try Data(contentsOf: podfileURL), podfileBefore)
            XCTAssertEqual(try Data(contentsOf: lockfileURL), lockfileBefore)
            XCTAssertEqual(try Data(contentsOf: projectFileURL), projectBefore)
            XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBefore)
            XCTAssertEqual(try Data(contentsOf: planURL), planBefore)
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.root.appendingPathComponent(".pkglift/migration-in-progress").path
                )
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.root.appendingPathComponent(".pkglift/backup").path
                )
            )
        }
    }

    func testApplyRefusesUnsupportedSchemaAndDifferentPkgLiftVersionBeforeMutation() async throws {
        for mutation in PlanContractMutation.allCases {
            let fixture = try makeFixture(
                podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
                lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
                targetNames: ["App"]
            )
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]

            var planCommand = try PlanCommand.parse(arguments)
            try await planCommand.run()

            let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
            var planObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: planURL)) as? [String: Any]
            )
            let entries = try XCTUnwrap(planObject["entries"] as? [[String: Any]])
            XCTAssertEqual(entries.count, 1)
            let entry = try XCTUnwrap(entries.first)
            XCTAssertEqual(entry["classification"] as? String, "AUTO")
            mutation.apply(to: &planObject)
            let mutatedPlan = try JSONSerialization.data(
                withJSONObject: planObject,
                options: [.prettyPrinted, .sortedKeys]
            )
            try mutatedPlan.write(to: planURL, options: .atomic)

            let podfileURL = fixture.root.appendingPathComponent("Podfile")
            let projectFileURL = fixture.project.appendingPathComponent("project.pbxproj")
            let podfileBefore = try Data(contentsOf: podfileURL)
            let projectBefore = try Data(contentsOf: projectFileURL)
            let planBefore = try Data(contentsOf: planURL)

            var apply = try MigrateCommand.parse(arguments + ["--apply"])
            do {
                try await apply.run()
                XCTFail("Expected \(mutation.description) preflight refusal")
            } catch let error as MigrationPlanPreflightError {
                XCTAssertEqual(error, mutation.expected)
            } catch {
                XCTFail("Unexpected \(mutation.description) error: \(error)")
            }

            XCTAssertEqual(try Data(contentsOf: podfileURL), podfileBefore)
            XCTAssertEqual(try Data(contentsOf: projectFileURL), projectBefore)
            XCTAssertEqual(try Data(contentsOf: planURL), planBefore)
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.root.appendingPathComponent(".pkglift/migration-in-progress").path
                )
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: fixture.root.appendingPathComponent(".pkglift/backup").path
                )
            )
        }
    }

    func testApplyRefusesWhenSavedAutoTargetAttributionHasChanged() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App", "Widget"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]
        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()

        let podfile = fixture.root.appendingPathComponent("Podfile")
        let changedPodfile = "target 'Widget' do\n  pod 'Alamofire'\nend\n"
        try changedPodfile.write(to: podfile, atomically: true, encoding: .utf8)

        var apply = try MigrateCommand.parse(arguments + ["--apply"])
        do {
            try await apply.run()
            XCTFail("Expected stale target-attribution refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("saved plan no longer matches"))
        }

        XCTAssertEqual(try String(contentsOf: podfile), changedPodfile)
        let analysis = try XcodeProjectAnalyzer().analyzeProject(at: fixture.project.path)
        XCTAssertTrue(analysis.swiftPMState.packages.isEmpty)
    }

    func testLockfileVersionAndPodfileTargetReachExecutableAutoPlan() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: """
            PODS:
              - Alamofire (5.0.0)
            DEPENDENCIES:
              - Alamofire
            """,
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let plan = context.buildMigrationPlan()
        let entry = try XCTUnwrap(plan.entries.first)

        XCTAssertEqual(entry.currentVersion, "5.0.0")
        XCTAssertEqual(entry.targetName, "App")
        XCTAssertEqual(entry.classification, .auto)
        XCTAssertEqual(entry.packageCandidate?.supportedConsumerLanguages, [.swift])
        XCTAssertEqual(
            entry.targetSourceProfile,
            TargetSourceProfile(languages: [.swift], completeness: .complete)
        )
        XCTAssertEqual(entry.actions, [
            .removePod(name: "Alamofire"),
            .addSwiftPackage(
                repositoryURL: "https://github.com/Alamofire/Alamofire",
                requirement: .exact("5.0.0")
            ),
            .linkProduct(
                repositoryURL: "https://github.com/Alamofire/Alamofire",
                productName: "Alamofire",
                targetName: "App"
            ),
        ])
    }

    func testMixedSwiftObjectiveCTargetIsAutoOnlyWithMatchingRegistryEvidence() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'SDWebImage'\nend\n",
            lockfile: "PODS:\n  - SDWebImage (5.18.1)\nDEPENDENCIES:\n  - SDWebImage\n",
            targetNames: ["App"],
            targetSourceFileTypes: [
                "App": ["sourcecode.swift", "sourcecode.c.objc"],
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let entry = try XCTUnwrap(context.buildMigrationPlan().entries.first)

        XCTAssertEqual(entry.classification, .auto)
        XCTAssertEqual(entry.packageCandidate?.supportedConsumerLanguages, [.swift, .objectiveC])
        XCTAssertEqual(
            entry.targetSourceProfile,
            TargetSourceProfile(
                languages: [.swift, .objectiveC],
                completeness: .complete,
                headerImports: .clear
            )
        )
    }

    func testFlatHeaderImportIsReviewWithoutActionsAndDoesNotAffectSibling() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'SDWebImage'\nend\ntarget 'Other' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - SDWebImage (5.8.4)\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - SDWebImage\n  - Alamofire\n",
            targetNames: ["App", "Other"],
            targetSourceFileTypes: ["App": ["sourcecode.c.objc"]]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // Exact public import form from the failing ZBNetworking consumer.
        try "#import <SDImageCache.h>\n".write(
            to: fixture.root.appendingPathComponent("AppSource0"), atomically: true, encoding: .utf8
        )
        let context = try await CommandContext.load(from: CommonOptions.parse([
            "--path", fixture.root.path, "--project", fixture.project.path,
        ]))
        let plan = context.buildMigrationPlan()
        let entry = try XCTUnwrap(plan.entries.first { $0.podName == "SDWebImage" })
        XCTAssertEqual(entry.classification, .review)
        XCTAssertTrue(entry.actions.allSatisfy { if case .manual = $0 { true } else { false } })
        XCTAssertEqual(entry.targetSourceProfile?.headerImports, .requiresReview)
        XCTAssertTrue(entry.reasonDetails?.contains { $0.code == .targetHeaderImportsRequireReview } == true)
        XCTAssertEqual(plan.autoEntries.map(\.podName), ["Alamofire"])
    }

    func testChangedHeaderImportRefusesSavedAutoPlanBeforeWrites() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'SDWebImage'\nend\n",
            lockfile: "PODS:\n  - SDWebImage (5.8.4)\nDEPENDENCIES:\n  - SDWebImage\n",
            targetNames: ["App"],
            targetSourceFileTypes: ["App": ["sourcecode.c.objc"]]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = fixture.root.appendingPathComponent("AppSource0")
        try "#import <SDWebImage/SDWebImage.h>\n".write(to: source, atomically: true, encoding: .utf8)
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]
        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode(MigrationPlan.self, from:
            Data(contentsOf: fixture.root.appendingPathComponent(".pkglift/plan.json"))
        )
        XCTAssertEqual(saved.autoEntries.map(\.podName), ["SDWebImage"])
        try "#import <SDImageCache.h>\n".write(to: source, atomically: true, encoding: .utf8)
        let podfile = fixture.root.appendingPathComponent("Podfile")
        let project = fixture.project.appendingPathComponent("project.pbxproj")
        let beforePodfile = try Data(contentsOf: podfile)
        let beforeProject = try Data(contentsOf: project)
        var apply = try MigrateCommand.parse(arguments + ["--apply"])
        do {
            try await apply.run()
            XCTFail("Changed header imports must invalidate the saved AUTO plan")
        } catch {
            XCTAssertEqual(error as? MigrationPlanPreflightError, .staleAutoEntry(dependency: "SDWebImage"))
        }
        XCTAssertEqual(try Data(contentsOf: podfile), beforePodfile)
        XCTAssertEqual(try Data(contentsOf: project), beforeProject)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(".pkglift/backup").path))
    }

    func testPerFileCompilerLanguageOverrideCannotReachAutoPlan() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'SDWebImage'\nend\n",
            lockfile: "PODS:\n  - SDWebImage (5.18.1)\nDEPENDENCIES:\n  - SDWebImage\n",
            targetNames: ["App"],
            targetSourceFileTypes: [
                "App": ["sourcecode.swift", "sourcecode.c.objc"],
            ],
            targetSourceCompilerFlags: [
                "App": [1: "-x objective-c++"],
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let plan = context.buildMigrationPlan()
        let entry = try XCTUnwrap(plan.entries.first)

        XCTAssertEqual(entry.classification, .review)
        XCTAssertEqual(
            entry.targetSourceProfile,
            TargetSourceProfile(
                languages: [.swift, .objectiveC],
                completeness: .incomplete,
                headerImports: .incomplete
            )
        )
        XCTAssertTrue(entry.reasons.contains("Target source-language profile is incomplete"))
        XCTAssertTrue(plan.autoEntries.isEmpty)
    }

    func testApplyRefusesSavedAutoPlanWithLanguageEvidenceRemoved() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let arguments = ["--path", fixture.root.path, "--project", fixture.project.path]
        var planCommand = try PlanCommand.parse(arguments)
        try await planCommand.run()

        let planURL = fixture.root.appendingPathComponent(".pkglift/plan.json")
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: planURL)) as? [String: Any]
        )
        var entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
        entries[0].removeValue(forKey: "targetSourceProfile")
        var package = try XCTUnwrap(entries[0]["packageCandidate"] as? [String: Any])
        package.removeValue(forKey: "supportedConsumerLanguages")
        entries[0]["packageCandidate"] = package
        object["entries"] = entries
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        ).write(to: planURL, options: .atomic)

        let podfileURL = fixture.root.appendingPathComponent("Podfile")
        let originalPodfile = try String(contentsOf: podfileURL)
        var apply = try MigrateCommand.parse(arguments + ["--apply"])
        do {
            try await apply.run()
            XCTFail("Expected language-evidence preflight refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("consumer-language evidence"))
            XCTAssertTrue(error.localizedDescription.contains("Regenerate"))
        }

        XCTAssertEqual(try String(contentsOf: podfileURL), originalPodfile)
        let analysis = try XcodeProjectAnalyzer().analyzeProject(at: fixture.project.path)
        XCTAssertTrue(analysis.swiftPMState.packages.isEmpty)
    }

    func testNoLockfileVersionIsReviewAndNeverGetsFakeRequirement() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: nil,
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let entry = try XCTUnwrap(context.buildMigrationPlan().entries.first)

        XCTAssertEqual(entry.classification, .review)
        XCTAssertNil(entry.packageCandidate?.versionRequirement)
        XCTAssertFalse(String(describing: entry.actions).contains("0.0.0"))
    }

    func testDependencyDeclaredForTwoTargetsIsReview() async throws {
        let fixture = try makeFixture(
            podfile: """
            target 'App' do
              pod 'Alamofire'
            end
            target 'Widget' do
              pod 'Alamofire'
            end
            """,
            lockfile: """
            PODS:
              - Alamofire (5.0.0)
            DEPENDENCIES:
              - Alamofire
            """,
            targetNames: ["App", "Widget"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let entry = try XCTUnwrap(context.buildMigrationPlan().entries.first)

        XCTAssertEqual(entry.classification, .review)
        XCTAssertNil(entry.targetName)
        XCTAssertEqual(entry.targetAttribution?.status, .multiple)
        XCTAssertEqual(entry.targetAttribution?.targets, ["App", "Widget"])
        XCTAssertFalse(entry.actions.contains { action in
            if case .addSwiftPackage = action { return true }
            return false
        })
    }

    func testBasePodDoesNotInheritArbitrarySubspecMapping() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Firebase'\nend\n",
            lockfile: "PODS:\n  - Firebase (12.0.0)\nDEPENDENCIES:\n  - Firebase\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let entry = try XCTUnwrap(context.buildMigrationPlan().entries.first)

        XCTAssertEqual(entry.classification, .unknown)
        XCTAssertNil(entry.packageCandidate)
        XCTAssertFalse(entry.actions.contains { action in
            if case .addSwiftPackage = action { return true }
            return false
        })
    }

    func testTransitiveSubspecDoesNotInheritBasePodMapping() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'SDWebImage'\nend\n",
            lockfile: """
            PODS:
              - SDWebImage (5.18.1):
                - SDWebImage/Core (= 5.18.1)
              - SDWebImage/Core (5.18.1)
            DEPENDENCIES:
              - SDWebImage
            """,
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let analysis = context.buildProjectAnalysis()
        let base = try XCTUnwrap(analysis.candidates.first { $0.pod.name == "SDWebImage" })
        let core = try XCTUnwrap(analysis.candidates.first { $0.pod.name == "SDWebImage/Core" })

        XCTAssertEqual(base.classification, .auto)
        XCTAssertTrue(base.pod.isDirect)
        XCTAssertEqual(core.classification, .unknown)
        XCTAssertFalse(core.pod.isDirect)
        XCTAssertNil(core.packageCandidate)

        let plan = context.buildMigrationPlan()
        XCTAssertEqual(plan.entries.map(\.podName), ["SDWebImage"])
    }

    func testDenyConfigurationPreventsAutoPlan() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try "schemaVersion: 1\nmigration:\n  deny: [Alamofire]\n".write(
            to: fixture.root.appendingPathComponent(".pkglift.yml"),
            atomically: true,
            encoding: .utf8
        )
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let entry = try XCTUnwrap(context.buildMigrationPlan().entries.first)

        XCTAssertEqual(entry.classification, .blocked)
        XCTAssertFalse(entry.actions.contains { action in
            if case .addSwiftPackage = action { return true }
            return false
        })
    }

    func testConfirmedCarthageMetadataCreatesProjectIssueAndPreventsAuto() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try Data([0xFF]).write(to: fixture.root.appendingPathComponent("Cartfile"))
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let plan = context.buildMigrationPlan()
        let analysis = context.buildProjectAnalysis()
        let entry = try XCTUnwrap(plan.entries.first)

        XCTAssertEqual(entry.classification, .review)
        XCTAssertTrue(entry.reasons.contains(ProjectIntegration.carthage.reviewReason))
        XCTAssertTrue(entry.actions.allSatisfy { action in
            if case .manual = action { return true }
            return false
        })
        XCTAssertEqual(analysis.detectedIntegrations, [.carthage])
        XCTAssertTrue(plan.issues.contains {
            $0.dependency == nil && $0.message == ProjectIntegration.carthage.reviewReason
        })
    }

    func testInvalidConfigurationIsNotSilentlyIgnored() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: nil,
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try "schemaVersion: 99\n".write(
            to: fixture.root.appendingPathComponent(".pkglift.yml"),
            atomically: true,
            encoding: .utf8
        )
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        do {
            _ = try await CommandContext.load(from: options)
            XCTFail("Expected invalid configuration to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("schema version"))
        }
    }

    func testMissingConfiguredRegistryPathIsNotSilentlyIgnored() async throws {
        let fixture = try makeFixture(
            podfile: "target 'App' do\n  pod 'Alamofire'\nend\n",
            lockfile: "PODS:\n  - Alamofire (5.0.0)\nDEPENDENCIES:\n  - Alamofire\n",
            targetNames: ["App"]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try """
        schemaVersion: 1
        registry:
          additionalPaths: [MissingRegistry]
        """.write(
            to: fixture.root.appendingPathComponent(".pkglift.yml"),
            atomically: true,
            encoding: .utf8
        )
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        do {
            _ = try await CommandContext.load(from: options)
            XCTFail("Expected the missing configured registry path to fail before bundled fallback")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "Invalid registry path: "
                    + fixture.root.appendingPathComponent("MissingRegistry").path
            )
        }
    }

    func testBarkLikeCountsOriginsTargetsAndReasonsAreConsistent() async throws {
        let fixture = try makeFixture(
            podfile: Self.barkLikePodfile,
            lockfile: Self.barkLikeLockfile,
            targetNames: [
                "WidgetExtension",
                "NotificationServiceExtension",
                "AppTests",
                "App",
            ]
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let options = try CommonOptions.parse([
            "--path", fixture.root.path,
            "--project", fixture.project.path,
        ])

        let context = try await CommandContext.load(from: options)
        let analysis = context.buildProjectAnalysis()
        let plan = context.buildMigrationPlan()

        let expectedCounts = DependencyCounts(
            literalPodfileDeclarationCount: 6,
            uniqueDirectDependencyCount: 4,
            uniqueLockfileDependencyCount: 5,
            planEntryCount: 4,
            analysisCandidateCount: 5
        )
        XCTAssertEqual(analysis.counts, expectedCounts)
        XCTAssertEqual(plan.counts, expectedCounts)
        XCTAssertEqual(analysis.cocoaPods.directDependencies.count, 6)
        XCTAssertEqual(analysis.candidates.count, 5)
        XCTAssertEqual(analysis.project.targets.map(\.name).sorted(), [
            "App",
            "AppTests",
            "NotificationServiceExtension",
            "WidgetExtension",
        ])
        XCTAssertEqual(plan.entries.count, 4)
        XCTAssertEqual(Set(plan.entries.map(\.podName)).count, 4)

        let literalKingfisherTargets = context.directDependencies
            .filter { $0.name == "Kingfisher" }
            .map(\.targets)
        XCTAssertEqual(literalKingfisherTargets, [
            ["App"],
            ["NotificationServiceExtension"],
            ["WidgetExtension"],
        ])

        let kingfisher = try XCTUnwrap(plan.entries.first { $0.podName == "Kingfisher" })
        XCTAssertEqual(kingfisher.targetAttribution?.status, .multiple)
        XCTAssertEqual(kingfisher.targetAttribution?.targets, [
            "App",
            "NotificationServiceExtension",
            "WidgetExtension",
        ])
        XCTAssertEqual(kingfisher.targetAttribution?.unresolvedDeclarationCount, 0)
        XCTAssertNil(kingfisher.targetName)
        XCTAssertEqual(kingfisher.declarations?.count, 3)
        XCTAssertEqual(kingfisher.declarations?.map(\.targetName), [
            "App",
            "NotificationServiceExtension",
            "WidgetExtension",
        ])
        XCTAssertTrue(kingfisher.reasons.contains("Podfile install hook detected"))
        XCTAssertTrue(kingfisher.reasons.contains("Dynamic Podfile logic detected"))
        XCTAssertTrue(kingfisher.reasons.contains("inherit! :search_paths detected"))
        XCTAssertTrue(kingfisher.reasons.contains { $0.contains("Multiple statically proven") })

        let moya = try XCTUnwrap(plan.entries.first { $0.podName == "Moya" })
        let moyaRx = try XCTUnwrap(plan.entries.first { $0.podName == "Moya/RxSwift" })
        XCTAssertEqual(moya.targetAttribution?.status, .exact)
        XCTAssertEqual(moya.targetName, "NotificationServiceExtension")
        XCTAssertNotNil(moya.packageCandidate)
        XCTAssertEqual(moyaRx.targetAttribution?.status, .exact)
        XCTAssertEqual(moyaRx.targetName, "App")
        XCTAssertNil(moyaRx.packageCandidate)
        XCTAssertEqual(moyaRx.classification, .unknown)

        let external = try XCTUnwrap(plan.entries.first { $0.podName == "ExternalKit" })
        XCTAssertEqual(external.classification, .blocked)
        XCTAssertEqual(external.targetAttribution?.status, .exact)
        XCTAssertEqual(external.targetName, "App")
        XCTAssertEqual(external.reasons.prefix(2), [
            "External source without mapping",
            "No registry mapping",
        ])
        XCTAssertEqual(plan.autoEntries.count, 0)

        XCTAssertEqual(
            try normalizedJSON(analysis),
            try normalizedJSON(context.buildProjectAnalysis())
        )
        XCTAssertEqual(
            try normalizedJSON(plan),
            try normalizedJSON(context.buildMigrationPlan())
        )
    }

    private func makeFixture(
        podfile: String,
        lockfile: String?,
        targetNames: [String],
        targetSourceFileTypes: [String: [String]] = [:],
        targetSourceCompilerFlags: [String: [Int: String]] = [:]
    ) throws -> (root: URL, project: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PkgLiftCLI-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try podfile.write(to: root.appendingPathComponent("Podfile"), atomically: true, encoding: .utf8)
        if let lockfile {
            try lockfile.write(
                to: root.appendingPathComponent("Podfile.lock"),
                atomically: true,
                encoding: .utf8
            )
        }

        let projectURL = root.appendingPathComponent("App.xcodeproj")
        let projectDebug = XCBuildConfiguration(name: "Debug")
        let projectConfigurations = XCConfigurationList(buildConfigurations: [projectDebug])
        var objects: [PBXObject] = [projectConfigurations, projectDebug]
        var sourceReferences: [PBXFileReference] = []
        var targets: [PBXNativeTarget] = []
        for name in targetNames {
            let targetDebug = XCBuildConfiguration(name: "Debug")
            let configurations = XCConfigurationList(buildConfigurations: [targetDebug])
            let frameworks = PBXFrameworksBuildPhase(files: [])
            let references = (targetSourceFileTypes[name] ?? ["sourcecode.swift"])
                .enumerated()
                .map { index, fileType in
                    PBXFileReference(
                        sourceTree: .group,
                        lastKnownFileType: fileType,
                        path: "\(name)Source\(index)"
                    )
                }
            for index in references.indices {
                try "// Fixture source with no dependency imports.\n".write(
                    to: root.appendingPathComponent("\(name)Source\(index)"), atomically: true, encoding: .utf8
                )
            }
            let sourceBuildFiles = references.enumerated().map { index, reference in
                let settings: [String: BuildFileSetting]? = targetSourceCompilerFlags[name]?[index].map {
                    ["COMPILER_FLAGS": .string($0)]
                }
                return PBXBuildFile(file: reference, settings: settings)
            }
            let sources = PBXSourcesBuildPhase(files: sourceBuildFiles)
            let target = PBXNativeTarget(
                name: name,
                buildConfigurationList: configurations,
                buildPhases: [sources, frameworks],
                productName: "\(name).app",
                productType: .application
            )
            sourceReferences.append(contentsOf: references)
            targets.append(target)
            objects.append(contentsOf: references)
            objects.append(contentsOf: sourceBuildFiles)
            objects.append(contentsOf: [configurations, targetDebug, sources, frameworks, target])
        }
        let mainGroup = PBXGroup(
            children: sourceReferences,
            sourceTree: .group,
            name: "Main"
        )
        objects.insert(mainGroup, at: 0)
        let rootProject = PBXProject(
            name: "App",
            buildConfigurationList: projectConfigurations,
            compatibilityVersion: "Xcode 15.0",
            preferredProjectObjectVersion: nil,
            minimizedProjectReferenceProxies: nil,
            mainGroup: mainGroup,
            targets: targets
        )
        objects.append(rootProject)
        let pbxproj = PBXProj(
            rootObject: rootProject,
            objectVersion: 56,
            archiveVersion: 1,
            classes: [:],
            objects: []
        )
        objects.forEach { pbxproj.add(object: $0) }
        try XcodeProj(workspace: XCWorkspace(), pbxproj: pbxproj)
            .write(path: Path(projectURL.path))
        return (root, projectURL)
    }

    private func addExistingSwiftPMPackages(
        repositoryURL: String,
        requirements: [XCRemoteSwiftPackageReference.VersionRequirement?],
        to projectURL: URL
    ) throws {
        let xcodeproj = try XcodeProj(pathString: projectURL.path)
        let rootProject = try XCTUnwrap(try xcodeproj.pbxproj.rootProject())
        for requirement in requirements {
            let package = XCRemoteSwiftPackageReference(
                repositoryURL: repositoryURL,
                versionRequirement: requirement
            )
            xcodeproj.pbxproj.add(object: package)
            rootProject.remotePackages.append(package)
        }
        try xcodeproj.write(pathString: projectURL.path, override: true)
    }

    private func runGit(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        let stderr = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let detail = String(
                data: stderr.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""
            XCTFail("git failed: \(detail)")
        }
    }

    private func runApplyInFreshXCTestProcess(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = try xctestExecutableURL()
        process.arguments = [
            "-XCTest",
            "PkgLiftCLITests.CommandContextMigrationTests/testChildProcessRunsConfiguredApply",
            Bundle(for: CommandContextMigrationTests.self).bundleURL.path,
        ]
        var environment = ProcessInfo.processInfo.environment
        let encodedArguments = try JSONEncoder().encode(arguments)
        environment[Self.childApplyArgumentsEnvironment] = String(decoding: encodedArguments, as: UTF8.self)
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        let standardError = Pipe()
        process.standardError = standardError

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + 15) == .success else {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            let errorText = String(
                data: standardError.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? ""
            XCTFail("Apply child process did not exit within 15 seconds. stderr: \(errorText)")
            return
        }

        let errorText = String(
            data: standardError.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        XCTAssertEqual(
            process.terminationReason,
            .exit,
            "Apply child process terminated unexpectedly. stderr: \(errorText)"
        )
        XCTAssertEqual(
            process.terminationStatus,
            0,
            "Apply child process failed. stderr: \(errorText)"
        )
        // XCTest itself writes its normal suite progress to stderr. A failed
        // command is reported by the child test and its nonzero exit status.
    }

    private func xctestExecutableURL() throws -> URL {
        let lookup = Process()
        lookup.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        lookup.arguments = ["--find", "xctest"]
        let output = Pipe()
        lookup.standardOutput = output
        lookup.standardError = FileHandle.nullDevice
        try lookup.run()
        lookup.waitUntilExit()
        guard lookup.terminationStatus == 0 else {
            throw CocoaError(.fileNoSuchFile)
        }
        let path = String(
            data: output.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !path.isEmpty else {
            throw CocoaError(.fileNoSuchFile)
        }
        return URL(fileURLWithPath: path)
    }

    private func normalizedJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(value)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "timestamp")
        return try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
    }

    private enum PlanContractMutation: CaseIterable {
        case unsupportedSchema
        case incompatiblePkgLiftVersion

        var description: String {
            switch self {
            case .unsupportedSchema: "schemaVersion"
            case .incompatiblePkgLiftVersion: "pkgLiftVersion"
            }
        }

        var expected: MigrationPlanPreflightError {
            switch self {
            case .unsupportedSchema: .unsupportedSchemaVersion(99)
            case .incompatiblePkgLiftVersion:
                .incompatiblePkgLiftVersion("0.0.0-contract-test")
            }
        }

        func apply(to object: inout [String: Any]) {
            switch self {
            case .unsupportedSchema:
                object["schemaVersion"] = 99
            case .incompatiblePkgLiftVersion:
                object["pkgLiftVersion"] = "0.0.0-contract-test"
            }
        }
    }

    private static let barkLikePodfile = """
    def pods
      pod 'Moya/RxSwift'
      pod 'Kingfisher'
      pod 'ExternalKit', :git => 'https://example.invalid/ExternalKit.git', :branch => 'main'
    end

    target 'App' do
      pods
      target 'AppTests' do
        inherit! :search_paths
      end
    end

    target 'NotificationServiceExtension' do
      pod 'Kingfisher'
      pod 'Moya'
    end

    target 'WidgetExtension' do
      pod 'Kingfisher'
    end

    post_install do |installer|
      installer.pods_project.targets.each do |target|
        target.build_configurations.each do |config|
          config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
        end
      end
    end
    """

    private static let barkLikeLockfile = """
    PODS:
      - ExternalKit (1.0.0)
      - Kingfisher (8.6.1)
      - Moya (15.0.0):
        - Moya/Core (= 15.0.0)
      - Moya/Core (15.0.0)
      - Moya/RxSwift (15.0.0):
        - Moya/Core (= 15.0.0)
    DEPENDENCIES:
      - ExternalKit (from `https://example.invalid/ExternalKit.git`, branch `main`)
      - Kingfisher
      - Moya
      - Moya/RxSwift
    EXTERNAL SOURCES:
      ExternalKit:
        :branch: main
        :git: https://example.invalid/ExternalKit.git
    CHECKOUT OPTIONS:
      ExternalKit:
        :branch: main
        :git: https://example.invalid/ExternalKit.git
    """
}

private extension String {
    func append(to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(utf8))
    }
}
