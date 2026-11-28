//
//  InjectorV3+Inject.swift
//  TrollFools
//
//  Created by 82Flex on 2025/1/10.
//

import CocoaLumberjackSwift
import Foundation

extension InjectorV3 {
    enum Strategy: String, CaseIterable {
        case lexicographic
        case fast
        case preorder
        case postorder

        var localizedDescription: String {
            switch self {
            case .lexicographic: NSLocalizedString("Lexicographic", comment: "")
            case .fast: NSLocalizedString("Fast", comment: "")
            case .preorder: NSLocalizedString("Pre-order", comment: "")
            case .postorder: NSLocalizedString("Post-order", comment: "")
            }
        }
    }

    enum HostPreference: Equatable, Hashable, Codable {
        case standard
        case liteFamily
        case named(String)

        static let standardStorageValue = "standard"
        static let liteFamilyStorageValue = "lite"
        static let namedStoragePrefix = "named:"

        var storageValue: String {
            switch self {
            case .standard:
                return Self.standardStorageValue
            case .liteFamily:
                return Self.liteFamilyStorageValue
            case .named(let name):
                return Self.namedStoragePrefix + name
            }
        }

        init(storageValue: String) {
            if storageValue == Self.liteFamilyStorageValue {
                self = .liteFamily
            } else if storageValue.hasPrefix(Self.namedStoragePrefix) {
                let name = String(storageValue.dropFirst(Self.namedStoragePrefix.count))
                self = name.isEmpty ? .standard : .named(name)
            } else {
                self = .standard
            }
        }

        var localizedDescription: String {
            displayName(in: nil)
        }

        /// Lite-family label follows the framework that is actually in the app.
        /// Without a bundle to inspect, the name stays ProtobufLite rather than assuming 3.
        func displayName(in bundleURL: URL?) -> String {
            switch self {
            case .standard:
                return NSLocalizedString("Default Strategy", comment: "")
            case .liteFamily:
                guard let bundleURL else {
                    return "ProtobufLite"
                }
                return InjectorV3.liteFamilyDisplayName(in: bundleURL)
            case .named(let name):
                return name
            }
        }
    }

    /// Same order as `locateLiteFamilyHost`: ProtobufLite when present, otherwise ProtobufLite3.
    static func liteFamilyDisplayName(in bundleURL: URL) -> String {
        let names = Set(availableDependencyHostNames(in: bundleURL))
        if names.contains("ProtobufLite.framework") {
            return "ProtobufLite"
        }
        if names.contains("ProtobufLite3.framework") {
            return "ProtobufLite3"
        }
        return "ProtobufLite"
    }

    // MARK: - Instance Methods

    func inject(_ assetURLs: [URL], shouldPersist: Bool) throws {
        try inject(assetURLs, shouldPersist: shouldPersist, hostPreferences: [:])
    }

    func injectUsingStoredHosts(_ assetURLs: [URL], shouldPersist: Bool) throws {
        try inject(
            assetURLs,
            shouldPersist: shouldPersist,
            hostPreferences: storedHostPreferences(forAssetNames: assetURLs.map(\.lastPathComponent))
        )
    }

    func inject(_ assetURLs: [URL], shouldPersist: Bool, hostPreferences: [String: HostPreference]) throws {
        didUseMachOEnumerationFallback = false
        let prepared = try preprocessAssets(assetURLs, hostPreferences: hostPreferences)

        precondition(!prepared.urls.isEmpty, "No asset to inject.")
        terminateApp()

        try injectBundles(prepared.urls
            .filter { $0.pathExtension.lowercased() == "bundle" })

        try injectDylibsAndFrameworks(
            prepared.urls.filter { $0.pathExtension.lowercased() == "dylib" || $0.pathExtension.lowercased() == "framework" },
            hostPreferences: prepared.hostPreferences
        )

        if shouldPersist {
            try persist(prepared.urls)
            persistHostPreferences(prepared.hostPreferences)
        }
    }

    // MARK: - Private Methods

    fileprivate func injectBundles(_ assetURLs: [URL]) throws {
        guard !assetURLs.isEmpty else {
            return
        }

        for assetURL in assetURLs {
            let targetURL = bundleURL.appendingPathComponent(assetURL.lastPathComponent)

            try cmdCopy(from: assetURL, to: targetURL, clone: true, overwrite: true)
            try cmdChangeOwnerToInstalld(targetURL, recursively: true)
        }
    }

