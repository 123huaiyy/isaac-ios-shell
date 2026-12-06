import Foundation
import SwiftUI

// Unified Steam Workshop (AppID 250900) + NexusMods (domain: thebindingofisaacrebirth, gameId: 1293)
// downloader & installer for Isaac-iOS. Every installed mod immediately passes through
// IsaacAutoCompatEngine for APFS case/path repair, GLES3 shader transpilation, and RGON gate scanning!

public struct IsaacNexusModCard: Identifiable, Hashable {
    public let id: Int
    public let name: String
    public let summary: String
    public let author: String
    public let version: String
    public let pictureUrl: String?
    public let downloads: Int
    public let endorsements: Int
    public let updatedAt: Int64?
}

public struct IsaacNexusModFile: Identifiable, Hashable {
    public let id: Int
    public let name: String
    public let version: String
    public let sizeInBytes: Int64
    public let category: String
    public let uri: String
    public let description: String
}

public enum IsaacWorkshopError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        if case .message(let s) = self { return s }
        return nil
    }
}

@MainActor
final class IsaacWorkshopService: ObservableObject {
    static let shared = IsaacWorkshopService()
    static let isaacAppID: UInt32 = 250900
    static let nexusDomain = "thebindingofisaacrebirth"
    static let nexusGameId = 1293

    @Published var steamSignedIn: Bool = false
    @Published var steamAccountName: String? = nil
    @Published var steamLicenseVerified: Bool = false
    @Published var steamCheckingLicense: Bool = false
    @Published var steamLicenseError: String? = nil
    @Published var steamItems: [SteamWorkshopItem] = []
    @Published var steamLoading: Bool = false
    @Published var steamError: String? = nil
    @Published var steamDownloadingId: UInt64? = nil
    @Published var steamDownloadProgress: Double = 0
    @Published var steamDownloadStatus: String = ""

    @Published var nexusMods: [IsaacNexusModCard] = []
    @Published var nexusLoading: Bool = false
    @Published var nexusError: String? = nil
    @Published var nexusDownloadingFileId: Int? = nil
    @Published var nexusDownloadProgress: Double = 0
    @Published var nexusDownloadStatus: String = ""
    @Published var nexusApiKey: String = UserDefaults.standard.string(forKey: "isaac.nexus.apikey") ?? "" {
        didSet { UserDefaults.standard.set(nexusApiKey, forKey: "isaac.nexus.apikey") }
    }

    private let session = SteamSession()
    private lazy var fetcher = SteamLibraryFetcher(session: session)
    private lazy var depotDownloader = DepotDownloader(session: session)
    private var signInObserver: NSObjectProtocol?

