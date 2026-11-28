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

    // MARK: - Instance Methods

    func inject(_ assetURLs: [URL], shouldPersist: Bool) throws {
        didUseMachOEnumerationFallback = false
        let preparedAssetURLs = try preprocessAssets(assetURLs)

        precondition(!preparedAssetURLs.isEmpty, "No asset to inject.")
        terminateApp()

        try injectBundles(preparedAssetURLs
            .filter { $0.pathExtension.lowercased() == "bundle" })

        try injectDylibsAndFrameworks(preparedAssetURLs
            .filter { $0.pathExtension.lowercased() == "dylib" || $0.pathExtension.lowercased() == "framework" })

        if shouldPersist {
            try persist(preparedAssetURLs)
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

    fileprivate func injectDylibsAndFrameworks(_ assetURLs: [URL]) throws {
        guard !assetURLs.isEmpty else {
            return
        }

        try assetURLs.forEach {
            try standardizeLoadCommandDylibToSubstrate($0)
            // A plug-in that does not link CydiaSubstrate never reaches install_name_tool,
            // so the later ct_bypass would skip ldid. ct_bypass does not add the missing
            // __LINKEDIT tail page hash, and mapping that plug-in SIGKILLs the app
            // (CODESIGNING: Invalid Page). Resign the plug-in itself here. Do not do this
            // for an encrypted host: that signature is what ct_bypass has to keep.
            try applyCoreTrustBypass($0, normalizeSignature: true)
        }

        let substrateFwkURL = try prepareSubstrate()
        let targetMachOs = try locateInjectionHosts()
        guard !targetMachOs.isEmpty else {
            DDLogError("All Mach-Os are protected", ddlog: logger)

            throw Error.generic(NSLocalizedString("No eligible framework found.\n\nIt is usually not a bug with TrollFools itself, but rather with the target app. You may re-install that from App Store. You can’t use TrollFools with apps installed via “Asspp” or tweaks like “NoAppThinning”.", comment: ""))
        }

        DDLogInfo("Injection hosts \(targetMachOs.map(\.path))", ddlog: logger)

        let resourceURLs: [URL] = [substrateFwkURL] + assetURLs
        for host in targetMachOs {
            try makeAlternate(host)
        }
        do {
            try copyfiles(resourceURLs)
            for host in targetMachOs {
                for assetURL in assetURLs {
                    try insertLoadCommandOfAsset(assetURL, to: host)
                }
                try applyCoreTrustBypass(host)
            }
        } catch {
            for host in targetMachOs {
                try? restoreAlternate(host)
            }
            try? batchRemove(resourceURLs)
            throw error
        }
    }

    // MARK: - Core Trust

    fileprivate func applyCoreTrustBypass(_ target: URL, normalizeSignature: Bool = false) throws {
        let isFramework = checkIsBundle(target)

        let machO: URL
        if isFramework {
            machO = try locateExecutableInBundle(target)
        } else {
            machO = target
        }

        if normalizeSignature {
            try cmdPseudoSign(machO, force: true)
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

    /// One host for a normal static-link hit. When Frameworks/ fallback is on, every
    /// decrypted framework reachable by name from the main executable is a host.
    /// A mention that exists only inside an unreferenced framework does not count:
    /// that file is never loaded, so neither is anything only it names. dyld maps the
    /// plug-in once. If the main executable yields no names, the scan is inconclusive
    /// and the single first candidate is kept.
    fileprivate func locateInjectionHosts() throws -> [URL] {
        let allMachOs = try frameworkMachOsInBundle(bundleURL)

        DDLogInfo("Mach-O scan: \(allMachOs.count) candidates in \(bundleURL.lastPathComponent)", ddlog: logger)

        var available: [URL] = []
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
                    available.append(machO)
                }
            } catch {
                unreadableCount += 1
                DDLogError("  [\(index + 1)/\(allMachOs.count)] UNREADABLE \(machO.lastPathComponent) (\(sizeStr)): \(error)", ddlog: logger)
            }
        }

        let selected = preferredHosts(among: available)
        if selected.isEmpty {
            DDLogError(
                "No available Mach-O found: \(encryptedCount) encrypted, \(unreadableCount) unreadable, \(allMachOs.count - encryptedCount - unreadableCount) unavailable",
                ddlog: logger
            )
        } else {
            DDLogInfo("Selected Mach-Os: \(selected.map(\.lastPathComponent))", ddlog: logger)
        }
        return selected
    }

    fileprivate func preferredHosts(among available: [URL]) -> [URL] {
        guard let first = available.first else {
            return []
        }
        guard didUseMachOEnumerationFallback else {
            return [first]
        }

        let executablePath = (try? locateExecutableInBundle(bundleURL))?.standardizedFileURL.path
        let frameworks = available.filter { $0.standardizedFileURL.path != executablePath }
        guard frameworks.count > 1 else {
            return [first]
        }

        switch referencedFrameworks(among: frameworks) {
        case .inconclusive:
            DDLogWarn("Fallback reference scan was inconclusive; using a single host", ddlog: logger)
            return [first]
        case let .referenced(urls):
            guard !urls.isEmpty else {
                DDLogWarn(
                    "Fallback found no referenced framework; using a single host \(first.lastPathComponent)",
                    ddlog: logger
                )
                return [first]
            }
            let idleCount = frameworks.count - urls.count
            var hosts = urls
            if preferMainExecutable, let executablePath,
               let main = available.first(where: { $0.standardizedFileURL.path == executablePath })
            {
                hosts.insert(main, at: 0)
            }
            DDLogWarn(
                "Fallback hosts \(hosts.map(\.lastPathComponent)); skipped \(idleCount) unreferenced frameworks",
                ddlog: logger
            )
            return hosts
        }
    }

    fileprivate enum FrameworkReferenceScan {
        case inconclusive
        case referenced([URL])
    }

    /// Reachable means the main executable names it, or a framework already reached does.
    /// The file's own install name does not count. No readable strings in the main
    /// executable means the scan cannot tell live files from idle ones.
    fileprivate func referencedFrameworks(among candidates: [URL]) -> FrameworkReferenceScan {
        var needles: [(path: String, needle: Data)] = []
        for url in candidates {
            guard let name = fallbackReferenceNeedle(for: url),
                  name.utf8.count >= Self.minimumReferenceNeedleUTF8Count
            else {
                continue
            }
            needles.append((url.standardizedFileURL.path, Data(name.utf8)))
        }
        guard !needles.isEmpty else {
            return .inconclusive
        }
        guard let anchor = try? locateExecutableInBundle(bundleURL) else {
            return .inconclusive
        }

        let anchorPath = anchor.standardizedFileURL.path
        let anchorBlobs = codeSearchBlobs(of: anchor)
        guard !anchorBlobs.isEmpty else {
            return .inconclusive
        }

        var blobsByPath = [anchorPath: anchorBlobs]
        for url in candidates {
            let path = url.standardizedFileURL.path
            guard path != anchorPath else {
                continue
            }
            let blobs = codeSearchBlobs(of: url)
            if !blobs.isEmpty {
                blobsByPath[path] = blobs
            }
        }

        var live = Set<String>()
        var frontier = [anchorPath]
        while let path = frontier.popLast() {
            guard let blobs = blobsByPath[path] else {
                continue
            }
            for item in needles where item.path != path && !live.contains(item.path) {
                if blobs.contains(where: { dataContainsReference($0, needle: item.needle) }) {
                    live.insert(item.path)
                    frontier.append(item.path)
                }
            }
        }

        let referenced = candidates.filter { live.contains($0.standardizedFileURL.path) }
        return .referenced(referenced)
    }

    fileprivate func fallbackReferenceNeedle(for machO: URL) -> String? {
        let ext = machO.pathExtension.lowercased()
        if ext == "dylib" {
            return machO.lastPathComponent
        }
        let parent = machO.deletingLastPathComponent().lastPathComponent
        if parent.lowercased().hasSuffix(".framework") {
            return parent
        }
        return nil
    }

    /// `Foo.framework` matches `@rpath/Foo.framework/Foo` and a trailing NUL.
    /// It does not match `MyFoo.framework` or `Foo.framework.dSYM`.
    fileprivate func dataContainsReference(_ data: Data, needle: Data) -> Bool {
        guard !needle.isEmpty, data.count >= needle.count else {
            return false
        }
        var search = data.startIndex
        while let range = data.range(of: needle, in: search ..< data.endIndex) {
            let startsToken = range.lowerBound == data.startIndex
                || !isReferenceNameByte(data[data.index(before: range.lowerBound)])
            let endsToken = range.upperBound == data.endIndex
                || !isReferenceNameByte(data[range.upperBound])
            if startsToken && endsToken {
                return true
            }
            search = range.upperBound
        }
        return false
    }

    fileprivate func isReferenceNameByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x5F
            || byte == 0x2E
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
