// PkgLiftXcode/XcodeProjectEditor.swift
// Edits Xcode projects using XcodeProj.

import Foundation
import XcodeProj
import PathKit
import PkgLiftCore

/// Errors that can occur during Xcode project editing.
public enum XcodeProjectEditorError: Error, LocalizedError, Sendable {
    case projectNotFound(String)
    case invalidProject(String)
    case targetNotFound(String)
    case saveFailed(String)
    case packageReferenceNotFound(String)
    case packageRequirementConflict(String)
    case buildPhaseNotFound(String)
    
    public var errorDescription: String? {
        switch self {
        case .projectNotFound(let path):
            return "Xcode project not found at path: \(path)"
        case .invalidProject(let path):
            return "Invalid or corrupted Xcode project at path: \(path)"
        case .targetNotFound(let name):
            return "Target not found: \(name)"
        case .saveFailed(let path):
            return "Failed to save Xcode project at path: \(path)"
        case .packageReferenceNotFound(let url):
            return "Swift package reference not found for repository: \(url)"
        case .packageRequirementConflict(let url):
            return "An existing Swift package reference for \(url) uses a different or unknown version requirement. PkgLift will not overwrite it automatically."
        case .buildPhaseNotFound(let name):
            return "Frameworks build phase not found for target: \(name)"
        }
    }
}

package enum XcodeEditCheckError: LocalizedError, Sendable {
    case frameworkNameConflict(product: String, target: String)
    case projectEncodingFailed(String)
    case productLinkUnverified(product: String, target: String, status: XcodeProductLink.Status)

    package var errorDescription: String? {
        switch self {
        case .frameworkNameConflict(let product, let target):
            return "An existing Frameworks entry named '\(product)' in target '\(target)' is not the selected SwiftPM product. Review the existing link before migrating."
        case .projectEncodingFailed(let path):
            return "Could not encode and check the proposed Xcode project edits: \(path)"
        case .productLinkUnverified(let product, let target, let status):
            return "Could not verify the SwiftPM product '\(product)' in target '\(target)': \(status.rawValue)."
        }
    }
}

/// Editor for modifying an Xcode project to support SwiftPM migration.
public struct XcodeProjectEditor: Sendable {
    
    public init() {}
    
    /// Adds a SwiftPM package reference to the project.
    ///
    /// - Parameters:
    ///   - repositoryURL: The URL of the package repository.
    ///   - requirement: The version requirement for the package.
    ///   - projectPath: The path to the `.xcodeproj` file.
    /// - Throws: An error if the project cannot be opened, modified, or saved.
    public func addSwiftPMPackage(
        repositoryURL: String,
        requirement: SwiftPMVersionRequirement,
        to projectPath: String
    ) throws {
        let xcodeproj = try openProject(at: projectPath)
        if try addPackage(repositoryURL: repositoryURL, requirement: requirement, to: xcodeproj.pbxproj, projectPath: projectPath) {
            try saveProject(xcodeproj, at: projectPath)
        }
    }

    private func addPackage(
        repositoryURL: String,
        requirement: SwiftPMVersionRequirement,
        to pbxproj: PBXProj,
        projectPath: String
    ) throws -> Bool {
        guard let project = pbxproj.rootObject else {
            throw XcodeProjectEditorError.invalidProject(projectPath)
        }

        let targetRepositoryURL = normalizeRepositoryURL(repositoryURL)

        let existingPackages = project.remotePackages.filter {
            hasSameRepository($0.repositoryURL, as: targetRepositoryURL)
        }
        if !existingPackages.isEmpty {
            guard existingPackages.allSatisfy({
                swiftPMRequirement(from: $0.versionRequirement) == requirement
            }) else {
                throw XcodeProjectEditorError.packageRequirementConflict(repositoryURL)
            }
            return false
        }

        // Convert SwiftPMVersionRequirement to XCRemoteSwiftPackageReference.VersionRequirement
        let versionReq: XCRemoteSwiftPackageReference.VersionRequirement
        switch requirement {
        case .from(let version):
            versionReq = .upToNextMajorVersion(version)
        case .upToNextMinor(let version):
            versionReq = .upToNextMinorVersion(version)
        case .exact(let version):
            versionReq = .exact(version)
        case .range(let from, let to):
            versionReq = .range(from: from, to: to)
        case .branch(let name):
            versionReq = .branch(name)
        case .revision(let rev):
            versionReq = .revision(rev)
        }

        let packageRef = XCRemoteSwiftPackageReference(
            repositoryURL: targetRepositoryURL,
            versionRequirement: versionReq
        )
        
        pbxproj.add(object: packageRef)
        project.remotePackages.append(packageRef)
        return true
    }
    