    private init() {
        refreshSteamSignIn()
        signInObserver = NotificationCenter.default.addObserver(forName: SteamSignIn.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshSteamSignIn() }
        }
    }

    public func refreshSteamSignIn() {
        steamSignedIn = SteamSignIn.isSignedIn
        steamAccountName = SteamSignIn.accountName
        if !steamSignedIn {
            steamLicenseVerified = false
            steamLicenseError = nil
        }
    }

    public func verifyIsaacSteamLicense() async {
        guard !steamCheckingLicense else { return }
        refreshSteamSignIn()
        guard steamSignedIn else {
            steamLicenseError = "请先登录拥有《以撒的结合：重生》(AppID 250900) 的 Steam 账号。"
            return
        }
        if steamLicenseVerified { return }
        steamCheckingLicense = true
        steamLicenseError = nil
        defer { steamCheckingLicense = false }

        do {
            try await session.ensureConnected()
            guard session.steamID != 0 else { throw SteamError.disconnected }
            let packages = try await session.awaitPersonalLicenseList()
            let owns = try await fetcher.includesApp(Self.isaacAppID, in: packages)
            guard owns else {
                throw IsaacWorkshopError.message("当前 Steam 账号未持有《以撒的结合：重生》(AppID 250900) 正版许可，无法经 SteamPipe 下载工坊内容（你仍可直接使用 N网 或本地 ZIP 导入）。")
            }
            steamLicenseVerified = true
        } catch {
            steamLicenseError = (error as? LocalizedError)?.errorDescription ?? SteamSignIn.message(error)
        }
    }

    // MARK: - Steam Workshop Browse / Search / Download

    func loadSteamWorkshop(order: SteamWorkshopRequests.Order, query: String, page: UInt32 = 1) async {
        if !steamLicenseVerified { await verifyIsaacSteamLicense() }
        guard steamLicenseVerified else {
            steamError = steamLicenseError ?? "请先登录并验证 Steam 账号"
            return
        }
        steamLoading = true
        steamError = nil
        defer { steamLoading = false }

        do {
            try await session.ensureConnected()
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

            if let directId = extractWorkshopID(from: trimmed) {
                let resp = try await session.callServiceMethodWithResult(
                    method: .workshopGetDetails,
                    body: SteamWorkshopRequests.details(appID: Self.isaacAppID, ids: [directId], full: true),
                    timeout: 20
                )
                guard resp.eresult == 1 else { throw IsaacWorkshopError.message("Steam 返回错误码 \(resp.eresult)") }
                let parsed = try SteamWorkshopRequests.page(resp.body, itemsField: 1, totalField: nil)
                steamItems = parsed.items.filter { $0.result == 1 && $0.appID == Self.isaacAppID }
                if steamItems.isEmpty { steamError = "未找到属于《以撒的结合》的工坊物品 #\(directId)" }
                return
            }

            let effectiveOrder: SteamWorkshopRequests.Order = trimmed.isEmpty ? (order == .search ? .trend : order) : .search
            let resp = try await session.callServiceMethodWithResult(
                method: .workshopQueryFiles,
                body: SteamWorkshopRequests.query(appID: Self.isaacAppID, order: effectiveOrder, text: trimmed, page: page),
                timeout: 20
            )
            guard resp.eresult == 1 else { throw IsaacWorkshopError.message("工坊查询失败 (EResult=\(resp.eresult))") }
            let parsed = try SteamWorkshopRequests.page(resp.body, itemsField: 2)
            steamItems = parsed.items.filter { $0.downloadable }
        } catch {
            steamError = (error as? LocalizedError)?.errorDescription ?? SteamSignIn.message(error)
        }
    }

    func downloadSteamWorkshopItem(_ item: SteamWorkshopItem, documentsURL: URL) async -> Result<IsaacCompatReport, Error> {
        if !steamLicenseVerified { await verifyIsaacSteamLicense() }
        guard steamLicenseVerified else {
            return .failure(IsaacWorkshopError.message(steamLicenseError ?? "请先验证 Steam 正版许可"))
        }

        steamDownloadingId = item.id
        steamDownloadProgress = 0.05
        steamDownloadStatus = "正在连接 SteamPipe CDN…"
        defer { steamDownloadingId = nil; steamDownloadStatus = "" }

        let fm = FileManager.default
        let safeTitle = sanitizeFolderName(item.title, fallback: "Workshop_\(item.id)")
        let folderName = "\(safeTitle)_\(item.id)"
        let targetDir = IsaacAutoCompatEngine.shared.modsDirURL(documentsURL: documentsURL)
            .appendingPathComponent(folderName, isDirectory: true)
        let journalDir = fm.temporaryDirectory.appendingPathComponent("isaac-ws-journal-\(item.id)", isDirectory: true)
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("isaac-ws-stage-\(item.id)", isDirectory: true)

        try? fm.removeItem(at: stagingDir)
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: journalDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir); try? fm.removeItem(at: journalDir) }

        do {
            try await session.ensureConnected()
            if item.content != 0 && item.fileURL.isEmpty {
                _ = try await depotDownloader.installWorkshopItem(
                    appID: Self.isaacAppID,
                    itemID: item.id,
                    manifestGID: item.content,
                    into: stagingDir,
                    journalDir: journalDir
                ) { [weak self] prog in
                    Task { @MainActor in
                        let frac = prog.fraction
                        self?.steamDownloadProgress = max(0.05, min(0.94, frac))
                        self?.steamDownloadStatus = "下载中 \(Int(frac * 100))%…"
                    }
                }
            } else if let directURL = URL(string: item.fileURL), !item.fileURL.isEmpty {
                steamDownloadStatus = "正在下载工坊直链压缩包…"
                let (tmpURL, _) = try await URLSession.shared.download(from: directURL)
                var errBuf = [CChar](repeating: 0, count: 256)
                if !brotato_zip_extract_all(tmpURL.path, stagingDir.path, &errBuf, errBuf.count) {
                    let fname = item.fileName.isEmpty ? "\(item.id).zip" : URL(fileURLWithPath: item.fileName).lastPathComponent
                    try fm.moveItem(at: tmpURL, to: stagingDir.appendingPathComponent(fname))
                }
            } else {
                throw IsaacWorkshopError.message("该工坊条目没有可下载的内容清单")
            }

            steamDownloadProgress = 0.96
            steamDownloadStatus = "正在部署并执行 iOS 自动适配修复…"
            try? fm.removeItem(at: targetDir)
            try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: stagingDir, to: targetDir)

            IsaacLCModHubBridge.shared.recordInGameInstall(
                documentsURL: documentsURL,
                folderName: folderName,
                name: item.title,
                author: nil,
                version: nil,
                source: "workshop",
                workshopId: String(item.id),
                previewImageUrl: item.normalizedPreviewURL?.absoluteString
            )

            let report = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: false)
            steamDownloadProgress = 1.0
            return .success(report)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - NexusMods GraphQL Browse / File List / Download

    public func loadNexusMods(keyword: String, sortField: String = "endorsements", offset: Int = 0) async {
        nexusLoading = true
        nexusError = nil
        defer { nexusLoading = false }

        let escapedKw = keyword
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        let filterClause = escapedKw.isEmpty
            ? "{ gameDomainName: [{ value: \"\(Self.nexusDomain)\", op: EQUALS }] }"
            : "{ gameDomainName: [{ value: \"\(Self.nexusDomain)\", op: EQUALS }], name: [{ value: \"\(escapedKw)\", op: WILDCARD }] }"

        let gql = """
        {
          mods(filter: \(filterClause), sort: [{ \(sortField): { direction: DESC } }], offset: \(offset), count: 24) {
            nodes { modId name summary author version pictureUrl downloads endorsements updatedAt }
          }
        }
        """

        do {
            let json = try await postNexusGraphQL(gql)
            guard let dataObj = json["data"] as? [String: Any],
                  let modsObj = dataObj["mods"] as? [String: Any],
                  let nodes = modsObj["nodes"] as? [[String: Any]] else {
                nexusMods = []
                return
            }
            nexusMods = nodes.compactMap { n in
                guard let id = n["modId"] as? Int else { return nil }
                var updatedTs: Int64? = nil
                if let iso = n["updatedAt"] as? String, let dt = ISO8601DateFormatter().date(from: iso) {
                    updatedTs = Int64(dt.timeIntervalSince1970)
                }
                return IsaacNexusModCard(
                    id: id,
                    name: (n["name"] as? String) ?? "Mod #\(id)",
                    summary: (n["summary"] as? String) ?? "",
                    author: (n["author"] as? String) ?? "Unknown",
                    version: (n["version"] as? String) ?? "",
                    pictureUrl: n["pictureUrl"] as? String,
                    downloads: (n["downloads"] as? Int) ?? 0,
                    endorsements: (n["endorsements"] as? Int) ?? 0,
                    updatedAt: updatedTs
                )
            }
        } catch {
            nexusError = error.localizedDescription
        }
    }

    public func fetchNexusFiles(modId: Int) async throws -> [IsaacNexusModFile] {
        let gql = """
        { modFiles(modId: \(modId), gameId: \(Self.nexusGameId)) { fileId name version sizeInBytes category uri description } }
        """
        let json = try await postNexusGraphQL(gql)
        guard let dataObj = json["data"] as? [String: Any],
              let arr = dataObj["modFiles"] as? [[String: Any]] else { return [] }
        return arr.compactMap { f in
            guard let fid = f["fileId"] as? Int else { return nil }
            let sz: Int64
            if let num = f["sizeInBytes"] as? NSNumber { sz = num.int64Value }
            else if let str = f["sizeInBytes"] as? String, let v = Int64(str) { sz = v }
            else { sz = 0 }
            return IsaacNexusModFile(
                id: fid,
                name: (f["name"] as? String) ?? "File #\(fid)",
                version: (f["version"] as? String) ?? "",
                sizeInBytes: sz,
                category: (f["category"] as? String) ?? "",
                uri: (f["uri"] as? String) ?? "",
                description: (f["description"] as? String) ?? ""
            )
        }
    }

    public func effectiveNexusApiKey(documentsURL: URL) -> String? {
        let local = nexusApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !local.isEmpty { return local }
        return IsaacLCModHubBridge.shared.probeEnvironment(documentsURL: documentsURL).sharedNexusApiKey
    }

    public func fetchNexusDirectDownloadURL(modId: Int, fileId: Int, apiKey: String) async throws -> URL {
        guard let url = URL(string: "https://api.nexusmods.com/v1/games/\(Self.nexusDomain)/mods/\(modId)/files/\(fileId)/download_link.json") else {
            throw IsaacWorkshopError.message("无效的 N 网下载接口")
        }
        var req = URLRequest(url: url)
        req.setValue(apiKey, forHTTPHeaderField: "apikey")
        req.setValue("Isaac-iOS/1.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw IsaacWorkshopError.message("N网 API 返回 HTTP \(http.statusCode)（免费账号请点「网页免会员下载」）")
        }
        guard let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              let firstUri = arr.first?["URI"] as? String,
              let dlURL = URL(string: firstUri) else {
            throw IsaacWorkshopError.message("未获取到 N 网直链地址")
        }
        return dlURL
    }

    public func downloadAndInstallNexusURL(
        _ directURL: URL,
        suggestedFileName: String,
        mod: IsaacNexusModCard?,
        fileId: Int,
        documentsURL: URL
    ) async -> Result<IsaacCompatReport, Error> {
        nexusDownloadingFileId = fileId
        nexusDownloadProgress = 0.05
        nexusDownloadStatus = "正在多线程下载…"
        defer { nexusDownloadingFileId = nil; nexusDownloadStatus = "" }

        let maxConns = UInt(IsaacLCModHubBridge.shared.probeEnvironment(documentsURL: documentsURL).sharedMaxConnections)
        let req = SVDownloadRequest()
        req.url = directURL
        req.suggestedFileName = suggestedFileName
        req.maxConnections = max(1, min(8, maxConns))

        do {
            let localURL: URL = try await withCheckedThrowingContinuation { cont in
                _ = SVDownloader.shared().startDownload(with: req, progress: { [weak self] p in
                    Task { @MainActor in
                        self?.nexusDownloadProgress = max(0.05, min(0.94, p.fraction))
                        self?.nexusDownloadStatus = p.statusMessage
                    }
                }, completion: { fileURL, _, err in
                    if let err { cont.resume(throwing: err) }
                    else if let fileURL { cont.resume(returning: fileURL) }
                    else { cont.resume(throwing: IsaacWorkshopError.message("下载未返回本地文件")) }
                })
            }

            nexusDownloadProgress = 0.96
            nexusDownloadStatus = "正在解压并执行 iOS 自动适配修复…"
            let report = try installLocalArchive(
                archiveURL: localURL,
                displayName: mod?.name ?? localURL.deletingPathExtension().lastPathComponent,
                author: mod?.author,
                version: mod?.version,
                source: "nexus",
                nexusModId: mod?.id,
                previewImageUrl: mod?.pictureUrl,
                documentsURL: documentsURL
            )
            try? FileManager.default.removeItem(at: localURL)
            nexusDownloadProgress = 1.0
            return .success(report)
        } catch {
            return .failure(error)
        }
    }

    public func installLocalArchive(
        archiveURL: URL,
        displayName: String? = nil,
        author: String? = nil,
        version: String? = nil,
        source: String = "local",
        nexusModId: Int? = nil,
        previewImageUrl: String? = nil,
        documentsURL: URL
    ) throws -> IsaacCompatReport {
        let fm = FileManager.default
        let modsDir = IsaacAutoCompatEngine.shared.modsDirURL(documentsURL: documentsURL)
        try fm.createDirectory(at: modsDir, withIntermediateDirectories: true)

        let baseTitle = displayName ?? archiveURL.deletingPathExtension().lastPathComponent
        let prefix = nexusModId != nil ? "NX_\(nexusModId!)_" : ""
        let folderName = sanitizeFolderName("\(prefix)\(baseTitle)", fallback: "Mod_\(Int(Date().timeIntervalSince1970))")
        let targetDir = modsDir.appendingPathComponent(folderName, isDirectory: true)

        try? fm.removeItem(at: targetDir)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        var errBuf = [CChar](repeating: 0, count: 256)
        if !brotato_zip_extract_all(archiveURL.path, targetDir.path, &errBuf, errBuf.count) {
            throw IsaacWorkshopError.message("ZIP 解压失败：\(String(cString: errBuf))")
        }

        IsaacLCModHubBridge.shared.recordInGameInstall(
            documentsURL: documentsURL,
            folderName: folderName,
            name: baseTitle,
            author: author,
            version: version,
            source: source,
            nexusModId: nexusModId,
            previewImageUrl: previewImageUrl
        )

        return IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: false)
    }

    private func postNexusGraphQL(_ query: String) async throws -> [String: Any] {
        guard let url = URL(string: "https://api.nexusmods.com/v2/graphql") else {
            throw IsaacWorkshopError.message("Invalid GraphQL URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Isaac-iOS/1.0", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": query])
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw IsaacWorkshopError.message("N网 GraphQL 返回 HTTP \(http.statusCode)")
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw IsaacWorkshopError.message("N网返回数据格式异常")
        }
        return obj
    }

    private func extractWorkshopID(from input: String) -> UInt64? {
        if let direct = UInt64(input), direct > 100000 { return direct }
        if let rx = try? NSRegularExpression(pattern: "id=([0-9]{6,15})"),
           let m = rx.firstMatch(in: input, range: NSRange(location: 0, length: (input as NSString).length)),
           m.numberOfRanges >= 2 {
            return UInt64((input as NSString).substring(with: m.range(at: 1)))
        }
        return nil
    }

    private func sanitizeFolderName(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_")).prefix(48)
        return s.isEmpty ? fallback : String(s)
    }
}
