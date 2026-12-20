import Foundation
import PkgLiftCore
import XCTest
@testable import PkgLiftCLI

final class PlanPreviewTests: XCTestCase {
    func testOutputGroupsDirectEntriesAndExplainsOnlyProposedActions() {
        let entries: [MigrationPlanEntry] = [
            .init(podName: "Unseen", classification: .unknown, reasons: ["No exact mapping"]),
            .init(podName: "InternalMetrics", currentVersion: "1.2.3", classification: .blocked,
                  actions: [.removePod(name: "must-not-be-rendered")],
                  reasonDetails: [.init(code: .configurationDenied, message: "Denied by project policy",
                                        remediation: "Review the deny list")]),
            .init(podName: "Candidate", classification: .review, reasons: ["Confirm consumer platform"]),
            .init(podName: "Example", currentVersion: "2.3.4", classification: .auto,
                  actions: [.removePod(name: "Example"),
                            .addSwiftPackage(repositoryURL: "https://example.com/library", requirement: .exact("2.3.4")),
                            .linkProduct(repositoryURL: "https://example.com/library",
                                         productName: "ExampleProduct", targetName: "App")],
                  targetName: "App"),
        ]
        let report = PlanPreview.render(MigrationPlan(projectPath: "App.xcodeproj", entries: entries,
                                                        issues: [], readinessScore: 25))
        XCTAssertEqual(report.split(separator: "\n").filter { ["AUTO", "REVIEW", "BLOCKED", "UNKNOWN"]
            .contains(String($0.prefix(while: { $0 != " " }))) }.map { String($0.prefix(while: { $0 != " " })) },
            ["AUTO", "REVIEW", "BLOCKED", "UNKNOWN"])
        for snippet in [
            "No plan was saved or changed.", "Direct dependency entries: 4",
            "Xcode target: App", "CocoaPods lockfile: 2.3.4", "Remove Podfile dependency: Example",
            "Add SwiftPM package reference (exactly 2.3.4)", "Link product ExampleProduct to App",
            "[configuration_denied] Denied by project policy", "Next: Review the deny list",
            "Confirm consumer platform", "No exact mapping", "does not validate any existing saved plan",
        ] {
            XCTAssertTrue(report.contains(snippet), snippet)
        }
        XCTAssertFalse(report.contains("must-not-be-rendered"))
    }

    func testNoAutoDoesNotSuggestApplyingAndMetadataStaysOnItsOwnLine() {
        let entry = MigrationPlanEntry(podName: "line\n\u{001b}[2A", classification: .review)
        let plan = MigrationPlan(projectPath: "/sample", entries: [entry],
                                 issues: [.init(severity: .warning, message: "pause\u{2028}here")], readinessScore: 0)
        let report = PlanPreview.render(plan)
        XCTAssertTrue(report.contains("No entries qualify for automatic migration."))
        XCTAssertTrue(report.contains("pause here"))
        XCTAssertTrue(report.contains("line  [2A"))
        XCTAssertFalse(report.contains("\u{001b}"))
        XCTAssertFalse(report.contains("`--apply`"))
    }

    func testPreviewCannotBeCombinedWithJSONModes() throws {
        XCTAssertTrue(try PlanCommand.parse(["--preview"]).preview)
        for flag in ["--json", "--portable-json"] {
            XCTAssertThrowsError(try PlanCommand.parse(["--preview", flag])) { error in
                XCTAssertTrue(PlanCommand.message(for: error).contains("--preview cannot be combined"))
            }
        }
    }

    func testPreviewDoesNotCreateStateOrChangeExistingPlan() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("PkgLiftPreview-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let podfile = root.appendingPathComponent("Podfile")
        let bytes = Data("target 'Demo' do\n  pod 'UnknownLibrary'\nend\n".utf8)
        try bytes.write(to: podfile)
        let state = root.appendingPathComponent(".pkglift")
        let saved = state.appendingPathComponent("plan.json")
        let marker = Data("this plan should not even be opened".utf8)

        let invocation = ["--path", root.path, "--preview"]
        var fresh = try PlanCommand.parse(invocation)
        try await fresh.run()
        XCTAssertFalse(fm.fileExists(atPath: state.path))

        try fm.createDirectory(at: state, withIntermediateDirectories: false)
        try marker.write(to: saved)
        var existing = try PlanCommand.parse(invocation)
        try await existing.run()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: state.path), ["plan.json"])
        XCTAssertEqual(try Data(contentsOf: saved), marker)
        XCTAssertEqual(try Data(contentsOf: podfile), bytes)
    }
}
