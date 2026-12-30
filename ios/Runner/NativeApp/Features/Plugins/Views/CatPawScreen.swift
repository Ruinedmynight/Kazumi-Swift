import SwiftUI
import WebKit
import UniformTypeIdentifiers

struct CatPawScreen: View {
    let initialID: String?
    @Environment(\.dismiss) private var dismiss
    @State private var sources = CatPawSource.installed()
    @State private var address = ""
    @State private var name = ""
    @State private var trusting = false
    @State private var choosingFile = false
    @State private var localScript: URL?
    @State private var loading = false
    @State private var error: String?
    @State private var selection: CatPawSource?

    var body: some View {
        NavigationStack {
            Form {
                Section("添加本机脚本") {
                    TextField("源名称（可选）", text: $name)
                    TextField("HTTPS 地址，index.js 或 index.js.md5", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("下载并运行") { localScript = nil; trusting = true }
                        .disabled(loading || address.isEmpty)
                    Button("从文件导入 JS 脚本") { choosingFile = true }.disabled(loading)
                    if loading { ProgressView("正在导入并校验…") }
                    if let error { Text(error).foregroundStyle(.red) }
                }
                Section("已安装的猫爪源") {
                    ForEach(sources) { source in
                        Button {
                            selection = source
                        } label: {
                            HStack {
                                Text(source.name)
                                Spacer()
                                Text(String(source.id.prefix(8))).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption)
                            }
                        }
                    }
                }
            }
            .navigationTitle("猫爪源")
            .toolbar { Button("完成") { dismiss() } }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.javaScript]) { result in
                do {
                    localScript = try result.get()
                    trusting = true
                } catch { self.error = error.localizedDescription }
            }
            .alert("信任并运行此脚本？", isPresented: $trusting) {
                Button("取消", role: .cancel) {}
                Button("信任并运行") { install() }
            } message: {
                Text("第三方 Node.js 脚本可以访问应用文件和网络，已启用的站点会在搜索时自动启动。MD5 仅校验文件一致性。请只运行可信脚本。")
            }
            .navigationDestination(item: $selection) { source in
                CatPawDetail(source: source) {
                    selection = nil
                    sources = CatPawSource.installed()
                }
            }
            .task {
                if let initialID { selection = sources.first { $0.id == initialID } }
            }
        }
    }

    private func install() {
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do {
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let source: CatPawSource
                if let localScript {
                    source = try await CatPawSource.install(file: localScript, name: title)
                } else {
                    source = try await CatPawSource.install(address: address, name: title)
                }
                sources = CatPawSource.installed()
                name = ""
                address = ""
                selection = source
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct CatPawDetail: View {
    let source: CatPawSource
    let removed: () -> Void
    @Environment(PluginsController.self) private var plugins
    @State private var sites: [CatPawSite] = []
    @State private var selected: Set<String> = []
    @State private var settings = ""
    @State private var message = ""
    @State private var busy = false
    @State private var deleting = false
    @State private var website: URL?
    private var settingsURL: URL { source.folder.appendingPathComponent("settings.json") }
    private var active: [Plugin] { plugins.pluginList.filter { $0.isCatPaw && $0.baseUrl == source.id } }

    var body: some View {
        Form {
            Section {
                if busy { ProgressView("正在处理，首次启动可能需要下载模块…") }
                if !message.isEmpty { Text(message).font(.callout) }
                Button("打开源内配置与网盘登录") {
                    run {
                        let result: [String: String] = try await CatPawHost.shared.call("website", id: source.id)
                        website = result["url"].flatMap { URL(string: $0) }
                    }
                }
                DisclosureGroup("启动配置（JSON）") {
                    TextEditor(text: $settings)
                        .font(.system(.body, design: .monospaced)).frame(minHeight: 160)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("保存配置并重启") {
                        run {
                            let bytes = Data(settings.utf8)
                            guard try JSONSerialization.jsonObject(with: bytes) is [String: Any] else {
                                throw CatPawError("配置应为 JSON 对象")
                            }
                            try await CatPawHost.shared.stop(source.id)
                            try bytes.write(to: settingsURL, options: .atomic)
                            try await readSites()
                        }
                    }
                }
            } footer: {
                Text("管理网页需要脚本提供 /website。启动配置仅传给当前源。")
            }
            Section("参与搜索的站点") {
                ForEach(sites) { site in
                    Toggle(site.name, isOn: Binding(get: { selected.contains(site.key) }, set: { enabled in
                        if enabled { selected.insert(site.key) } else { selected.remove(site.key) }
                    }))
                }
                if !sites.isEmpty {
                    Button("保存站点选择") {
                        let rules = sites.filter { selected.contains($0.key) }.map { source.plugin(for: $0) }
                        run {
                            try await plugins.replaceCatPawSites(id: source.id, rules: rules)
                            message = "已启用 \(rules.count) 个站点"
                        }
                    }
                }
            }
            Section {
                Button("启动并读取站点") { run { try await readSites() } }
                Button("停止运行") {
                    run {
                        try await CatPawHost.shared.stop(source.id)
                        message = "已停止。下次搜索已启用的站点时将重新启动。"
                    }
                }
                Button("删除源和本机数据", role: .destructive) { deleting = true }
            }
        }
        .disabled(busy)
        .navigationTitle(source.name)
        .navigationDestination(item: $website) { url in
            CatPawWebsite(url: url).navigationTitle("源内配置").navigationBarTitleDisplayMode(.inline)
        }
        .confirmationDialog("删除此源的脚本、配置、站点及本机登录数据？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                run {
                    try await plugins.replaceCatPawSites(id: source.id, rules: [])
                    try await CatPawHost.shared.stop(source.id)
                    try FileManager.default.removeItem(at: source.folder)
                    removed()
                }
            }
        }
        .task {
            guard settings.isEmpty else { return }
            settings = (try? String(contentsOf: settingsURL, encoding: .utf8)) ?? "{}"
            run { try await readSites() }
        }
    }

    private func readSites() async throws {
        sites = try await CatPawHost.shared.call("sites", id: source.id)
        selected = Set(active.map(\.searchURL))
        if sites.isEmpty { message = "此脚本没有可搜索的视频站点" }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do { try await operation() } catch { message = error.localizedDescription }
        }
    }
}

private struct CatPawWebsite: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