    fileprivate func injectDylibsAndFrameworks(_ assetURLs: [URL], hostPreferences: [String: HostPreference]) throws {
        guard !assetURLs.isEmpty else {
            return
        }

        try assetURLs.forEach {
            try standardizeLoadCommandDylibToSubstrate($0)
            try applyCoreTrustBypass($0)
        }

        let substrateFwkURL = try prepareSubstrate()
        let groups = try groupedAssetsByHost(assetURLs, hostPreferences: hostPreferences)
        guard !groups.isEmpty else {
            DDLogError("All Mach-Os are protected", ddlog: logger)

            throw Error.generic(NSLocalizedString("No eligible framework found.\n\nIt is usually not a bug with TrollFools itself, but rather with the target app. You may re-install that from App Store. You can’t use TrollFools with apps installed via “Asspp” or tweaks like “NoAppThinning”.", comment: ""))
        }

        let resourceURLs: [URL] = [substrateFwkURL] + assetURLs
        let hosts = Array(groups.keys)
        for host in hosts {
            DDLogInfo("Injection host \(host.path) ← \(groups[host]?.map(\.lastPathComponent) ?? [])", ddlog: logger)
            try makeAlternate(host)
        }

        do {
            try copyfiles(resourceURLs)
            for (host, assets) in groups {
                for assetURL in assets {
                    try insertLoadCommandOfAsset(assetURL, to: host)
                }
                try applyCoreTrustBypass(host)
            }
        } catch {
            for host in hosts {
                try? restoreAlternate(host)
            }
            try? batchRemove(resourceURLs)
            throw error
        }
    }

    fileprivate func groupedAssetsByHost(_ assetURLs: [URL], hostPreferences: [String: HostPreference]) throws -> [URL: [URL]] {
        var automaticAssets = [URL]()
        var groups = [URL: [URL]]()

        for assetURL in assetURLs {
            switch hostPreferences[assetURL.lastPathComponent] ?? .standard {
            case .standard:
                automaticAssets.append(assetURL)
            case .liteFamily:
                let host = try locateLiteFamilyHost()
                try requireInjectableHost(host)
                groups[host, default: []].append(assetURL)
            case .named(let name):
                guard let host = locateNamedHost(name) else {
                    throw Error.generic(String(format: NSLocalizedString("Unable to locate injection host: %@", comment: ""), name))
                }
                try requireInjectableHost(host)
                groups[host, default: []].append(assetURL)
            }
        }

        if !automaticAssets.isEmpty {
            guard let targetMachO = try locateAvailableMachO() else {
                throw Error.generic(NSLocalizedString("No eligible framework found.\n\nIt is usually not a bug with TrollFools itself, but rather with the target app. You may re-install that from App Store. You can’t use TrollFools with apps installed via “Asspp” or tweaks like “NoAppThinning”.", comment: ""))
            }
            DDLogInfo("Best matched Mach-O is \(targetMachO.path)", ddlog: logger)
            groups[targetMachO, default: []].append(contentsOf: automaticAssets)
        }

        return groups
    }

    // MARK: - Core Trust

    fileprivate func applyCoreTrustBypass(_ target: URL) throws {
        let isFramework = checkIsBundle(target)

        let machO: URL
        if isFramework {
            machO = try locateExecutableInBundle(target)
        } else {
            machO = target
        }

        try cmdCoreTrustBypass(machO, teamID: teamID)
        try cmdChangeOwnerToInstalld(target, recursively: isFramework)
    }

    // MARK: - Cydia Substrate

    fileprivate static let substrateZipURL = findResource(substrateFwkName, fileExtension: "zip")

    fileprivate func prepareSubstrate() throws -> URL {
        try FileManager.default.unzipItem(at: Self.substrateZipURL, to: temporaryDirectoryURL)

        let fwkURL = temporaryDirectoryURL.appendingPathComponent(Self.substrateFwkName)
        try markBundlesAsInjected([fwkURL], privileged: false)

        let machO = fwkURL.appendingPathComponent(Self.substrateName)

        try cmdCoreTrustBypass(machO, teamID: teamID)
        try cmdChangeOwnerToInstalld(fwkURL, recursively: true)

        return fwkURL
    }

    fileprivate func standardizeLoadCommandDylibToSubstrate(_ assetURL: URL) throws {
        let machO: URL
        if checkIsBundle(assetURL) {
            machO = try locateExecutableInBundle(assetURL)
        } else {
            machO = assetURL
        }

        let dylibs = try loadedDylibsOfMachO(machO)
        for dylib in dylibs {
            if Self.ignoredDylibAndFrameworkNames.firstIndex(where: { dylib.lowercased().hasSuffix("/\($0)") }) != nil {
                try cmdChangeLoadCommandDylib(machO, from: dylib, to: "@executable_path/Frameworks/\(Self.substrateFwkName)/\(Self.substrateName)")
            }
        }
    }

    // MARK: - Load Commands

