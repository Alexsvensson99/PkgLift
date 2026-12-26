import Foundation
import PathKit
import XCTest
import XcodeProj
import PkgLiftCore
import PkgLiftXcode
@testable import PkgLiftVerification

final class StructuralVerifierTests: XCTestCase {
    func testRemainingSupportedPodFormsFailVerification() throws {
        let fixture = try makeProjectFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let podfile = fixture.root.appendingPathComponent("Podfile")
        for declaration in ["pod('Alamofire')", "pod\t'Alamofire'", "pod 'Alamofire' # still present"] {
            try "target 'App' do\n  \(declaration)\nend\n".write(
                to: podfile, atomically: true, encoding: .utf8
            )
            let result = StructuralVerifier().verify(
                projectPath: fixture.project.path,
                migratedPods: ["Alamofire"],
                podfilePath: podfile.path
            )
            XCTAssertFalse(result.passed, declaration)
            XCTAssertEqual(result.checks.first { $0.name == "pod_removed_Alamofire" }?.passed, false)
        }
    }

    func testDynamicPodfileCannotProveRemoval() throws {
        let fixture = try makeProjectFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let podfile = fixture.root.appendingPathComponent("Podfile")
        try "target 'App' do\n  pod selected_pod\nend\n".write(
            to: podfile, atomically: true, encoding: .utf8
        )
        let result = StructuralVerifier().verify(
            projectPath: fixture.project.path,
            migratedPods: ["Alamofire"],
            podfilePath: podfile.path
        )
        XCTAssertFalse(result.passed)
        XCTAssertEqual(result.checks.first { $0.name == "podfile_declarations_verifiable" }?.passed, false)
        XCTAssertEqual(result.checks.first { $0.name == "pod_removed_Alamofire" }?.passed, false)
    }

    func testVerifiesExactPackageProductTargetAndIgnoresCommentedPod() throws {
        let fixture = try makeProjectFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let editor = XcodeProjectEditor()
        try editor.addSwiftPMPackage(
            repositoryURL: "https://github.com/Alamofire/Alamofire.git",
            requirement: .exact("5.0.0"),
            to: fixture.project.path
        )
        try editor.linkSwiftPMProduct(
            productName: "Alamofire",
            toTarget: "App",
            repositoryURL: "https://github.com/Alamofire/Alamofire",
            in: fixture.project.path
        )
        let podfile = fixture.root.appendingPathComponent("Podfile")
        try "# pod 'Alamofire' was migrated\ntarget 'App' do\nend".write(
            to: podfile,
            atomically: true,
            encoding: .utf8
        )

        let result = StructuralVerifier().verify(
            projectPath: fixture.project.path,
            migratedPods: ["Alamofire"],
            expectedPackages: ["https://github.com/Alamofire/Alamofire"],
            expectedProducts: [
                .init(
                    repositoryURL: "https://github.com/Alamofire/Alamofire",
                    productName: "Alamofire",
                    targetName: "App"
                )
            ],
            podfilePath: podfile.path
        )

        XCTAssertTrue(result.passed)
        XCTAssertTrue(result.checks.allSatisfy(\.passed))
    }

    func testWrongProductTargetFailsVerification() throws {
        let fixture = try makeProjectFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let editor = XcodeProjectEditor()
        try editor.addSwiftPMPackage(
            repositoryURL: "https://github.com/Alamofire/Alamofire",
            requirement: .exact("5.0.0"),
            to: fixture.project.path
        )
        try editor.linkSwiftPMProduct(
            productName: "Alamofire",
            toTarget: "App",
            repositoryURL: "https://github.com/Alamofire/Alamofire",
            in: fixture.project.path
        )

        let result = StructuralVerifier().verify(
            projectPath: fixture.project.path,
            expectedProducts: [
                .init(
                    repositoryURL: "https://github.com/Alamofire/Alamofire",
                    productName: "Alamofire",
                    targetName: "Widget"
                )
            ]
        )

        XCTAssertFalse(result.passed)
        XCTAssertTrue(result.failedChecks.contains { $0.name.contains("product_Alamofire_Widget") })
    }

    func testProductDeclarationWithoutFrameworkLinkFailsVerification() throws {
        let fixture = try makeLinkedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let project = try XcodeProj(pathString: fixture.project.path)
        let target = try XCTUnwrap(project.pbxproj.nativeTargets.first)
        let phase = try XCTUnwrap(try target.frameworksBuildPhase())
        XCTAssertEqual(target.packageProductDependencies?.map(\.productName), ["Alamofire"])
        phase.files = []
        try project.writePBXProj(path: Path(fixture.project.path), override: true, outputSettings: PBXOutputSettings())

        let check = try productCheck(at: fixture.project)
        XCTAssertFalse(check.passed)
        XCTAssertTrue(check.detail?.contains("Frameworks build file") == true)
    }