    /// Links a SwiftPM product to a specific target in the project.
    ///
    /// - Parameters:
    ///   - productName: The name of the SwiftPM product.
    ///   - targetName: The name of the native target to link against.
    ///   - repositoryURL: The URL of the package repository (used to find the package reference).
    ///   - projectPath: The path to the `.xcodeproj` file.
    /// - Throws: An error if the target, package, or build phases cannot be found or updated.
    public func linkSwiftPMProduct(
        productName: String,
        toTarget targetName: String,
        repositoryURL: String,
        in projectPath: String
    ) throws {
        let xcodeproj = try openProject(at: projectPath)
        try linkProduct(
            productName: productName, targetName: targetName, repositoryURL: repositoryURL,
            in: xcodeproj.pbxproj, projectPath: projectPath
        )
        try saveProject(xcodeproj, at: projectPath)
    }

    /// Rehearses the same package and product operations as apply, confined to
    /// an in-memory project graph. Encode and reload to check actual PBX links.
    package func checkEdits(
        at projectPath: String,
        packages: [(repositoryURL: String, requirement: SwiftPMVersionRequirement)],
        links: [(repositoryURL: String, productName: String, targetName: String)]
    ) throws {
        let project = try openProject(at: projectPath).pbxproj
        for package in packages {
            _ = try addPackage(repositoryURL: package.repositoryURL, requirement: package.requirement, to: project, projectPath: projectPath)
        }
        for link in links {
            try linkProduct(
                productName: link.productName, targetName: link.targetName, repositoryURL: link.repositoryURL,
                in: project, projectPath: projectPath
            )
        }

        let decoded: PBXProj
        do {
            guard let data = try project.dataRepresentation(outputSettings: PBXOutputSettings()) else {
                throw XcodeEditCheckError.projectEncodingFailed(projectPath)
            }
            decoded = try PBXProj(data: data)
        } catch {
            throw XcodeEditCheckError.projectEncodingFailed(projectPath)
        }
        guard let root = try decoded.rootProject() else {
            throw XcodeEditCheckError.projectEncodingFailed(projectPath)
        }
        for package in packages {
            let existing = root.remotePackages.filter {
                hasSameRepository($0.repositoryURL, as: package.repositoryURL)
            }
            guard !existing.isEmpty, existing.allSatisfy({
                swiftPMRequirement(from: $0.versionRequirement) == package.requirement
            }) else {
                throw XcodeEditCheckError.projectEncodingFailed(projectPath)
            }
        }
        for link in links {
            let expected = XcodeProductLink(repositoryURL: link.repositoryURL, productName: link.productName, targetName: link.targetName)
            let status = expected.status(in: root, projectPath: projectPath)
            guard status == .linked else {
                throw XcodeEditCheckError.productLinkUnverified(product: link.productName, target: link.targetName, status: status)
            }
        }
    }