    func loadCommandNameOfAsset(_ assetURL: URL) throws -> String {
        var name = "@rpath/"

        if checkIsBundle(assetURL) {
            precondition(assetURL.pathExtension == "framework", "Invalid framework: \(assetURL.path)")
            let machO = try locateExecutableInBundle(assetURL)
            name += machO.pathComponents.suffix(2).joined(separator: "/") // @rpath/XXX.framework/XXX
            precondition(name.contains(".framework/"), "Invalid framework name: \(name)")
        } else {
            precondition(assetURL.pathExtension == "dylib", "Invalid dylib: \(assetURL.path)")
            name += assetURL.lastPathComponent
            precondition(name.hasSuffix(".dylib"), "Invalid dylib name: \(name)") // @rpath/XXX.dylib
        }

        return name
    }

    fileprivate func insertLoadCommandOfAsset(_ assetURL: URL, to target: URL) throws {
        let name = try loadCommandNameOfAsset(assetURL)

        try cmdInsertLoadCommandRuntimePath(target, name: "@executable_path/Frameworks")
        try cmdInsertLoadCommandDylib(target, name: name, weak: useWeakReference)
        try standardizeLoadCommandDylib(target, to: name)
    }

    fileprivate func standardizeLoadCommandDylib(_ target: URL, to name: String) throws {
        precondition(name.hasPrefix("@rpath/"), "Invalid dylib name: \(name)")

        let itemName = String(name[name.index(name.startIndex, offsetBy: 7)...])
        let dylibs = try loadedDylibsOfMachO(target)

        for dylib in dylibs {
            if dylib.hasSuffix("/" + itemName) {
                try cmdChangeLoadCommandDylib(target, from: dylib, to: name)
            }
        }
    }

    // MARK: - Path Clone

    fileprivate func copyfiles(_ assetURLs: [URL]) throws {
        let targetURLs = assetURLs.map {
            frameworksDirectoryURL.appendingPathComponent($0.lastPathComponent)
        }

        for (assetURL, targetURL) in zip(assetURLs, targetURLs) {
            try cmdCopy(from: assetURL, to: targetURL, clone: true, overwrite: true)
            try cmdChangeOwnerToInstalld(targetURL, recursively: checkIsDirectory(assetURL))
        }
    }

    fileprivate func batchRemove(_ assetURLs: [URL]) throws {
        try assetURLs.forEach {
            try cmdRemove($0, recursively: checkIsDirectory($0))
        }
    }

    // MARK: - Path Finder

    fileprivate func locateAvailableMachO() throws -> URL? {
        let allMachOs = try frameworkMachOsInBundle(bundleURL)

        DDLogInfo("Mach-O scan: \(allMachOs.count) candidates in \(bundleURL.lastPathComponent)", ddlog: logger)

        var selectedMachO: URL?
        var encryptedCount = 0
        var unreadableCount = 0
        for (index, machO) in allMachOs.enumerated() {
            let fileSize = (try? machO.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)

            do {
                let isProtected = try isProtectedMachO(machO)
                if isProtected {
                    encryptedCount += 1
                    DDLogInfo("  [\(index + 1)/\(allMachOs.count)] ENCRYPTED \(machO.lastPathComponent) (\(sizeStr))", ddlog: logger)
                } else {
                    DDLogInfo("  [\(index + 1)/\(allMachOs.count)] AVAILABLE \(machO.lastPathComponent) (\(sizeStr))", ddlog: logger)
                    if selectedMachO == nil {
                        selectedMachO = machO
                    }
                }
            } catch {
                unreadableCount += 1
                DDLogError("  [\(index + 1)/\(allMachOs.count)] UNREADABLE \(machO.lastPathComponent) (\(sizeStr)): \(error)", ddlog: logger)
            }
        }

        if let selected = selectedMachO {
            DDLogInfo("Selected Mach-O: \(selected.lastPathComponent)", ddlog: logger)
        } else {
            DDLogError(
                "No available Mach-O found: \(encryptedCount) encrypted, \(unreadableCount) unreadable, \(allMachOs.count - encryptedCount - unreadableCount) unavailable",
                ddlog: logger
            )
        }

        return selectedMachO
    }

    fileprivate func requireInjectableHost(_ target: URL) throws {
        if try isProtectedMachO(target) {
            throw Error.generic(String(
                format: NSLocalizedString("The selected host “%@” is encrypted and cannot be used.", comment: ""),
                target.lastPathComponent
            ))
        }
    }

    func locateLiteFamilyHost() throws -> URL {
        if let host = locateFrameworkMainHost(named: "ProtobufLite") {
            DDLogInfo("Lite-family host resolved to ProtobufLite: \(host.path)", ddlog: logger)
            return host
        }

        if let host = locateFrameworkMainHost(named: "ProtobufLite3") {
            DDLogInfo("Lite-family host resolved to ProtobufLite3: \(host.path)", ddlog: logger)
            return host
        }

        throw Error.generic(NSLocalizedString("Unable to locate ProtobufLite.", comment: ""))
    }

