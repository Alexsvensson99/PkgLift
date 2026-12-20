// PkgLiftXcode/XcodeProjectAnalyzer.swift
// Analyzes Xcode projects using XcodeProj.

import Foundation
import XcodeProj
import PathKit
import PkgLiftCore

/// Result of an Xcode project analysis.
public struct XcodeAnalysisResult: Sendable {
    public let projectInfo: ProjectInfo
    public let swiftPMState: SwiftPMState
    public let targets: [TargetInfo]
    public let hasCocoaPodsIntegration: Bool
    public let hasCarthageIntegration: Bool
    
    public init(
        projectInfo: ProjectInfo,
        swiftPMState: SwiftPMState,
        targets: [TargetInfo],
        hasCocoaPodsIntegration: Bool,
        hasCarthageIntegration: Bool = false
    ) {
        self.projectInfo = projectInfo
        self.swiftPMState = swiftPMState
        self.targets = targets
        self.hasCocoaPodsIntegration = hasCocoaPodsIntegration
        self.hasCarthageIntegration = hasCarthageIntegration
    }
}

/// Errors that can occur during Xcode project analysis.
public enum XcodeProjectAnalyzerError: Error, LocalizedError, Sendable {
    case projectNotFound(String)
    case invalidProject(String)
    case projectOutsideRoot(project: String, root: String)
    
    public var errorDescription: String? {
        switch self {
        case .projectNotFound(let path):
            return "Xcode project not found at path: \(path)"
        case .invalidProject(let path):
            return "Invalid or corrupted Xcode project at path: \(path)"
        case .projectOutsideRoot(let project, let root):
            return "Xcode project '\(project)' is outside the selected root '\(root)'."
        }
    }
}

/// Main analyzer for Xcode projects.
public struct XcodeProjectAnalyzer: Sendable {
    
    public init() {}
    
    /// Analyzes an Xcode project at the given path.
    ///
    /// Project and xcconfig paths are resolved through symlinks and must remain
    /// within `rootPath`. When omitted, the project's parent is the root.
    ///
    /// - Parameters:
    ///   - path: The absolute path to the `.xcodeproj` file.
    ///   - rootPath: The containment root for the project and its xcconfigs.
    /// - Returns: An `XcodeAnalysisResult` containing the project information and SwiftPM state.
    /// - Throws: An error if the project cannot be opened or parsed.
    public func analyzeProject(
        at path: String,
        containedIn rootPath: String? = nil
    ) throws -> XcodeAnalysisResult {
        try analyzeProject(at: path, containedIn: rootPath, checking: []).analysis
    }

