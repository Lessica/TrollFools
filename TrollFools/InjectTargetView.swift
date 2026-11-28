//
//  InjectTargetView.swift
//  TrollFools
//
//  Created by 82Flex on 2026/8/28.
//

import SwiftUI

struct InjectEntryView: View {
    let app: App
    let urlList: [URL]

    init(_ app: App, urlList: [URL]) {
        self.app = app
        self.urlList = urlList
    }

    var body: some View {
        if InjectorV3.advancedInjectionEnabled(for: app.bid) {
            InjectTargetView(app, urlList: urlList)
        } else {
            InjectView(app, urlList: urlList)
        }
    }
}

struct InjectTargetView: View {
    let app: App
    let urlList: [URL]

    @State private var pluginURLs: [URL] = []
    @State private var hostPreferences: [String: InjectorV3.HostPreference] = [:]
    @State private var isPreparing = false
    @State private var didPrepare = false
    @State private var prepareError: String?
    @State private var isInjecting = false

    private let dependencyHosts: [String]
    private let showsProHost: Bool

    init(_ app: App, urlList: [URL]) {
        self.app = app
        self.urlList = urlList
        let hosts = InjectorV3.availableDependencyHostNames(in: app.url)
        dependencyHosts = hosts
        let hasLite3 = hosts.contains("ProtobufLite3.framework")
        let hasLite = hosts.contains("ProtobufLite.framework")
        showsProHost = hasLite || hasLite3

        let needsExpansion = urlList.contains { url in
            let ext = url.pathExtension.lowercased()
            return ext == "deb" || ext == "zip"
        }
        if needsExpansion {
            _isPreparing = State(initialValue: true)
            _didPrepare = State(initialValue: false)
        } else {
            let preferences = Self.preferences(for: urlList, bid: app.bid, hosts: hosts, showsProHost: hasLite3 || hasLite)
            _pluginURLs = State(initialValue: urlList)
            _hostPreferences = State(initialValue: preferences)
            _isPreparing = State(initialValue: false)
            _didPrepare = State(initialValue: true)
            _isInjecting = State(initialValue: Self.shouldSkipPrompt(urls: urlList, bid: app.bid))
        }
    }

    var body: some View {
        if isInjecting {
            InjectView(app, urlList: pluginURLs, hostPreferences: hostPreferences)
        } else if let prepareError {
            failureContent(prepareError)
        } else if isPreparing {
            preparingContent
        } else {
            pickerContent
        }
    }