    func testDuplicateFrameworkLinkFailsVerification() throws {
        let fixture = try makeLinkedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let project = try XcodeProj(pathString: fixture.project.path)
        let target = try XCTUnwrap(project.pbxproj.nativeTargets.first)
        let dependency = try XCTUnwrap(target.packageProductDependencies?.first)
        let phase = try XCTUnwrap(try target.frameworksBuildPhase())
        let duplicate = PBXBuildFile(product: dependency)
        project.pbxproj.add(object: duplicate)
        phase.files = (phase.files ?? []) + [duplicate]
        try project.writePBXProj(path: Path(fixture.project.path), override: true, outputSettings: PBXOutputSettings())

        let check = try productCheck(at: fixture.project)
        XCTAssertFalse(check.passed)
        XCTAssertTrue(check.detail?.contains("exactly one Frameworks build file") == true)
    }

    func testFrameworkLinkToUndeclaredDuplicateProductReferenceFailsVerification() throws {
        let fixture = try makeLinkedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let project = try XcodeProj(pathString: fixture.project.path)
        let target = try XCTUnwrap(project.pbxproj.nativeTargets.first)
        let dependency = try XCTUnwrap(target.packageProductDependencies?.first)
        let reference = try XCTUnwrap(dependency.package)
        let phase = try XCTUnwrap(try target.frameworksBuildPhase())
        let duplicate = XCSwiftPackageProductDependency(productName: "Alamofire", package: reference)
        let file = PBXBuildFile(product: duplicate)
        project.pbxproj.add(object: duplicate)
        project.pbxproj.add(object: file)
        phase.files = [file]
        try project.writePBXProj(path: Path(fixture.project.path), override: true, outputSettings: PBXOutputSettings())

        let check = try productCheck(at: fixture.project)
        XCTAssertFalse(check.passed)
        XCTAssertTrue(check.detail?.contains("linked to the declared SwiftPM product") == true)
    }

    func testProductPlatformFiltersMustCoverTheTargetInEveryConfiguration() throws {
        let fixture = try makeLinkedFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let project = try XcodeProj(pathString: fixture.project.path)
        let root = try XCTUnwrap(try project.pbxproj.rootProject())
        let target = try XCTUnwrap(project.pbxproj.nativeTargets.first)
        let phase = try XCTUnwrap(try target.frameworksBuildPhase())
        let file = try XCTUnwrap(phase.files?.first)
        func check(_ single: String? = nil, filters: [String]? = nil, expected: Bool,
                   line: UInt = #line) throws {
            file.platformFilter = single
            file.platformFilters = filters
            try project.writePBXProj(path: Path(fixture.project.path), override: true, outputSettings: PBXOutputSettings())
            let result = try productCheck(at: fixture.project)
            XCTAssertEqual(result.passed, expected, result.detail ?? "", line: line)
            if !expected { XCTAssertTrue(result.detail?.contains("platform") == true, line: line) }
        }

        // A missing platform is harmless for an unconditional link only.
        try check(expected: true)
        try check(filters: [], expected: true)
        try check("ios", expected: false)
        let projectConfigs = try XCTUnwrap(root.buildConfigurationList)
        let targetConfigs = try XCTUnwrap(target.buildConfigurationList)
        for name in ["Debug", "Release"] {
            let base = XCBuildConfiguration(name: name, buildSettings: ["SDKROOT": "iphoneos"])
            let local = XCBuildConfiguration(name: name)
            project.pbxproj.add(object: base)
            project.pbxproj.add(object: local)
            projectConfigs.buildConfigurations.append(base)
            targetConfigs.buildConfigurations.append(local)
        }

        try check("ios", expected: true)
        try check(filters: ["tvos", "ios"], expected: true)
        try check("tvos", expected: false)
        try check(filters: ["tvos"], expected: false)
        try check("tvos", filters: ["ios"], expected: false)
        try check("ios", filters: ["tvos"], expected: false)
        try check("ios-macabi", expected: false)

        let release = try XCTUnwrap(targetConfigs.buildConfigurations.last)
        release.buildSettings = ["SUPPORTED_PLATFORMS": "iphoneos iphonesimulator"]
        try check("ios", expected: true)
        release.buildSettings = ["SUPPORTED_PLATFORMS": .array(["iphoneos", "iphonesimulator"])]
        try check("ios", expected: true)
        release.buildSettings = ["SUPPORTED_PLATFORMS": .array(["iphoneos", "appletvos"])]
        try check("ios", expected: false)
        release.buildSettings = ["SUPPORTED_PLATFORMS": "iphoneos iphonesimulator appletvos"]
        try check("ios", expected: false)
        try check(expected: true)
        release.buildSettings = ["SUPPORTED_PLATFORMS": "$(CUSTOM_SDK_LIST)"]
        try check("ios", expected: false)
        release.buildSettings = ["SUPPORTED_PLATFORMS[sdk=iphoneos*]": "iphoneos"]
        try check("ios", expected: false)
        release.buildSettings = ["SUPPORTS_MACCATALYST": "YES"]
        try check("ios", expected: false)
        release.buildSettings = ["SDKROOT": "appletvos"]
        try check("ios", expected: false)
        release.buildSettings = ["SDKROOT": "auto", "IPHONEOS_DEPLOYMENT_TARGET": "15.0"]
        try check("ios", expected: false)

        let config = fixture.root.appendingPathComponent("Platforms.xcconfig")
        let reference = PBXFileReference(sourceTree: .group, lastKnownFileType: "text.xcconfig", path: config.lastPathComponent)
        project.pbxproj.add(object: reference)
        let mainGroup = try XCTUnwrap(root.mainGroup)
        mainGroup.children.append(reference)
        release.baseConfiguration = reference
        release.buildSettings = [:]
        try "SUPPORTED_PLATFORMS = iphoneos iphonesimulator\n".write(to: config, atomically: true, encoding: .utf8)
        try check("ios", expected: true)
        try "SUPPORTED_PLATFORMS = iphoneos macosx\n".write(to: config, atomically: true, encoding: .utf8)
        try check("ios", expected: false)

        try "SUPPORTED_PLATFORMS = appletvos appletvsimulator\n".write(to: config, atomically: true, encoding: .utf8)
        for config in projectConfigs.buildConfigurations {
            config.buildSettings = [
                "SDKROOT": "appletvos", "TVOS_DEPLOYMENT_TARGET": .string(config.name == "Debug" ? "15.0" : "16.0"),
            ]
        }
        try check("tvos", expected: true)
        try check(filters: ["tvos"], expected: true)
        try check("ios", expected: false)
    }