    private func linkProduct(
        productName: String,
        targetName: String,
        repositoryURL: String,
        in pbxproj: PBXProj,
        projectPath: String
    ) throws {
        guard let target = pbxproj.nativeTargets.first(where: { $0.name == targetName }) else {
            throw XcodeProjectEditorError.targetNotFound(targetName)
        }
        
        // Find the remote package reference via the project's packages
        guard let project = try? pbxproj.rootProject() else {
            throw XcodeProjectEditorError.invalidProject("Cannot find root project")
        }

        let targetRepositoryURL = normalizeRepositoryURL(repositoryURL)
        guard let package = project.remotePackages.first(where: { hasSameRepository($0.repositoryURL, as: targetRepositoryURL) }) else {
            throw XcodeProjectEditorError.packageReferenceNotFound(repositoryURL)
        }

        let productDependency: XCSwiftPackageProductDependency
        if let existing = target.packageProductDependencies?.first(where: {
            $0.productName == productName && hasSameRepository($0.package?.repositoryURL, as: targetRepositoryURL)
        }) {
            productDependency = existing
        } else {
            let dependency = XCSwiftPackageProductDependency(
                productName: productName,
                package: package
            )
            pbxproj.add(object: dependency)

            if target.packageProductDependencies == nil {
                target.packageProductDependencies = []
            }
            target.packageProductDependencies?.append(dependency)
            productDependency = dependency
        }

        guard let phase = try target.frameworksBuildPhase() else {
            throw XcodeProjectEditorError.buildPhaseNotFound(targetName)
        }

        let existingFiles = phase.files ?? []
        let alreadyLinked = existingFiles.contains {
            $0.product?.uuid == productDependency.uuid
        }
        if !alreadyLinked {
            // A same-named non-package file or a different product reference
            // does not prove that the selected SwiftPM product is linked.
            guard !existingFiles.contains(where: {
                let fileNames = [$0.file?.name, $0.file?.path.map { ($0 as NSString).lastPathComponent }]
                return fileNames.contains(productName) || fileNames.contains("\(productName).framework")
                    || fileNames.contains("\(productName).xcframework") || $0.product?.productName == productName
            }) else {
                throw XcodeEditCheckError.frameworkNameConflict(product: productName, target: targetName)
            }
            let buildFile = PBXBuildFile(product: productDependency)
            pbxproj.add(object: buildFile)
            phase.files = existingFiles + [buildFile]
        }

        let expected = XcodeProductLink(repositoryURL: targetRepositoryURL, productName: productName, targetName: targetName)
        let status = expected.status(in: project, projectPath: projectPath)
        guard status == .linked else {
            throw XcodeEditCheckError.productLinkUnverified(product: productName, target: targetName, status: status)
        }
    }

    // MARK: - Private Helpers
    
    private func openProject(at path: String) throws -> XcodeProj {
        let projectPath = Path(path)
        guard projectPath.exists else {
            throw XcodeProjectEditorError.projectNotFound(path)
        }
        
        do {
            try XcodeProjectFormatGuard.validate(at: path)
            return try XcodeProj(pathString: path)
        } catch let error as UnsupportedXcodeProjectFormatError {
            throw error
        } catch {
            throw XcodeProjectEditorError.invalidProject(path)
        }
    }
    
    private func saveProject(_ xcodeproj: XcodeProj, at path: String) throws {
        do {
            // Recheck immediately before writing in case the directory changed
            // after openProject. This is not a filesystem-wide atomicity claim.
            try XcodeProjectFormatGuard.validate(at: path)
            // Package mutations only change the PBX graph. Writing the whole
            // XcodeProj also reserializes unrelated workspaces, schemes, and
            // breakpoint files, creating out-of-scope apply deltas.
            try xcodeproj.writePBXProj(
                path: Path(path),
                override: true,
                outputSettings: PBXOutputSettings()
            )
        } catch let error as UnsupportedXcodeProjectFormatError {
            throw error
        } catch {
            throw XcodeProjectEditorError.saveFailed(path)
        }
    }

    private func normalizeRepositoryURL(_ repositoryURL: String) -> String {
        RepositoryIdentity.normalized(repositoryURL)
    }

    private func hasSameRepository(_ lhs: String?, as rhs: String) -> Bool {
        guard let lhs = lhs else { return false }
        return RepositoryIdentity.matches(lhs, rhs)
    }

    private func swiftPMRequirement(
        from requirement: XCRemoteSwiftPackageReference.VersionRequirement?
    ) -> SwiftPMVersionRequirement? {
        guard let requirement else { return nil }
        switch requirement {
        case .upToNextMajorVersion(let version): return .from(version)
        case .upToNextMinorVersion(let version): return .upToNextMinor(version)
        case .exact(let version): return .exact(version)
        case .range(let from, let to): return .range(from: from, to: to)
        case .branch(let name): return .branch(name)
        case .revision(let revision): return .revision(revision)
        }
    }
}