    package func analyzeProject(
        at path: String,
        containedIn rootPath: String? = nil,
        checking links: [XcodeProductLink]
    ) throws -> (analysis: XcodeAnalysisResult, linkChecks: [XcodeProductLink.Status]) {
        let projectURL = URL(fileURLWithPath: path, isDirectory: true)
            .standardized
            .resolvingSymlinksInPath()
        let projectPath = Path(projectURL.path)
        guard projectPath.exists else {
            throw XcodeProjectAnalyzerError.projectNotFound(path)
        }

        let rootURL = URL(
            fileURLWithPath: rootPath ?? projectURL.deletingLastPathComponent().path,
            isDirectory: true
        )
        .standardized
        .resolvingSymlinksInPath()
        guard Self.isContained(projectURL.path, in: rootURL.path) else {
            throw XcodeProjectAnalyzerError.projectOutsideRoot(
                project: projectURL.path,
                root: rootURL.path
            )
        }
        
        let xcodeproj: XcodeProj
        do {
            try XcodeProjectFormatGuard.validate(at: projectURL.path)
            xcodeproj = try XcodeProj(pathString: projectURL.path)
        } catch let error as UnsupportedXcodeProjectFormatError {
            throw error
        } catch {
            throw XcodeProjectAnalyzerError.invalidProject(path)
        }
        
        var targetInfos: [TargetInfo] = []
        var hasCocoaPodsIntegration = false
        var hasCarthageIntegration = false

        guard let pbxProject = try xcodeproj.pbxproj.rootProject() else {
            throw XcodeProjectAnalyzerError.invalidProject(path)
        }
        
        let nativeTargets = xcodeproj.pbxproj.nativeTargets
        
        for target in nativeTargets {
            // Extract target info
            let targetName = target.name
            let targetType = target.productType?.rawValue ?? "unknown"
            
            let environment = effectiveEnvironment(
                for: target,
                project: pbxProject,
                projectPath: projectPath,
                rootURL: rootURL
            )
            
            let targetInfo = TargetInfo(
                name: targetName,
                type: targetType,
                platform: environment?.platform,
                deploymentTarget: environment?.deploymentTarget,
                sourceProfile: sourceProfile(for: target, project: pbxProject, projectPath: projectPath, rootURL: rootURL)
            )
            targetInfos.append(targetInfo)
            
            // Detect CocoaPods integration
            // Looks for [CP] build phases — note: name() is a function, not a property
            let buildPhases = target.buildPhases
            for phase in buildPhases {
                if let phaseName = phase.name(), phaseName.hasPrefix("[CP]") {
                    hasCocoaPodsIntegration = true
                }
                if Self.hasCarthageEvidence(in: phase) {
                    hasCarthageIntegration = true
                }
            }
            
            // Looks for Pods framework references
            if let frameworksBuildPhase = try target.frameworksBuildPhase() {
                if let files = frameworksBuildPhase.files {
                    for file in files {
                        if let fileRef = file.file {
                            if let name = fileRef.name, name.hasPrefix("Pods_") {
                                hasCocoaPodsIntegration = true
                            }
                            if Self.isCarthageBuildPath(fileRef.path)
                                || Self.isCarthageBuildPath(fileRef.name) {
                                hasCarthageIntegration = true
                            }
                        }
                    }
                }
            }
        }

        // XcodeProj exposes PBX objects through dictionary-backed collections,
        // whose iteration order is not a stable serialization contract. Keep
        // project analysis JSON deterministic across otherwise identical runs.
        targetInfos.sort {
            if $0.name != $1.name { return $0.name < $1.name }
            if $0.type != $1.type { return $0.type < $1.type }
            if $0.platform != $1.platform { return ($0.platform ?? "") < ($1.platform ?? "") }
            if $0.deploymentTarget != $1.deploymentTarget {
                return ($0.deploymentTarget ?? "") < ($1.deploymentTarget ?? "")
            }
            return sourceProfileSortKey($0.sourceProfile)
                .lexicographicallyPrecedes(sourceProfileSortKey($1.sourceProfile))
        }
        
        let projectInfo = ProjectInfo(
            projectPath: path,
            workspacePath: nil,
            targets: targetInfos
        )
        
        // Detect existing SwiftPM package references via PBXProject.packages
        var swiftPMPackages: [SwiftPMDependency] = []
        
        let remotePackages = pbxProject.remotePackages
        
        for package in remotePackages {
            guard let repositoryURL = package.repositoryURL else { continue }
            
            var requirement: SwiftPMVersionRequirement? = nil
            if let versionReq = package.versionRequirement {
                switch versionReq {
                case .upToNextMajorVersion(let version):
                    requirement = .from(version)
                case .upToNextMinorVersion(let version):
                    requirement = .upToNextMinor(version)
                case .exact(let version):
                    requirement = .exact(version)
                case .branch(let branchName):
                    requirement = .branch(branchName)
                case .revision(let rev):
                    requirement = .revision(rev)
                case .range(let from, let to):
                    requirement = .range(from: from, to: to)
                }
            }
            
            // Find linked products for this package
            var packageLinkedProducts: [LinkedProduct] = []
            for target in nativeTargets {
                if let dependencies = target.packageProductDependencies {
                    for dependency in dependencies {
                        if dependency.package == package {
                            packageLinkedProducts.append(LinkedProduct(productName: dependency.productName, targetName: target.name))
                        }
                    }
                }
            }
            packageLinkedProducts.sort {
                if $0.targetName != $1.targetName {
                    return $0.targetName < $1.targetName
                }
                return $0.productName < $1.productName
            }
            
            let swiftPMDependency = SwiftPMDependency(
                repositoryURL: repositoryURL,
                requirement: requirement,
                linkedProducts: packageLinkedProducts
            )
            swiftPMPackages.append(swiftPMDependency)
        }
        swiftPMPackages.sort {
            let lhsIdentity = RepositoryIdentity.normalized($0.repositoryURL)
            let rhsIdentity = RepositoryIdentity.normalized($1.repositoryURL)
            if lhsIdentity != rhsIdentity { return lhsIdentity < rhsIdentity }
            if $0.repositoryURL != $1.repositoryURL {
                return $0.repositoryURL < $1.repositoryURL
            }

            let lhsRequirement = requirementSortKey($0.requirement)
            let rhsRequirement = requirementSortKey($1.requirement)
            if lhsRequirement != rhsRequirement {
                return lhsRequirement.lexicographicallyPrecedes(rhsRequirement)
            }

            let lhsProducts = linkedProductSortKey($0.linkedProducts)
            let rhsProducts = linkedProductSortKey($1.linkedProducts)
            return lhsProducts.lexicographicallyPrecedes(rhsProducts)
        }
        
        let parentPath = Path(path).parent()
        let packageResolvedPath = parentPath + Path("project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        let hasPackageResolved = packageResolvedPath.exists
        
        let swiftPMState = SwiftPMState(
            packages: swiftPMPackages,
            hasPackageResolved: hasPackageResolved
        )
        
        let analysis = XcodeAnalysisResult(
            projectInfo: projectInfo,
            swiftPMState: swiftPMState,
            targets: targetInfos,
            hasCocoaPodsIntegration: hasCocoaPodsIntegration,
            hasCarthageIntegration: hasCarthageIntegration
        )
        return (analysis, links.map { $0.status(in: pbxProject, projectPath: projectPath.string) })
    }

    private static func hasCarthageEvidence(in phase: PBXBuildPhase) -> Bool {
        let commonPaths = (phase.inputFileListPaths ?? []) + (phase.outputFileListPaths ?? [])
        if commonPaths.contains(where: isCarthageBuildPath) {
            return true
        }

        guard let shellPhase = phase as? PBXShellScriptBuildPhase else { return false }
        if (shellPhase.inputPaths + shellPhase.outputPaths).contains(where: isCarthageBuildPath) {
            return true
        }
        guard let script = shellPhase.shellScript else { return false }
        return script.components(separatedBy: .newlines).contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
            return isCarthageBuildPath(trimmed) || invokesCarthage(trimmed)
        }
    }