    private func makeLinkedFixture() throws -> (root: URL, project: URL) {
        let fixture = try makeProjectFixture()
        let editor = XcodeProjectEditor()
        let repository = "https://github.com/Alamofire/Alamofire"
        try editor.addSwiftPMPackage(repositoryURL: repository, requirement: .exact("5.0.0"), to: fixture.project.path)
        try editor.linkSwiftPMProduct(productName: "Alamofire", toTarget: "App", repositoryURL: repository, in: fixture.project.path)
        return fixture
    }

    private func productCheck(at path: URL) throws -> VerificationCheck {
        let result = StructuralVerifier().verify(
            projectPath: path.path,
            expectedProducts: [
                .init(repositoryURL: "https://github.com/Alamofire/Alamofire.git", productName: "Alamofire", targetName: "App"),
            ]
        )
        return try XCTUnwrap(result.checks.first { $0.name == "product_Alamofire_App" })
    }

    private func makeProjectFixture() throws -> (root: URL, project: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PkgLiftVerification-\(UUID().uuidString)")
        let projectURL = root.appendingPathComponent("App.xcodeproj")
        let mainGroup = PBXGroup(children: [], sourceTree: .group, name: "Main")
        let projectConfigurations = XCConfigurationList()
        let targetConfigurations = XCConfigurationList()
        let frameworks = PBXFrameworksBuildPhase(files: [])
        let target = PBXNativeTarget(
            name: "App",
            buildConfigurationList: targetConfigurations,
            buildPhases: [frameworks],
            productName: "App.app",
            productType: .application
        )
        let rootProject = PBXProject(
            name: "App",
            buildConfigurationList: projectConfigurations,
            compatibilityVersion: "Xcode 15.0",
            preferredProjectObjectVersion: nil,
            minimizedProjectReferenceProxies: nil,
            mainGroup: mainGroup,
            targets: [target]
        )
        let pbxproj = PBXProj(
            rootObject: rootProject,
            objectVersion: 56,
            archiveVersion: 1,
            classes: [:],
            objects: []
        )
        [mainGroup, projectConfigurations, targetConfigurations, frameworks, target, rootProject]
            .forEach { pbxproj.add(object: $0) }
        try XcodeProj(workspace: XCWorkspace(), pbxproj: pbxproj)
            .write(path: Path(projectURL.path))
        return (root, projectURL)
    }
}
