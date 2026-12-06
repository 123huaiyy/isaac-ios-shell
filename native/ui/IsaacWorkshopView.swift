import SwiftUI
import WebKit

// Unified Steam Workshop (AppID 250900) + Nexus Mods (domain: thebindingofisaacrebirth, gameId: 1293)
// Browser & Downloader UI. Supports:
//   1. Official Steam login + SteamPipe CDN download (via SwiftSteam)
//   2. Nexus Mods GraphQL search + Premium API fast download + Free-user WebView download interceptor!
//   3. Automatic IsaacAutoCompat iOS repair immediately after every download!

public struct IsaacWorkshopView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var service = IsaacWorkshopService.shared
    @Binding var report: IsaacCompatReport
    let documentsURL: URL

    @State private var selectedTab: Int = 0 // 0 = Steam Workshop, 1 = Nexus Mods
    @State private var steamQuery: String = ""
    @State private var steamOrder: SteamWorkshopRequests.Order = .trend
    @State private var showingSteamLogin = false

    @State private var nexusQuery: String = ""
    @State private var nexusSort: String = "endorsements"
    @State private var selectedNexusMod: IsaacNexusModCard? = nil
    @State private var nexusFiles: [IsaacNexusModFile] = []
    @State private var loadingFiles = false
    @State private var freeWebInterceptURL: URL? = nil
    @State private var freeWebContext: (mod: IsaacNexusModCard, file: IsaacNexusModFile)? = nil
    @State private var showingApiKeySheet = false

    @State private var alertMessage: String? = nil

    public var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("来源", selection: $selectedTab) {
                    Text("Steam 创意工坊 (250900)").tag(0)
                    Text("Nexus Mods · N网").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if selectedTab == 0 {
                    steamTabView
                } else {
                    nexusTabView
                }
            }
            .navigationTitle("工坊与 N 网 Mod 商店")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if selectedTab == 0 {
                        Button(service.steamSignedIn ? (service.steamAccountName ?? "已登录") : "登录 Steam") {
                            showingSteamLogin = true
                        }
                        .font(.caption.bold())
                    } else {
                        Button("API Key") {
                            showingApiKeySheet = true
                        }
                        .font(.caption.bold())
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingSteamLogin) {
                IsaacSteamSignInView {
                    showingSteamLogin = false
                    Task { await service.loadSteamWorkshop(order: steamOrder, query: steamQuery) }
                }
            }
            .sheet(item: $selectedNexusMod) { mod in
                nexusFilesSheet(for: mod)
            }
            .sheet(isPresented: $showingApiKeySheet) {
                nexusApiKeySheet
            }
            .sheet(isPresented: Binding(
                get: { freeWebInterceptURL != nil },
                set: { if !$0 { freeWebInterceptURL = nil; freeWebContext = nil } }
            )) {
                if let url = freeWebInterceptURL, let ctx = freeWebContext {
                    IsaacNexusWebDownloadSheet(url: url, title: ctx.mod.name) { directURL, fileName in
                        freeWebInterceptURL = nil
                        freeWebContext = nil
                        Task {
                            let res = await service.downloadAndInstallNexusURL(
                                directURL,
                                suggestedFileName: fileName,
                                mod: ctx.mod,
                                fileId: ctx.file.id,
                                documentsURL: documentsURL
                            )
                            handleInstallResult(res, title: ctx.mod.name)
                        }
                    }
                }
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
        .task {
            if service.nexusMods.isEmpty {
                await service.loadNexusMods(keyword: "", sortField: nexusSort)
            }
            if service.steamSignedIn && service.steamItems.isEmpty {
                await service.loadSteamWorkshop(order: steamOrder, query: steamQuery)
            }
        }
    }

    // MARK: - Steam Workshop Tab

    private var steamTabView: some View {
        VStack(spacing: 8) {
            if !service.steamSignedIn {
                VStack(spacing: 12) {
                    Image(systemName: "cloud.fill")
                        .font(.system(size: 44))
                        .foregroundColor(.blue)
                    Text("直连 Steam 创意工坊 (AppID 250900)")
                        .font(.headline)
                    Text("登录拥有《以撒的结合：重生》正版许可的 Steam 账号，即可直接搜索、下载工坊 Mod 并自动执行 iOS 适配修复。也支持直接输入工坊 ID 或链接。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("登录 Steam 账号") { showingSteamLogin = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    TextField("搜索 Mod 名称，或粘贴工坊 ID / 链接", text: $steamQuery)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task { await service.loadSteamWorkshop(order: steamOrder, query: steamQuery) }
                        }
                    Button("搜索") {
                        Task { await service.loadSteamWorkshop(order: steamOrder, query: steamQuery) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal)

                if let err = service.steamError {
                    Text(err).font(.caption).foregroundColor(.red).padding(.horizontal)
                }
                if service.steamDownloadingId != nil {
                    VStack(spacing: 4) {
                        ProgressView(value: service.steamDownloadProgress)
                        Text(service.steamDownloadStatus).font(.caption).foregroundColor(.secondary)
                    }
                    .padding(.horizontal)
                }

                if service.steamLoading {
                    ProgressView("正在加载 Steam 创意工坊…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(service.steamItems, id: \.id) { item in
                        HStack(spacing: 10) {
                            AsyncImage(url: item.normalizedPreviewURL) { img in
                                img.resizable().aspectRatio(contentMode: .fill)
                            } placeholder: {
                                Color.gray.opacity(0.25)
                            }
                            .frame(width: 56, height: 56)
                            .cornerRadius(8)
                            .clipped()

                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.subheadline.bold()).lineLimit(1)
                                Text("ID #\(item.id) · 订阅 \(item.subscriptions)")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                Task {
                                    let res = await service.downloadSteamWorkshopItem(item, documentsURL: documentsURL)
                                    handleInstallResult(res, title: item.title)
                                }
                            } label: {
                                Text(service.steamDownloadingId == item.id ? "安装中" : "安装")
                                    .font(.caption.bold())
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(service.steamDownloadingId != nil)
                        }
                    }
                    .listStyle(.plain)
                }
            }
        }
    }

    // MARK: - Nexus Mods Tab

    private var nexusTabView: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("搜索 N 网《以撒的结合》Mod…", text: $nexusQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await service.loadNexusMods(keyword: nexusQuery, sortField: nexusSort) }
                    }
                Picker("排序", selection: $nexusSort) {
                    Text("最多点赞").tag("endorsements")
                    Text("最多下载").tag("downloads")
                    Text("最近更新").tag("updatedAt")
                }
                .pickerStyle(.menu)
                .onChange(of: nexusSort) { _ in
                    Task { await service.loadNexusMods(keyword: nexusQuery, sortField: nexusSort) }
                }
                Button("搜索") {
                    Task { await service.loadNexusMods(keyword: nexusQuery, sortField: nexusSort) }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal)

            if let err = service.nexusError {
                Text(err).font(.caption).foregroundColor(.red).padding(.horizontal)
            }
            if service.nexusDownloadingFileId != nil {
                VStack(spacing: 4) {
                    ProgressView(value: service.nexusDownloadProgress)
                    Text(service.nexusDownloadStatus).font(.caption).foregroundColor(.secondary)
                }
                .padding(.horizontal)
            }

            if service.nexusLoading {
                ProgressView("正在加载 Nexus Mods…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(service.nexusMods) { mod in
                    HStack(spacing: 10) {
                        AsyncImage(url: mod.pictureUrl.flatMap(URL.init)) { img in
                            img.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Color.gray.opacity(0.25)
                        }
                        .frame(width: 64, height: 48)
                        .cornerRadius(8)
                        .clipped()

                        VStack(alignment: .leading, spacing: 3) {
                            Text(mod.name).font(.subheadline.bold()).lineLimit(1)
                            Text("作者：\(mod.author) · v\(mod.version) · 赞 \(mod.endorsements)")
                                .font(.caption2).foregroundColor(.secondary)
                            if !mod.summary.isEmpty {
                                Text(mod.summary).font(.caption2).foregroundColor(.secondary).lineLimit(2)
                            }
                        }
                        Spacer()
                        Button("选文件") {
                            selectedNexusMod = mod
                            nexusFiles = []
                            loadingFiles = true
                            Task {
                                do {
                                    nexusFiles = try await service.fetchNexusFiles(modId: mod.id)
                                } catch {
                                    alertMessage = "获取文件列表失败：\(error.localizedDescription)"
                                }
                                loadingFiles = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .font(.caption.bold())
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    // MARK: - Sheets

    private func nexusFilesSheet(for mod: IsaacNexusModCard) -> some View {
        NavigationView {
            Group {
                if loadingFiles {
                    ProgressView("加载文件列表…")
                } else if nexusFiles.isEmpty {
                    Text("该 Mod 暂无可下载文件").foregroundColor(.secondary)
                } else {
                    List(nexusFiles) { file in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(file.name).font(.subheadline.bold())
                            Text("v\(file.version) · \(file.category) · \(ByteCountFormatter.string(fromByteCount: file.sizeInBytes, countStyle: .file))")
                                .font(.caption2).foregroundColor(.secondary)
                            HStack(spacing: 8) {
                                if let apiKey = service.effectiveNexusApiKey(documentsURL: documentsURL), !apiKey.isEmpty {
                                    Button("API 直链高速下载") {
                                        selectedNexusMod = nil
                                        Task {
                                            do {
                                                let dlURL = try await service.fetchNexusDirectDownloadURL(modId: mod.id, fileId: file.id, apiKey: apiKey)
                                                let res = await service.downloadAndInstallNexusURL(
                                                    dlURL, suggestedFileName: "\(file.name).zip",
                                                    mod: mod, fileId: file.id, documentsURL: documentsURL
                                                )
                                                handleInstallResult(res, title: mod.name)
                                            } catch {
                                                alertMessage = error.localizedDescription
                                            }
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .font(.caption.bold())
                                }

                                Button("网页免会员下载") {
                                    let page = URL(string: "https://www.nexusmods.com/\(IsaacWorkshopService.nexusDomain)/mods/\(mod.id)?tab=files&file_id=\(file.id)")!
                                    selectedNexusMod = nil
                                    freeWebContext = (mod: mod, file: file)
                                    freeWebInterceptURL = page
                                }
                                .buttonStyle(.bordered)
                                .font(.caption.bold())
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle(mod.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { selectedNexusMod = nil }
                }
            }
        }
    }

    private var nexusApiKeySheet: some View {
        NavigationView {
            Form {
                Section(header: Text("Nexus Mods API Key (可选，免费账号无需填写)"),
                        footer: Text("如果你在 LiveContainer 的 LCModHub 中已经保存了 Nexus API Key，本应用会自动读取共享，无需重复粘贴。免费账号直接点「网页免会员下载」即可。")) {
                    TextField("粘贴 Personal API Key", text: $service.nexusApiKey)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
            }
            .navigationTitle("N 网设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { showingApiKeySheet = false }
                }
            }
        }
    }

    private func handleInstallResult(_ res: Result<IsaacCompatReport, Error>, title: String) {
        switch res {
        case .success(let newReport):
            self.report = newReport
            self.alertMessage = "《\(title)》已安装并自动完成 iOS 适配修复！重启游戏即可生效。"
        case .failure(let err):
            self.alertMessage = "安装失败：\(err.localizedDescription)"
        }
    }
}

// MARK: - Free-User Nexus Mods WebView Download Interceptor

private struct IsaacNexusWebDownloadSheet: View {
    let url: URL
    let title: String
    let onInterceptedDownload: (URL, String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            NexusInterceptWebView(url: url, onIntercepted: onInterceptedDownload)
                .navigationTitle("点击 Slow Download 自动接管")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                }
        }
    }
}

private struct NexusInterceptWebView: UIViewRepresentable {
    let url: URL
    let onIntercepted: (URL, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onIntercepted: onIntercepted) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.load(URLRequest(url: url))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onIntercepted: (URL, String) -> Void
        private var fired = false
        init(onIntercepted: @escaping (URL, String) -> Void) { self.onIntercepted = onIntercepted }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let target = navigationAction.request.url, isDirectModArchive(target), !fired {
                fired = true
                decisionHandler(.cancel)
                let fname = target.lastPathComponent.isEmpty ? "nexus_mod.zip" : target.lastPathComponent
                onIntercepted(target, fname)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if let target = navigationResponse.response.url,
               (!navigationResponse.canShowMIMEType || isDirectModArchive(target)),
               !fired {
                fired = true
                decisionHandler(.cancel)
                let fname = navigationResponse.response.suggestedFilename ?? (target.lastPathComponent.isEmpty ? "nexus_mod.zip" : target.lastPathComponent)
                onIntercepted(target, fname)
                return
            }
            decisionHandler(.allow)
        }

        private func isDirectModArchive(_ url: URL) -> Bool {
            let host = (url.host ?? "").lowercased()
            let path = url.path.lowercased()
            if host.contains("cf-files.nexusmods.com") || host.contains("supporter-files.nexusmods.com") || host.contains("files.nexus-cdn.com") {
                return true
            }
            return path.hasSuffix(".zip") || path.hasSuffix(".7z") || path.hasSuffix(".rar")
        }
    }
}
