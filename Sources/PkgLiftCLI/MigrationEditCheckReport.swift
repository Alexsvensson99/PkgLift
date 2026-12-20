import PkgLiftCore
import PkgLiftMigration

enum MigrationEditCheckReport {
    static func render(_ prepared: PreparedMigration, entries: [MigrationPlanEntry]) -> String {
        let line = PlanPreview.singleLine
        var output = [
            "Static edit check passed. No files were written.",
            "",
            "Podfile dependencies to remove (\(prepared.podsToRemove.count)):",
        ]
        for pod in prepared.podsToRemove.sorted() {
            output.append("- \(line(pod))")
        }

        output.append("")
        output.append("SwiftPM package requirements checked (\(prepared.packagesToAdd.count)):")
        for package in prepared.packagesToAdd {
            output.append("- \(line(package.repositoryURL)): \(PlanPreview.describe(package.requirement))")
        }
        output.append("")
        output.append("Xcode target links checked (\(prepared.productsToLink.count)):")
        for product in prepared.productsToLink {
            output.append("- \(line(product.productName)) → \(line(product.targetName)) (\(line(product.dependency)))")
        }
        output.append("")
        let retained = entries.filter { $0.classification != .auto }
        output.append("Non-AUTO entries not selected for removal (saved plan, \(retained.count)):")
        for entry in retained {
            output.append("- \(line(entry.podName)) [\(entry.classification.rawValue)]")
        }
        output.append("")
        output.append("No package resolution, build, Git cleanliness check, or filesystem writes were attempted.")
        output.append("Apply revalidates the plan and project. Review this output before sharing it.")
        return output.joined(separator: "\n")
    }
}