    /// Resolves `Frameworks/<name>.framework` to its main Mach-O.
    fileprivate func locateFrameworkMainHost(named familyName: String) -> URL? {
        let frameworkURL = bundleURL
            .appendingPathComponent("Frameworks")
            .appendingPathComponent("\(familyName).framework")
        guard checkIsBundle(frameworkURL) else {
            return nil
        }
        if let executableURL = try? locateExecutableInBundle(frameworkURL), isReadableMachO(executableURL) {
            return executableURL
        }
        let fallback = frameworkURL.appendingPathComponent(familyName)
        guard isReadableMachO(fallback) else {
            return nil
        }
        return fallback
    }

    fileprivate func isReadableMachO(_ target: URL) -> Bool {
        FileManager.default.isReadableFile(atPath: target.path) && isMachO(target)
    }

    func locateNamedHost(_ name: String) -> URL? {
        let raw = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return nil
        }

        let frameworksURL = bundleURL.appendingPathComponent("Frameworks")
        let lower = raw.lowercased()
        let withoutFrameworkExt = lower.hasSuffix(".framework") ? String(raw.dropLast(10)) : raw
        let withoutDylibExt = lower.hasSuffix(".dylib") ? String(raw.dropLast(6)) : raw

        var candidates = [URL]()
        let frameworkNames = Set([raw, "\(withoutFrameworkExt).framework", "\(withoutDylibExt).framework"])
        for frameworkName in frameworkNames {
            let frameworkURL = frameworksURL.appendingPathComponent(frameworkName)
            if checkIsBundle(frameworkURL) {
                if let executableURL = try? locateExecutableInBundle(frameworkURL) {
                    candidates.append(executableURL)
                }
                candidates.append(frameworkURL.appendingPathComponent(withoutFrameworkExt))
                if withoutFrameworkExt != withoutDylibExt {
                    candidates.append(frameworkURL.appendingPathComponent(withoutDylibExt))
                }
            }
        }

        candidates.append(frameworksURL.appendingPathComponent(raw))
        candidates.append(frameworksURL.appendingPathComponent(withoutFrameworkExt))
        candidates.append(frameworksURL.appendingPathComponent("\(withoutDylibExt).dylib"))

        var seen = Set<String>()
        for candidate in candidates {
            let path = candidate.path
            guard seen.insert(path).inserted else {
                continue
            }
            guard isReadableMachO(candidate) else {
                continue
            }
            return candidate
        }

        return nil
    }

    static func availableDependencyHostNames(in bundleURL: URL) -> [String] {
        let frameworksURL = bundleURL.appendingPathComponent("Frameworks")
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: frameworksURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey]
        ) else {
            return []
        }

        let names = contents
            .compactMap { url -> String? in
                let name = url.lastPathComponent
                let lower = name.lowercased()
                if name.hasPrefix(".") || name.hasSuffix(".\(alternateSuffix)") {
                    return nil
                }
                if lower.hasPrefix("libswift") || ignoredDylibAndFrameworkNames.contains(lower) {
                    return nil
                }
                if FileManager.default.fileExists(atPath: url.appendingPathComponent(".troll-fools").path) {
                    return nil
                }
                if lower.hasSuffix(".framework") || lower.hasSuffix(".dylib") {
                    return name
                }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                if values?.isRegularFile == true && !name.contains(".") {
                    return name
                }
                return nil
            }

        let priority = ["ProtobufLite.framework", "ProtobufLite2.framework", "ProtobufLite3.framework"]
        return names.sorted { lhs, rhs in
            let lhsRank = priority.firstIndex(of: lhs) ?? priority.count
            let rhsRank = priority.firstIndex(of: rhs) ?? priority.count
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    fileprivate static func findResource(_ name: String, fileExtension: String) -> URL {
        if let url = Bundle.main.url(forResource: name, withExtension: fileExtension) {
            return url
        }
        if let firstArg = ProcessInfo.processInfo.arguments.first {
            let execURL = URL(fileURLWithPath: firstArg)
                .deletingLastPathComponent()
                .appendingPathComponent(name)
                .appendingPathExtension(fileExtension)
            if FileManager.default.isReadableFile(atPath: execURL.path) {
                return execURL
            }
        }
        if let tfProxy = LSApplicationProxy(forIdentifier: Constants.gAppIdentifier),
           let tfBundleURL = tfProxy.bundleURL()
        {
            let execURL = tfBundleURL
                .appendingPathComponent(name)
                .appendingPathExtension(fileExtension)
            if FileManager.default.isReadableFile(atPath: execURL.path) {
                return execURL
            }
        }
        fatalError("Unable to locate resource \(name)")
    }
}