    private var preparingContent: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(NSLocalizedString("Preparing plug-ins…", comment: ""))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(NSLocalizedString("Inject Into", comment: ""))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: prepareIfNeeded)
    }

    private var pickerContent: some View {
        Form {
            Section {
                ForEach(pluginURLs, id: \.path) { url in
                    pluginRow(url)
                }
            } header: {
                Text(NSLocalizedString("Plug-Ins", comment: ""))
            } footer: {
                Text(NSLocalizedString("Defaults to ProtobufLite. A plug-in can stay on the main executable or another dependency instead.", comment: ""))
            }

            Section {
                Button {
                    InjectorV3.saveSmartHostPreferences(hostPreferences, bid: app.bid)
                    isInjecting = true
                } label: {
                    Text(NSLocalizedString("Start Injection", comment: ""))
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle(NSLocalizedString("Inject Into", comment: ""))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func failureContent(_ message: String) -> some View {
        VStack {
            Text(message)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(NSLocalizedString("Inject Into", comment: ""))
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func pluginRow(_ url: URL) -> some View {
        let name = url.lastPathComponent
        if Self.allowsHostSelection(url) {
            Picker(name, selection: preferenceBinding(for: name)) {
                Text(InjectorV3.HostPreference.standard.localizedDescription)
                    .tag(InjectorV3.HostPreference.standard.storageValue)
                if showsProHost {
                    Text(proOptionTitle)
                        .tag(InjectorV3.HostPreference.liteFamily.storageValue)
                }
                ForEach(namedHosts, id: \.self) { host in
                    Text(host).tag(InjectorV3.HostPreference.named(host).storageValue)
                }
            }
        } else {
            HStack {
                Text(name)
                Spacer()
                Text(NSLocalizedString("App Bundle", comment: ""))
                    .foregroundColor(.secondary)
            }
        }
    }

    private var proOptionTitle: String {
        dependencyHosts.contains("ProtobufLite.framework") ? "ProtobufLite" : "ProtobufLite3"
    }

    /// The default lite framework is its own row. The other one, including
    /// ProtobufLite3 when ProtobufLite is present, stays in the dependency list.
    private var namedHosts: [String] {
        let dedicated = dependencyHosts.contains("ProtobufLite.framework")
            ? "ProtobufLite.framework"
            : "ProtobufLite3.framework"
        return dependencyHosts.filter { $0 != dedicated }
    }

    private func preferenceBinding(for name: String) -> Binding<String> {
        Binding(
            get: { (hostPreferences[name] ?? defaultPreference).storageValue },
            set: { hostPreferences[name] = InjectorV3.HostPreference(storageValue: $0) }
        )
    }

    private var defaultPreference: InjectorV3.HostPreference {
        showsProHost ? .liteFamily : .standard
    }

    private func prepareIfNeeded() {
        guard !didPrepare else {
            return
        }
        didPrepare = true

        let needsExpansion = urlList.contains { url in
            let ext = url.pathExtension.lowercased()
            return ext == "deb" || ext == "zip"
        }
        guard needsExpansion else {
            applyResolvedURLs(urlList)
            return
        }

        isPreparing = true
        let appURL = app.url
        let sources = urlList
        DispatchQueue.global(qos: .userInitiated).async {
            let resolved: Result<[URL], Error>
            do {
                let injector = try InjectorV3(appURL)
                resolved = .success(try injector.expandPlugInPackages(sources))
            } catch {
                resolved = .failure(error)
            }
            DispatchQueue.main.async {
                switch resolved {
                case let .success(urls):
                    applyResolvedURLs(urls)
                case let .failure(error):
                    prepareError = error.localizedDescription
                    isPreparing = false
                }
            }
        }
    }

    private func applyResolvedURLs(_ urls: [URL]) {
        pluginURLs = urls
        hostPreferences = Self.preferences(
            for: urls,
            bid: app.bid,
            hosts: dependencyHosts,
            showsProHost: showsProHost
        )
        if Self.shouldSkipPrompt(urls: urls, bid: app.bid) {
            isInjecting = true
        }
        isPreparing = false
    }

    private static func shouldSkipPrompt(urls: [URL], bid: String) -> Bool {
        guard InjectorV3.smartInjectionEnabled(for: bid) else {
            return false
        }
        let selectable = urls.filter(allowsHostSelection)
        guard !selectable.isEmpty else {
            return false
        }
        let memory = InjectorV3.smartHostPreferences(bid: bid)
        return selectable.allSatisfy { memory[$0.lastPathComponent] != nil }
    }

    private static func preferences(
        for urls: [URL],
        bid: String,
        hosts: [String],
        showsProHost: Bool
    ) -> [String: InjectorV3.HostPreference] {
        let memory = InjectorV3.smartHostPreferences(bid: bid)
        var initial = [String: InjectorV3.HostPreference]()
        for url in urls where allowsHostSelection(url) {
            let name = url.lastPathComponent
            if let stored = memory[name] {
                initial[name] = normalize(stored, hosts: hosts, showsProHost: showsProHost)
            } else {
                initial[name] = showsProHost ? .liteFamily : .standard
            }
        }
        return initial
    }

    private static func normalize(
        _ preference: InjectorV3.HostPreference,
        hosts: [String],
        showsProHost: Bool
    ) -> InjectorV3.HostPreference {
        let pro: InjectorV3.HostPreference = showsProHost ? .liteFamily : .standard
        switch preference {
        case .liteFamily:
            return pro
        case .named(let host) where host == "ProtobufLite.framework":
            return pro
        case .named(let host) where host == "ProtobufLite3.framework":
            return hosts.contains(host) ? .named(host) : pro
        case .named(let host) where !hosts.contains(host):
            return pro
        case .standard:
            return .standard
        case let other:
            return other
        }
    }

    private static func allowsHostSelection(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "dylib", "framework":
            return true
        default:
            return false
        }
    }
}
