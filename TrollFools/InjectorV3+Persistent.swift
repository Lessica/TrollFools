//
//  InjectorV3+Persistent.swift
//  TrollFools
//
//  Created by Rachel on 10/9/2025.
//

import Foundation

extension InjectorV3 {
    func persist(_ assetURLs: [URL]) throws {
        for filteredURL in filteredURLs(assetURLs) {
            let destURL = persistentPlugInsDirectoryURL.appendingPathComponent(filteredURL.lastPathComponent)
            try cmdCopy(from: filteredURL, to: destURL, overwrite: true)
            try cmdChangeOwner(destURL, owner: 501, groupOwner: 501, recursively: checkIsDirectory(destURL))
        }
    }

    func persistIfNecessary(_ assetURLs: [URL]) {
        var urlsToPersist = [URL]()
        let fileManager = FileManager.default
        for filteredURL in filteredURLs(assetURLs) {
            let destURL = persistentPlugInsDirectoryURL.appendingPathComponent(filteredURL.lastPathComponent)
            if !fileManager.fileExists(atPath: destURL.path) {
                urlsToPersist.append(filteredURL)
            }
        }
        try? persist(urlsToPersist)
    }

    func desist(_ assetURLs: [URL]) {
        let filtered = filteredURLs(assetURLs)
        for filteredURL in filtered {
            let destURL = persistentPlugInsDirectoryURL.appendingPathComponent(filteredURL.lastPathComponent)
            try? cmdRemove(destURL, recursively: checkIsDirectory(destURL))
        }
        removeStoredHostPreferences(forAssetNames: filtered.map(\.lastPathComponent))
    }

    fileprivate static let hostPreferencesFileName = ".inject-hosts.json"

    static func storedHostPreferences(bid: String) -> [String: HostPreference] {
        let url = persistentPlugInsRootURL
            .appendingPathComponent(bid, isDirectory: true)
            .appendingPathComponent(hostPreferencesFileName)
        return decodeHostPreferences(at: url)
    }

    func storedHostPreferences(forAssetNames names: [String]) -> [String: HostPreference] {
        let stored = Self.storedHostPreferences(bid: appID)
        var result = [String: HostPreference]()
        for name in names {
            if let preference = stored[name] {
                result[name] = preference
            }
        }
        return result
    }

    func persistHostPreferences(_ preferences: [String: HostPreference]) {
        guard !preferences.isEmpty else {
            return
        }

        var merged = Self.storedHostPreferences(bid: appID)
        for (name, preference) in preferences {
            merged[name] = preference
        }
        writeHostPreferences(merged)
    }

    func removeStoredHostPreferences(forAssetNames names: [String]) {
        guard !names.isEmpty else {
            return
        }

        var merged = Self.storedHostPreferences(bid: appID)
        for name in names {
            merged.removeValue(forKey: name)
        }
        writeHostPreferences(merged)
    }

    fileprivate func writeHostPreferences(_ preferences: [String: HostPreference]) {
        let url = persistentPlugInsDirectoryURL.appendingPathComponent(Self.hostPreferencesFileName)
        if preferences.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }

        let payload = Dictionary(uniqueKeysWithValues: preferences.map { ($0.key, $0.value.storageValue) })
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        try? data.write(to: url, options: .atomic)
        try? cmdChangeOwner(url, owner: 501, groupOwner: 501, recursively: false)
    }

    fileprivate static func decodeHostPreferences(at url: URL) -> [String: HostPreference] {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: payload.map { ($0.key, HostPreference(storageValue: $0.value)) })
    }

    func persistedAssetURLs(bid: String) -> [URL] {
        let base = Self.persistentPlugInsRootURL.appendingPathComponent(bid, isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: base.path) else {
            return []
        }
        return filteredURLs(contents
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { base.appendingPathComponent($0) })
    }

    func hasPersistedAssets(bid: String) -> Bool {
        let base = Self.persistentPlugInsRootURL.appendingPathComponent(bid, isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: base.path) else {
            return false
        }
        return !filteredURLs(contents.map { base.appendingPathComponent($0) }).isEmpty
    }

    fileprivate func filteredURLs(_ assetURLs: [URL]) -> [URL] {
        assetURLs.filter {
            $0.pathExtension.lowercased() == "bundle" ||
                $0.pathExtension.lowercased() == "dylib" ||
                $0.pathExtension.lowercased() == "framework"
        }
    }
}
