import Foundation
import PkgLiftCore

/// Render a fresh plan for local review. This is not a saved plan or preflight result.
enum PlanPreview {
    static func render(_ plan: MigrationPlan) -> String {
        var lines = [
            "Read-only plan preview. No plan was saved or changed.",
            "Project: \(singleLine(plan.projectPath))",
            "Direct dependency entries: \(plan.entries.count)",
        ]

        if !plan.issues.isEmpty {
            lines.append("")
            lines.append("Project notes:")
            for issue in plan.issues {
                lines.append("- [\(issue.severity.rawValue)] \(singleLine(issue.message))")
            }
        }

        for classification in MigrationClassification.allCases {
            let entries = plan.entries.filter { $0.classification == classification }
            lines.append("")
            let disposition = classification == .auto ? "proposed for migration" : "not proposed for automatic migration"
            lines.append("\(classification.rawValue) (\(entries.count)): \(disposition)")
            for entry in entries {
                let name = singleLine(entry.podName)
                let locked = entry.currentVersion.map(singleLine) ?? "not resolved"
                lines.append("- \(name) (CocoaPods lockfile: \(locked))")
                if let target = entry.targetName {
                    lines.append("  Xcode target: \(singleLine(target))")
                }
                // Report actions only for AUTO entries, and only from the actual
                // action list. A package candidate is not an executable action.
                if classification == .auto {
                    for action in entry.actions {
                        lines.append("  \(describe(action))")
                    }
                }
                if let details = entry.reasonDetails, !details.isEmpty {
                    for reason in details {
                        lines.append("  [\(reason.code.rawValue)] \(singleLine(reason.message))")
                        if let next = reason.remediation {
                            lines.append("  Next: \(singleLine(next))")
                        }
                    }
                } else {
                    for reason in entry.reasons {
                        lines.append("  \(singleLine(reason))")
                    }
                }
            }
        }

        lines.append("")
        if plan.autoEntries.isEmpty {
            lines.append("No entries qualify for automatic migration. Review the reasons before proceeding.")
        } else {
            lines.append("To continue, generate and review a fresh plan with `pkglift plan` and the same project selection.")
            lines.append("Then use `pkglift migrate` without `--apply` to validate the saved plan in a dry run.")
        }
        lines.append("This preview does not validate any existing saved plan. Review the text before sharing it.")
        return lines.joined(separator: "\n")
    }

    private static func describe(_ action: MigrationAction) -> String {
        switch action {
        case .removePod(let name):
            "Remove Podfile dependency: \(singleLine(name))"
        case .addSwiftPackage(_, let requirement):
            "Add SwiftPM package reference (\(describe(requirement)))"
        case .linkProduct(_, let product, let target):
            "Link product \(singleLine(product)) to \(singleLine(target))"
        case .manual(let description):
            "Manual step: \(singleLine(description))"
        }
    }

    static func describe(_ requirement: SwiftPMVersionRequirement) -> String {
        switch requirement {
        case .from(let version): "from \(singleLine(version)), up to next major"
        case .upToNextMinor(let version): "from \(singleLine(version)), up to next minor"
        case .exact(let version): "exactly \(singleLine(version))"
        case .range(let lower, let upper): "\(singleLine(lower)) ..< \(singleLine(upper))"
        case .branch(let branch): "branch \(singleLine(branch))"
        case .revision(let revision): "revision \(singleLine(revision))"
        }
    }

    // Model fields may be derived from local build metadata. Keep each one
    // literal and confined to a single terminal line.
    static func singleLine(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            if CharacterSet.controlCharacters.contains(scalar)
                || CharacterSet.newlines.contains(scalar)
                || scalar.properties.generalCategory == .format {
                return " "
            }
            return String(scalar)
        }.joined()
    }
}
