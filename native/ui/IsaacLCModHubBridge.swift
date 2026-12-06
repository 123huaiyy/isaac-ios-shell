import Foundation

// Proactive adapter for unmodified LiveContainer-3.8.14-Ultimate & LCModHub.dylib.
// Reads host LCModHub Nexus API key & concurrency settings when running inside LiveContainer,
// and deploys mods into clean Documents/Isaac/mods/<ModFolder>/ directories.

public struct IsaacLCModHubEnvironment {
    public let isLiveContainer: Bool
    public let lcModHubDetected: Bool
    public let lcModHubVersion: String?
    public let sharedNexusApiKey: String?
    public let sharedMaxConnections: Int
    public let bridgeModCount: Int
}

public final class IsaacLCModHubBridge {
    public static let shared = IsaacLCModHubBridge()
    private init() {}

    public func discoverHostLCModHubURL(gameDocsURL: URL) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let lcHome = ProcessInfo.processInfo.environment["LC_HOME_PATH"], !lcHome.isEmpty {
            candidates.append(URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/LCModHub", isDirectory: true))
        }

        let path = gameDocsURL.standardizedFileURL.path
        if let range = path.range(of: "/Data/Application/") {
            let lcDocsPrefix = String(path[..<range.lowerBound])
            candidates.append(URL(fileURLWithPath: lcDocsPrefix).appendingPathComponent("LCModHub", isDirectory: true))
        }

        var cur = gameDocsURL.deletingLastPathComponent()
        for _ in 0..<5 {
            candidates.append(cur.appendingPathComponent("LCModHub", isDirectory: true))
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path { break }
            cur = parent
        }

        for cand in candidates {
            if fm.fileExists(atPath: cand.appendingPathComponent("settings.json").path) ||
               fm.fileExists(atPath: cand.appendingPathComponent("mods_library.json").path) {
                return cand
            }
        }
        return nil
    }

    public func probeEnvironment(documentsURL: URL) -> IsaacLCModHubEnvironment {
        let env = ProcessInfo.processInfo.environment
        let isLC = (env["LC_HOME_PATH"]?.isEmpty == false) ||
                   documentsURL.standardizedFileURL.path.contains("/Data/Application/")

        var bridgeVersion: String? = nil
        var bridgeCount = 0
        var sharedMaxConn = 6
        let bridgeURL = documentsURL.appendingPathComponent(".lcmodhub_bridge.json")
        if let data = try? Data(contentsOf: bridgeURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            bridgeVersion = obj["lcModHubVersion"] as? String
            if let arr = obj["mods"] as? [[String: Any]] { bridgeCount = arr.count }
            if let mc = obj["downloaderMaxConnections"] as? Int, mc >= 1 && mc <= 8 { sharedMaxConn = mc }
        }

        var apiKey: String? = nil
        var detected = bridgeVersion != nil
        if let hostDir = discoverHostLCModHubURL(gameDocsURL: documentsURL) {
            detected = true
            let settingsURL = hostDir.appendingPathComponent("settings.json")
            if let sData = try? Data(contentsOf: settingsURL),
               let sObj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any] {
                if let k = sObj["nexusApiKey"] as? String, !k.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    apiKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let mc = sObj["downloaderMaxConnections"] as? Int, mc >= 1 && mc <= 8 {
                    sharedMaxConn = mc
                }
            }
        }

        return IsaacLCModHubEnvironment(
            isLiveContainer: isLC,
            lcModHubDetected: detected,
            lcModHubVersion: bridgeVersion,
            sharedNexusApiKey: apiKey,
            sharedMaxConnections: sharedMaxConn,
            bridgeModCount: bridgeCount
        )
    }

    public func recordInGameInstall(
        documentsURL: URL,
        folderName: String,
        name: String,
        author: String?,
        version: String?,
        source: String,
        nexusModId: Int? = nil,
        workshopId: String? = nil,
        previewImageUrl: String? = nil
    ) {
        let metaURL = documentsURL.appendingPathComponent(".isaac_installed_meta.json")
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: metaURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            root = obj
        }
        var folders = (root["folders"] as? [String: Any]) ?? [:]
        var entry: [String: Any] = [
            "name": name,
            "source": source,
            "installedAt": Int64(Date().timeIntervalSince1970)
        ]
        if let a = author, !a.isEmpty { entry["author"] = a }
        if let v = version, !v.isEmpty { entry["version"] = v }
        if let nid = nexusModId, nid > 0 { entry["nexusModId"] = nid }
        if let wid = workshopId, !wid.isEmpty { entry["workshopId"] = wid }
        if let img = previewImageUrl, !img.isEmpty { entry["previewImageUrl"] = img }
        folders[folderName] = entry
        root["folders"] = folders
        if let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: metaURL, options: .atomic)
        }
    }
}