    private static func isCarthageBuildPath(_ value: String?) -> Bool {
        guard let value else { return false }
        let normalized = value.replacingOccurrences(of: "\\", with: "/").lowercased()
        return normalized == "carthage/build"
            || normalized.hasPrefix("carthage/build/")
            || normalized.hasSuffix("/carthage/build")
            || normalized.contains("/carthage/build/")
    }

    private static func invokesCarthage(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count >= 2 else { return false }
        let command = words[0].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        guard URL(fileURLWithPath: command).lastPathComponent.lowercased() == "carthage" else {
            return false
        }
        return ["bootstrap", "build", "copy-frameworks", "update"].contains(words[1])
    }

    /// Language membership remains PBX-derived; header evidence reads only
    /// bounded, contained compiled C-family sources and their local headers.
    private func sourceProfile(
        for target: PBXNativeTarget,
        project: PBXProject,
        projectPath: Path,
        rootURL: URL
    ) -> TargetSourceProfile {
        var languages: [SourceLanguage] = []
        var completeness: SourceProfileCompleteness = .complete
        var sourceURLs: [URL] = []
        var importsIncomplete = false

        if target.fileSystemSynchronizedGroups?.isEmpty == false {
            completeness = .incomplete
            importsIncomplete = true
        }
        do {
            for buildFile in try target.sourcesBuildPhase()?.files ?? [] {
                if Self.hasNonEmptyCompilerFlags(buildFile) {
                    completeness = .incomplete
                    importsIncomplete = true
                }
                guard let reference = buildFile.file as? PBXFileReference,
                      let fileType = reference.explicitFileType ?? reference.lastKnownFileType,
                      let language = Self.sourceLanguage(forPBXFileType: fileType) else {
                    completeness = .incomplete
                    importsIncomplete = true
                    continue
                }
                languages.append(language)
                if language != .swift {
                    if let path = try reference.fullPath(sourceRoot: projectPath.parent()),
                       !path.string.contains("$("), !path.string.contains("${") {
                        sourceURLs.append(URL(fileURLWithPath: path.string))
                    } else {
                        importsIncomplete = true
                    }
                }
            }
        } catch {
            completeness = .incomplete
            importsIncomplete = true
        }

        // Prefix/bridging headers may introduce imports even in a Swift target.
        // Inspect every configuration conservatively, including inherited values.
        let projectConfigurations = project.buildConfigurationList?.buildConfigurations ?? []
        let targetConfigurations = target.buildConfigurationList?.buildConfigurations ?? []
        if !languages.isEmpty,
           targetConfigurations.isEmpty || projectConfigurations.isEmpty
            || targetConfigurations.contains(where: { targetConfiguration in
                projectConfigurations.filter { $0.name == targetConfiguration.name }.count != 1
            }) {
            importsIncomplete = true
        }
        let configurations = projectConfigurations + targetConfigurations
        for configuration in configurations {
            let base = baseConfigurationSettings(
                for: configuration, projectPath: projectPath, rootURL: rootURL,
                settingsOfInterest: Self.headerImportSettings
            )
            guard case .known(let baseSettings) = base else {
                importsIncomplete = true
                continue
            }
            for settings in [baseSettings, configuration.buildSettings] {
                for (key, setting) in settings where Self.headerImportSettings.contains(where: {
                    key == $0 || isVariant(key, of: $0)
                }) {
                    guard Self.headerImportSettings.contains(key) else {
                        importsIncomplete = true
                        continue
                    }
                    if key.hasPrefix("OTHER_") {
                        // Admit only a bounded grammar of import-neutral defines
                        // and CocoaPods module-map flags, never arbitrary options.
                        let rawValue: String
                        switch setting {
                        case .string(let value): rawValue = value
                        case .array(let values): rawValue = values.joined(separator: " ")
                        }
                        if !HeaderImportCompilerFlags.accepts(value: rawValue, setting: key) {
                            importsIncomplete = true
                        }
                        continue
                    }
                    guard case .string(let rawValue) = setting else {
                        importsIncomplete = true
                        continue
                    }
                    let value = normalizedSettingValue(rawValue)
                    if value.isEmpty || value == "$(inherited)" { continue }
                    let expanded = value
                        .replacingOccurrences(of: "$(SRCROOT)", with: projectPath.parent().string)
                        .replacingOccurrences(of: "${SRCROOT}", with: projectPath.parent().string)
                        .replacingOccurrences(of: "$(PROJECT_DIR)", with: projectPath.parent().string)
                        .replacingOccurrences(of: "${PROJECT_DIR}", with: projectPath.parent().string)
                    guard !expanded.contains("$("), !expanded.contains("${") else {
                        importsIncomplete = true
                        continue
                    }
                    let path = Path(expanded)
                    sourceURLs.append(URL(fileURLWithPath:
                        (path.isAbsolute ? path : projectPath.parent() + path).string
                    ))
                }
            }
        }
        let inspectedImports = HeaderImportInspector().inspect(files: sourceURLs, root: rootURL)
        let headerImports: TargetHeaderImportStatus?
        if inspectedImports == .requiresReview {
            // Preserve an actionable finding even if another input is unknown.
            headerImports = .requiresReview
        } else if importsIncomplete || inspectedImports == .incomplete {
            headerImports = .incomplete
        } else if languages.contains(where: { $0 != .swift }) || !sourceURLs.isEmpty {
            headerImports = .clear
        } else {
            headerImports = nil
        }
        return TargetSourceProfile(
            languages: languages, completeness: completeness, headerImports: headerImports
        )
    }

