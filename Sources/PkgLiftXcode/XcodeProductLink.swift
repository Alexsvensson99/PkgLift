import PkgLiftCore
import XcodeProj

/// The declaration and the Frameworks build file must point to the same
/// product reference in one unambiguous target and project-owned package.
package struct XcodeProductLink: Sendable {
    package let repositoryURL: String
    package let productName: String
    package let targetName: String

    package init(repositoryURL: String, productName: String, targetName: String) {
        self.repositoryURL = repositoryURL
        self.productName = productName
        self.targetName = targetName
    }

    package enum Status: String, Sendable {
        case linked
        case targetUnresolved = "Expected exactly one native target"
        case packageNotReferenced = "The target product does not reference a matching project-owned package"
        case declarationUnresolved = "Expected exactly one declaration of the matching SwiftPM product"
        case frameworksPhaseUnresolved = "Expected exactly one Frameworks build phase on the target"
        case buildFileUnresolved = "Expected exactly one Frameworks build file linked to the declared SwiftPM product"
        case platformFilterUnverified = "Cannot confirm that the Frameworks platform filter covers the target in every configuration"
    }

    func status(in project: PBXProject, projectPath: String) -> Status {
        let targets = project.targets.compactMap { $0 as? PBXNativeTarget }.filter { $0.name == targetName }
        guard targets.count == 1, let target = targets.first else { return .targetUnresolved }

        let packages = Set(project.remotePackages.compactMap { package -> String? in
            guard let url = package.repositoryURL, RepositoryIdentity.matches(url, repositoryURL) else {
                return nil
            }
            return package.uuid
        })
        guard !packages.isEmpty else { return .packageNotReferenced }

        let dependencies = (target.packageProductDependencies ?? []).filter {
            guard $0.productName == productName, let packageID = $0.package?.uuid else { return false }
            return packages.contains(packageID)
        }
        guard dependencies.count == 1, let dependency = dependencies.first else { return .declarationUnresolved }

        let phases = target.buildPhases.compactMap { $0 as? PBXFrameworksBuildPhase }
        guard phases.count == 1, let phase = phases.first else { return .frameworksPhaseUnresolved }

        let files = (phase.files ?? []).filter {
            guard let product = $0.product, product.productName == productName,
                  let url = product.package?.repositoryURL else { return false }
            return RepositoryIdentity.matches(url, repositoryURL)
        }
        guard files.count == 1, let file = files.first, file.product?.uuid == dependency.uuid else {
            return .buildFileUnresolved
        }

        // A product declaration alone says nothing about which destinations link it.
        // Only unconditional build files are safe without a proven target platform.
        let filters: Set<String>
        if let single = file.platformFilter {
            if let multiple = file.platformFilters, Set(multiple) != [single] {
                return .platformFilterUnverified
            }
            filters = [single]
        } else {
            filters = Set(file.platformFilters ?? [])
        }
        guard !filters.isEmpty else { return .linked }

        let identifiers = ["iOS": "ios", "macOS": "macos", "tvOS": "tvos", "watchOS": "watchos", "visionOS": "xros"]
        guard filters.allSatisfy({ identifiers.values.contains($0) }),
              let platform = XcodeProjectAnalyzer().platformForFilteredLink(
                  for: target, project: project, projectPath: projectPath
              ),
              let identifier = identifiers[platform], filters.contains(identifier) else {
            return .platformFilterUnverified
        }
        return .linked
    }
}