    private static func hasNonEmptyCompilerFlags(_ buildFile: PBXBuildFile) -> Bool {
        guard let setting = buildFile.settings?["COMPILER_FLAGS"] else { return false }
        switch setting {
        case .string(let value):
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .array(let values):
            return values.contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    private static func sourceLanguage(forPBXFileType fileType: String) -> SourceLanguage? {
        switch fileType {
        case "sourcecode.swift": .swift
        case "sourcecode.c.objc": .objectiveC
        case "sourcecode.cpp.objcpp": .objectiveCPlusPlus
        case "sourcecode.c.c": .c
        case "sourcecode.cpp.cpp": .cPlusPlus
        default: nil
        }
    }

    private func sourceProfileSortKey(_ profile: TargetSourceProfile?) -> [String] {
        guard let profile else { return [""] }
        return [profile.completeness.rawValue, profile.headerImports?.rawValue ?? ""] + profile.languages.map(\.rawValue)
    }

    /// Filtered links need a single proven destination family. Use the same
    /// project-local xcconfig boundary in the editor and the verifier.
    func platformForFilteredLink(for target: PBXNativeTarget, project: PBXProject, projectPath: String) -> String? {
        let url = URL(fileURLWithPath: projectPath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        return effectiveEnvironment(
            for: target, project: project, projectPath: Path(url.path),
            rootURL: url.deletingLastPathComponent(), checkingFilteredLink: true
        )?.platform
    }

    /// Resolves the platform settings that Xcode applies to every target configuration.
    ///
    /// Xcode applies project configuration settings before target configuration settings.
    /// Each configuration may in turn be backed by an xcconfig. We only report an
    /// environment when every target configuration produces the same concrete result;
    /// returning `nil` is safer than selecting an arbitrary Debug or Release value.
    private func effectiveEnvironment(
        for target: PBXNativeTarget,
        project: PBXProject,
        projectPath: Path,
        rootURL: URL,
        checkingFilteredLink: Bool = false
    ) -> TargetEnvironment? {
        guard let targetConfigurations = target.buildConfigurationList?.buildConfigurations,
              !targetConfigurations.isEmpty else {
            return nil
        }

        let projectConfigurations = project.buildConfigurationList?.buildConfigurations ?? []
        if checkingFilteredLink {
            guard projectConfigurations.count == targetConfigurations.count,
                  Set(targetConfigurations.map(\.name)).count == targetConfigurations.count else { return nil }
        }
        var environments = Set<TargetEnvironment>()

        for targetConfiguration in targetConfigurations {
            let matchingProjectConfigurations = projectConfigurations.filter {
                $0.name == targetConfiguration.name
            }

            guard matchingProjectConfigurations.count == 1 else {
                // Xcode normally pairs target and project configurations by name.
                // A missing or duplicate pair leaves the effective setting unknown.
                return nil
            }
            let projectConfiguration = matchingProjectConfigurations[0]

            guard let environment = resolveEnvironment(
                targetConfiguration: targetConfiguration,
                projectConfiguration: projectConfiguration,
                projectPath: projectPath,
                rootURL: rootURL,
                checkingFilteredLink: checkingFilteredLink
            ) else {
                return nil
            }
            environments.insert(environment)
        }

        guard environments.count == 1 else { return nil }
        return environments.first
    }

    private func resolveEnvironment(
        targetConfiguration: XCBuildConfiguration,
        projectConfiguration: XCBuildConfiguration?,
        projectPath: Path,
        rootURL: URL,
        checkingFilteredLink: Bool
    ) -> TargetEnvironment? {
        let settings = checkingFilteredLink
            ? Self.relevantEnvironmentSettings.union(["SUPPORTED_PLATFORMS", "SUPPORTS_MACCATALYST"])
            : Self.relevantEnvironmentSettings
        let projectBaseSettings = projectConfiguration.map {
            baseConfigurationSettings(
                for: $0,
                projectPath: projectPath,
                rootURL: rootURL,
                settingsOfInterest: settings
            )
        } ?? .known([:])
        let projectSettings = projectConfiguration.map(\.buildSettings) ?? [:]
        let targetBaseSettings = baseConfigurationSettings(
            for: targetConfiguration,
            projectPath: projectPath,
            rootURL: rootURL,
            settingsOfInterest: settings
        )

        let layers: [BuildSettingsLayer] = [
            projectBaseSettings,
            .known(projectSettings),
            targetBaseSettings,
            .known(targetConfiguration.buildSettings),
        ]

        var resolvedPlatforms = Set<String>()
        var deploymentTarget: String?

        for (setting, platform) in Self.deploymentTargetSettings {
            switch resolve(setting: setting, from: layers) {
            case .missing:
                continue
            case .unresolved:
                return nil
            case .value(let value):
                resolvedPlatforms.insert(platform)
                deploymentTarget = value
            }
        }

        var hasConcreteSDK = false
        switch resolve(setting: "SDKROOT", from: layers) {
        case .missing:
            break
        case .unresolved:
            return nil
        case .value(let sdkRoot):
            if sdkRoot.caseInsensitiveCompare("auto") == .orderedSame {
                break
            }
            guard let platform = platform(forSDKRoot: sdkRoot) else { return nil }
            hasConcreteSDK = true
            resolvedPlatforms.insert(platform)
        }

        guard resolvedPlatforms.count == 1, let platform = resolvedPlatforms.first else {
            return nil
        }

        if checkingFilteredLink {
            // SDKROOT is a default. SUPPORTED_PLATFORMS can add destinations,
            // and a deployment target by itself does not restrict them.
            switch resolve(setting: "SUPPORTED_PLATFORMS", from: layers) {
            case .missing:
                guard hasConcreteSDK else { return nil }
            case .unresolved:
                return nil
            case .value(let value):
                let sdks = value.split(whereSeparator: \.isWhitespace)
                guard !sdks.isEmpty, sdks.allSatisfy({ self.platform(forSDKRoot: String($0)) == platform }) else {
                    return nil
                }
            }
            // Catalyst uses a distinct platform environment (ios-macabi).
            switch resolve(setting: "SUPPORTS_MACCATALYST", from: layers) {
            case .missing, .value("NO"): break
            default: return nil
            }
            // Different minimum OS versions can still share one platform filter.
            return TargetEnvironment(platform: platform, deploymentTarget: nil)
        }

        return TargetEnvironment(platform: platform, deploymentTarget: deploymentTarget)
    }

    private func baseConfigurationSettings(
        for configuration: XCBuildConfiguration,
        projectPath: Path,
        rootURL: URL,
        settingsOfInterest: Set<String> = Self.relevantEnvironmentSettings
    ) -> BuildSettingsLayer {
        let configurationPath: Path?

        do {
            if let baseConfiguration = configuration.baseConfiguration {
                configurationPath = try baseConfiguration.fullPath(sourceRoot: projectPath.parent())
            } else if let anchor = configuration.baseConfigurationAnchor,
                      let relativePath = configuration.baseConfigurationReferenceRelativePath,
                      let anchorPath = try anchor.fullPath(sourceRoot: projectPath.parent()) {
                configurationPath = anchorPath + Path(relativePath)
            } else {
                return .known([:])
            }
        } catch {
            return .unavailable
        }

        guard let configurationPath else { return .unavailable }

        do {
            var activeIncludes = Set<String>()
            var readBudget = XCConfigReadBudget()
            let settings = try relevantXCConfigSettings(
                at: configurationPath,
                rootURL: rootURL,
                activeIncludes: &activeIncludes,
                readBudget: &readBudget,
                settingsOfInterest: settingsOfInterest
            )
            return .known(settings)
        } catch {
            // An unreadable or unsupported xcconfig might contain a relevant
            // higher-precedence setting. Preserve safety by refusing to infer.
            return .unavailable
        }
    }

    /// Parses only the platform settings needed by PkgLift. Xcode resolves all
    /// includes before interpreting a file's own settings, so local assignments
    /// always override included assignments regardless of their textual position.
    /// Unsupported constructs that could affect these settings fail closed.
    private func relevantXCConfigSettings(
        at path: Path,
        rootURL: URL,
        activeIncludes: inout Set<String>,
        readBudget: inout XCConfigReadBudget,
        settingsOfInterest: Set<String>
    ) throws -> BuildSettings {
        let canonicalURL = URL(fileURLWithPath: path.string)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let canonicalPath = canonicalURL.path

        guard Self.isContained(canonicalPath, in: rootURL.path) else {
            throw XCConfigResolutionError.outsideRoot
        }
        guard FileManager.default.fileExists(atPath: canonicalPath) else {
            throw XCConfigResolutionError.missingRequiredInclude
        }
        guard activeIncludes.insert(canonicalPath).inserted else {
            throw XCConfigResolutionError.includeCycle
        }
        defer { activeIncludes.remove(canonicalPath) }

        let resourceValues: URLResourceValues
        do {
            resourceValues = try canonicalURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]
            )
        } catch {
            throw XCConfigResolutionError.unreadable
        }
        guard resourceValues.isRegularFile == true,
              let fileSize = resourceValues.fileSize,
              fileSize >= 0 else {
            throw XCConfigResolutionError.notRegularFile
        }
        guard fileSize <= Self.maximumXCConfigFileBytes,
              readBudget.fileCount < Self.maximumXCConfigFileCount,
              readBudget.totalBytes <= Self.maximumXCConfigTotalBytes - fileSize else {
            throw XCConfigResolutionError.readBudgetExceeded
        }
        readBudget.fileCount += 1
        readBudget.totalBytes += fileSize

        let contents: String
        do {
            contents = try String(contentsOf: canonicalURL, encoding: .utf8)
        } catch {
            throw XCConfigResolutionError.unreadable
        }

        var includeDirectives: [XCConfigIncludeDirective] = []
        var localSettings: BuildSettings = [:]
        var continuingUnrelatedSetting = false

        for rawLine in contents.components(separatedBy: .newlines) {
            let line = removingLineComment(from: rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if continuingUnrelatedSetting {
                continuingUnrelatedSetting = line.hasSuffix("\\")
                continue
            }
            guard !line.isEmpty else { continue }

            if line.hasSuffix("\\") {
                if line.hasPrefix("#include") || relevantSettingPrefix(in: line, settingsOfInterest: settingsOfInterest) != nil {
                    throw XCConfigResolutionError.unsupportedRelevantSyntax
                }
                continuingUnrelatedSetting = true
                continue
            }

            if line.hasPrefix("#include") {
                includeDirectives.append(try parseIncludeDirective(line))
                continue
            }

            if line.hasPrefix("#") {
                throw XCConfigResolutionError.unsupportedDirective
            }

            guard let settingName = relevantSettingPrefix(in: line, settingsOfInterest: settingsOfInterest) else { continue }
            guard !line.contains("/*"), !line.contains("*/") else {
                throw XCConfigResolutionError.unsupportedRelevantSyntax
            }
            guard let equalsIndex = line.firstIndex(of: "=") else {
                throw XCConfigResolutionError.unsupportedRelevantSyntax
            }

            let leftHandSide = line[..<equalsIndex]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard leftHandSide == settingName else {
                // Conditional selectors and operators such as += or ?= require
                // Xcode's full evaluation environment, so they remain unknown.
                throw XCConfigResolutionError.unsupportedRelevantSyntax
            }

            var value = line[line.index(after: equalsIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasSuffix(";") {
                value.removeLast()
                value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !value.isEmpty else {
                throw XCConfigResolutionError.unsupportedRelevantSyntax
            }
            localSettings[settingName] = .string(value)
        }

        var settings: BuildSettings = [:]
        let includingDirectory = Path(canonicalPath).parent()
        for directive in includeDirectives {
            if let includePath = resolveIncludePath(
                directive.path,
                relativeTo: includingDirectory
            ) {
                let included = try relevantXCConfigSettings(
                    at: includePath,
                    rootURL: rootURL,
                    activeIncludes: &activeIncludes,
                    readBudget: &readBudget,
                    settingsOfInterest: settingsOfInterest
                )
                settings.merge(included, uniquingKeysWith: { _, included in included })
            } else if !directive.optional {
                throw XCConfigResolutionError.missingRequiredInclude
            }
        }
        settings.merge(localSettings, uniquingKeysWith: { _, local in local })
        return settings
    }

    private func parseIncludeDirective(_ line: String) throws -> XCConfigIncludeDirective {
        let optional: Bool
        let keyword: String
        if line.hasPrefix("#include?") {
            optional = true
            keyword = "#include?"
        } else {
            optional = false
            keyword = "#include"
        }

        let remainder = line.dropFirst(keyword.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard remainder.first == "\"" else {
            throw XCConfigResolutionError.unsupportedDirective
        }

        let pathStart = remainder.index(after: remainder.startIndex)
        guard let pathEnd = remainder[pathStart...].firstIndex(of: "\"") else {
            throw XCConfigResolutionError.unsupportedDirective
        }
        let includePath = String(remainder[pathStart..<pathEnd])
        let trailing = remainder[remainder.index(after: pathEnd)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !includePath.isEmpty,
              trailing.isEmpty,
              !includePath.contains("$("),
              !includePath.contains("${") else {
            throw XCConfigResolutionError.unsupportedDirective
        }

        return XCConfigIncludeDirective(path: includePath, optional: optional)
    }

    private func resolveIncludePath(
        _ includePath: String,
        relativeTo includingDirectory: Path
    ) -> Path? {
        let rawPath = Path(includePath)
        let resolvedPath = rawPath.isAbsolute ? rawPath : includingDirectory + rawPath
        return resolvedPath.exists ? resolvedPath : nil
    }

    private func relevantSettingPrefix(in line: String, settingsOfInterest: Set<String>) -> String? {
        for settingName in settingsOfInterest where line.hasPrefix(settingName) {
            let remainder = line.dropFirst(settingName.count)
            guard let first = remainder.first else { return settingName }
            if first.isWhitespace || first == "=" || first == "[" || first == "+" || first == "?" {
                return settingName
            }
        }
        return nil
    }

    private func removingLineComment(from line: String) -> String {
        guard let comment = line.range(of: "//") else { return line }
        return String(line[..<comment.lowerBound])
    }

    private static func isContained(_ path: String, in rootPath: String) -> Bool {
        if rootPath == "/" { return path.hasPrefix("/") }
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    private func resolve(setting name: String, from layers: [BuildSettingsLayer]) -> SettingResolution {
        for layer in layers.reversed() {
            switch layer {
            case .unavailable:
                return .unresolved
            case .known(let settings):
                if settings.keys.contains(where: { isVariant($0, of: name) }) {
                    return .unresolved
                }
                guard let setting = settings[name] else { continue }
                let rawValue: String
                switch setting {
                case .string(let value): rawValue = value
                case .array(let values) where name == "SUPPORTED_PLATFORMS":
                    rawValue = values.joined(separator: " ")
                default: return .unresolved
                }

                let value = normalizedSettingValue(rawValue)
                if value == "$(inherited)" { continue }
                if value.isEmpty || value.contains("$(") || value.contains("${")
                    || value.contains("/*") || value.contains("*/") {
                    return .unresolved
                }
                return .value(value)
            }
        }

        return .missing
    }

    private func isVariant(_ candidate: String, of settingName: String) -> Bool {
        guard candidate != settingName, candidate.hasPrefix(settingName) else {
            return false
        }
        let remainder = candidate.dropFirst(settingName.count)
        guard let first = remainder.first else { return false }
        return !first.isLetter && !first.isNumber && first != "_"
    }

    private func requirementSortKey(_ requirement: SwiftPMVersionRequirement?) -> [String] {
        guard let requirement else { return ["0"] }
        return switch requirement {
        case .from(let version): ["1", version]
        case .upToNextMinor(let version): ["2", version]
        case .exact(let version): ["3", version]
        case .range(let from, let to): ["4", from, to]
        case .branch(let name): ["5", name]
        case .revision(let revision): ["6", revision]
        }
    }

    private func linkedProductSortKey(_ products: [LinkedProduct]) -> [String] {
        products.flatMap { [$0.targetName, $0.productName] }
    }

    private func normalizedSettingValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"" else {
            return trimmed
        }
        return String(trimmed.dropFirst().dropLast())
    }

    private func platform(forSDKRoot sdkRoot: String) -> String? {
        let normalizedSDKRoot = sdkRoot.lowercased()
        let platforms: [([String], String)] = [
            (["iphoneos", "iphonesimulator"], "iOS"),
            (["macosx"], "macOS"),
            (["appletvos", "appletvsimulator"], "tvOS"),
            (["watchos", "watchsimulator"], "watchOS"),
            (["xros", "xrsimulator"], "visionOS"),
        ]
        for (sdkPrefixes, platform) in platforms
            where sdkPrefixes.contains(where: { matchesSDKIdentifier(normalizedSDKRoot, prefix: $0) }) {
            return platform
        }
        return nil
    }

    private func matchesSDKIdentifier(_ identifier: String, prefix: String) -> Bool {
        guard identifier.hasPrefix(prefix) else { return false }
        let suffix = identifier.dropFirst(prefix.count)
        guard !suffix.isEmpty else { return true }
        return suffix
            .split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { component in
                !component.isEmpty && component.allSatisfy(\.isNumber)
            }
    }
}

private extension XcodeProjectAnalyzer {
    struct TargetEnvironment: Hashable {
        let platform: String
        let deploymentTarget: String?
    }

    enum BuildSettingsLayer {
        case known(BuildSettings)
        case unavailable
    }

    enum SettingResolution {
        case missing
        case unresolved
        case value(String)
    }

    struct XCConfigIncludeDirective {
        let path: String
        let optional: Bool
    }

    struct XCConfigReadBudget {
        var fileCount = 0
        var totalBytes = 0
    }

    enum XCConfigResolutionError: Error {
        case includeCycle
        case missingRequiredInclude
        case notRegularFile
        case outsideRoot
        case readBudgetExceeded
        case unreadable
        case unsupportedDirective
        case unsupportedRelevantSyntax
    }

    static let deploymentTargetSettings: [(String, String)] = [
        ("IPHONEOS_DEPLOYMENT_TARGET", "iOS"),
        ("MACOSX_DEPLOYMENT_TARGET", "macOS"),
        ("TVOS_DEPLOYMENT_TARGET", "tvOS"),
        ("WATCHOS_DEPLOYMENT_TARGET", "watchOS"),
        ("XROS_DEPLOYMENT_TARGET", "visionOS"),
    ]

    static let relevantEnvironmentSettings = Set(
        deploymentTargetSettings.map(\.0) + ["SDKROOT"]
    )

    static let headerImportSettings: Set<String> = [
        "GCC_PREFIX_HEADER", "SWIFT_OBJC_BRIDGING_HEADER",
        "OTHER_CFLAGS", "OTHER_CPLUSPLUSFLAGS", "OTHER_SWIFT_FLAGS",
    ]

    static let maximumXCConfigFileBytes = 1_048_576
    static let maximumXCConfigFileCount = 64
    static let maximumXCConfigTotalBytes = 4_194_304
}
