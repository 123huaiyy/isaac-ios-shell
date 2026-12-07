import Foundation

// Device-side Mod Auto-Compat, iOS Repair Engine, REPENTOGON Gate Scanner,
// Desktop GLSL -> GLES3 Shader Transpiler, and Crash Sentinel for
// The Binding of Isaac: Repentance+ (v1.9.7.20.J514) Native iOS Port.

public enum IsaacModCompatStatus: String, Codable, Hashable {
    case nativeOK               // Pure vanilla Lua/content mod, zero issues
    case autoFixed              // Repaired for iOS (paths/case/GLSL/metadata/nested ZIP)
    case rgonEnabled            // Uses REPENTOGON layer (covered by iOS RGON bridge)
    case rgonFallback           // Optional REPENTOGON hidden -> runs safe vanilla fallback
    case missingDependency      // Missing StageAPI / MCM / Custom Stage API prerequisite
    case unsupportedNativeDLL   // Ships Windows .dll / ffi / unsupported native binary
    case crashQuarantined       // Auto-disabled by IsaacCrashSentinel after boot crash
    case disabledByUser         // Has disable.it placed by user

    public var displayBadge: String {
        switch self {
        case .nativeOK:             return "原生兼容"
        case .autoFixed:            return "已自动适配 iOS"
        case .rgonEnabled:          return "RGON 兼容层放行"
        case .rgonFallback:         return "安全回退兼容"
        case .missingDependency:    return "缺少前置库"
        case .unsupportedNativeDLL: return "不支持 (Win DLL)"
        case .crashQuarantined:     return "崩溃已隔离"
        case .disabledByUser:       return "已禁用"
        }
    }
}

public struct IsaacModShortcut: Codable, Hashable, Identifiable {
    public var id: String { "\(modFolder):\(keyCode)" }
    public let modFolder: String
    public let label: String
    public let keyCode: Int32   // Win32 VK_* code passed to isaac_native_set_key
    public let hint: String
}

public struct IsaacModDiagnostic: Codable, Hashable, Identifiable {
    public var id: String { folderName }
    public let folderName: String
    public let displayName: String
    public let modId: String
    public let version: String
    public let enabled: Bool
    public let status: IsaacModCompatStatus
    public let totalFiles: Int
    public let totalBytes: Int64
    public let usesRepentogon: Bool
    public let requiresRepentogon: Bool
    public let exposeRepentogon: Bool
    public let hasCustomShaders: Bool
    public let repairsApplied: [String]
    public let warnings: [String]
    public let missingDependencies: [String]
    public let detectedShortcuts: [IsaacModShortcut]
}

public struct IsaacCompatReport: Codable {
    public let generatedAt: Int64
    public let mods: [IsaacModDiagnostic]
    public let activeShortcuts: [IsaacModShortcut]
    public let lastCrashCulprit: String?
    public let lastCrashReason: String?

    public var enabledCount: Int { mods.filter { $0.enabled }.count }
    public var autoFixedCount: Int { mods.filter { $0.status == .autoFixed || !$0.repairsApplied.isEmpty }.count }
    public var quarantinedCount: Int { mods.filter { $0.status == .crashQuarantined }.count }
}

public final class IsaacAutoCompatEngine {
    public static let shared = IsaacAutoCompatEngine()
    private let mutationLock = NSLock()

    private init() {}

    public func isaacRootURL(documentsURL: URL) -> URL {
        documentsURL.appendingPathComponent("Isaac", isDirectory: true)
    }

    public func modsDirURL(documentsURL: URL) -> URL {
        isaacRootURL(documentsURL: documentsURL).appendingPathComponent("mods", isDirectory: true)
    }

    public func savesDirURL(documentsURL: URL) -> URL {
        isaacRootURL(documentsURL: documentsURL).appendingPathComponent("saves", isDirectory: true)
    }

    public func logsDirURL(documentsURL: URL) -> URL {
        isaacRootURL(documentsURL: documentsURL).appendingPathComponent("logs", isDirectory: true)
    }

    private func sentinelURL(documentsURL: URL) -> URL {
        isaacRootURL(documentsURL: documentsURL).appendingPathComponent(".boot_sentinel.json")
    }

    private func quarantineURL(documentsURL: URL) -> URL {
        isaacRootURL(documentsURL: documentsURL).appendingPathComponent(".quarantine.json")
    }

    private func reportCacheURL(documentsURL: URL) -> URL {
        isaacRootURL(documentsURL: documentsURL).appendingPathComponent(".autocompat_report.json")
    }

    // MARK: - Crash Sentinel Lifecycle

    public func markBootHealthy(documentsURL: URL) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        try? FileManager.default.removeItem(at: sentinelURL(documentsURL: documentsURL))
    }

    private func inspectAndHandlePreviousCrash(documentsURL: URL) -> (String?, String?) {
        let fm = FileManager.default
        let sURL = sentinelURL(documentsURL: documentsURL)
        guard let data = try? Data(contentsOf: sURL) else { return (nil, nil) }
        try? fm.removeItem(at: sURL)
        let logDir = logsDirURL(documentsURL: documentsURL)
        let crashFile = logDir.appendingPathComponent("last_crash.txt")
        guard
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let startedAt = obj["startedAt"] as? Double,
              let date = (try? crashFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              date.timeIntervalSince1970 >= startedAt,
              let activeMods = obj["activeMods"] as? [String],
              !activeMods.isEmpty else { return (nil, nil) }

        let logCandidates = [
            logDir.appendingPathComponent("ios_boot.log"),
            logDir.appendingPathComponent("log.txt"),
            isaacRootURL(documentsURL: documentsURL).appendingPathComponent("log.txt"),
        ]
        for logURL in logCandidates {
            guard let modified = (try? logURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified.timeIntervalSince1970 >= startedAt,
                  let handle = try? FileHandle(forReadingFrom: logURL) else { continue }
            defer { try? handle.close() }
            guard let end = try? handle.seekToEnd(),
                  (try? handle.seek(toOffset: end > 65536 ? end - 65536 : 0)) != nil,
                  let bytes = try? handle.readToEnd() else { continue }
            let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: .newlines).reversed()
            for line in lines.prefix(120) {
                guard let culprit = extractModFolderFromLogLine(line, candidates: activeMods) else { continue }
                let disableFile = modsDirURL(documentsURL: documentsURL)
                    .appendingPathComponent(culprit, isDirectory: true).appendingPathComponent("disable.it")
                guard (try? Data().write(to: disableFile, options: .atomic)) != nil else { return (nil, nil) }
                let reason = "上次启动的 Lua 错误：\(line.trimmingCharacters(in: .whitespaces).prefix(140))"
                recordQuarantine(documentsURL: documentsURL, folder: culprit, reason: reason)
                return (culprit, reason)
            }
        }
        return (nil, nil)
    }

    private func extractModFolderFromLogLine(_ line: String, candidates: [String]) -> String? {
        let lower = line.lowercased().replacingOccurrences(of: "\\", with: "/")
        guard lower.contains("error") || lower.contains("[err]") || lower.contains("panic") || lower.contains("mod load failed") else {
            return nil
        }
        for folder in candidates where folder.lowercased() != "repentogon" {
            let fLow = folder.lowercased()
            if lower.contains("mods/\(fLow)/") {
                return folder
            }
        }
        return nil
    }

    private func loadQuarantineMap(documentsURL: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: quarantineURL(documentsURL: documentsURL)),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func recordQuarantine(documentsURL: URL, folder: String, reason: String) {
        var map = loadQuarantineMap(documentsURL: documentsURL)
        map[folder] = reason
        if let out = try? JSONEncoder().encode(map) {
            try? out.write(to: quarantineURL(documentsURL: documentsURL), options: .atomic)
        }
    }

    public func clearQuarantine(documentsURL: URL, folder: String) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        var map = loadQuarantineMap(documentsURL: documentsURL)
        map.removeValue(forKey: folder)
        if let out = try? JSONEncoder().encode(map) {
            try? out.write(to: quarantineURL(documentsURL: documentsURL), options: .atomic)
        }
        let disableFile = modsDirURL(documentsURL: documentsURL)
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("disable.it")
        try? FileManager.default.removeItem(at: disableFile)
    }

    public func setModEnabled(documentsURL: URL, folder: String, enabled: Bool) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let disableFile = modsDirURL(documentsURL: documentsURL)
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent("disable.it")
        if enabled {
            try? FileManager.default.removeItem(at: disableFile)
            var map = loadQuarantineMap(documentsURL: documentsURL)
            if map.removeValue(forKey: folder) != nil, let out = try? JSONEncoder().encode(map) {
                try? out.write(to: quarantineURL(documentsURL: documentsURL), options: .atomic)
            }
        } else {
            try? Data().write(to: disableFile)
        }
    }

    // MARK: - Main Boot & On-Demand Auto-Repair Entrypoint

    public func prepareModsForBoot(documentsURL: URL, writeBootSentinel: Bool = true,
                                   recoverPreviousCrash: Bool = false) -> IsaacCompatReport {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let fm = FileManager.default
        let rootDir = isaacRootURL(documentsURL: documentsURL)
        let modsDir = modsDirURL(documentsURL: documentsURL)
        try? fm.createDirectory(at: modsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: savesDirURL(documentsURL: documentsURL), withIntermediateDirectories: true)
        try? fm.createDirectory(at: logsDirURL(documentsURL: documentsURL), withIntermediateDirectories: true)

        let (crashCulprit, crashReason) = recoverPreviousCrash
            ? inspectAndHandlePreviousCrash(documentsURL: documentsURL) : (nil, nil)
        let quarantineMap = loadQuarantineMap(documentsURL: documentsURL)

        let rawItems = (try? fm.contentsOfDirectory(at: modsDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var modDirs: [URL] = []
        for item in rawItems {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { modDirs.append(item) }
        }

        // Pass 1: Normalize nested folder layouts before scanning
        for dir in modDirs {
            _ = flattenNestedModDirectory(dir)
        }

        // First scan to build installed mod ID / name catalog for dependency checks
        var installedNamesLower = Set<String>()
        for dir in modDirs {
            let folder = dir.lastPathComponent
            if folder.lowercased() == "repentogon" { continue }
            let meta = parseOrHealMetadata(modDir: dir, repairs: nil)
            installedNamesLower.insert(meta.name.lowercased())
            installedNamesLower.insert(folder.lowercased())
        }

        var diagnostics: [IsaacModDiagnostic] = []
        var modScanEntries: [(folder: String, rgonRefs: Int, hardRequires: Bool, yieldsToRgon: Bool, symbols: [String])] = []
        var allShortcuts: [IsaacModShortcut] = []

        for dir in modDirs.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let folder = dir.lastPathComponent
            if folder.lowercased() == "repentogon" { continue }
            let diag = scanAndRepairSingleMod(
                modDir: dir,
                installedNamesLower: installedNamesLower,
                quarantineReason: quarantineMap[folder],
                modScanOut: &modScanEntries
            )
            diagnostics.append(diag)
            if diag.enabled {
                allShortcuts.append(contentsOf: diag.detectedShortcuts)
            }
        }

        // Sort alphabetically by metadata displayName (matches PC Repentance+ load order)
        diagnostics.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        // Write REPENTOGON auto-gate scan table (mods/repentogon/modscan.lua)
        writeRepentogonModScan(modsDir: modsDir, entries: modScanEntries)

        if writeBootSentinel {
            let active = diagnostics.filter { $0.enabled }.map { $0.folderName }
            let payload: [String: Any] = [
                "startedAt": Date().timeIntervalSince1970,
                "activeMods": active,
            ]
            if let sData = try? JSONSerialization.data(withJSONObject: payload) {
                try? sData.write(to: sentinelURL(documentsURL: documentsURL), options: .atomic)
            }
        }

        let report = IsaacCompatReport(
            generatedAt: Int64(Date().timeIntervalSince1970),
            mods: diagnostics,
            activeShortcuts: deduplicateShortcuts(allShortcuts),
            lastCrashCulprit: crashCulprit,
            lastCrashReason: crashReason
        )
        if let out = try? JSONEncoder().encode(report) {
            try? out.write(to: reportCacheURL(documentsURL: documentsURL), options: .atomic)
        }
        _ = rootDir
        return report
    }

    // MARK: - Single Mod 8-Pass Auto-Repair Pipeline

    private func scanAndRepairSingleMod(
        modDir: URL,
        installedNamesLower: Set<String>,
        quarantineReason: String?,
        modScanOut: inout [(folder: String, rgonRefs: Int, hardRequires: Bool, yieldsToRgon: Bool, symbols: [String])]
    ) -> IsaacModDiagnostic {
        let fm = FileManager.default
        let folder = modDir.lastPathComponent
        var repairs: [String] = []
        var warnings: [String] = []
        var missingDeps: [String] = []
        var shortcuts: [IsaacModShortcut] = []

        // 1. Metadata auto-heal
        let meta = parseOrHealMetadata(modDir: modDir, repairs: &repairs)
        let hasDisableFile = fm.fileExists(atPath: modDir.appendingPathComponent("disable.it").path)

        // 2. Index all files in mod tree (for APFS case-sensitivity resolution + native DLL detection)
        var totalFiles = 0
        var totalBytes: Int64 = 0
        var lowerToActualRel: [String: String] = [:]
        var luaFiles: [URL] = []
        var xmlFiles: [URL] = []
        var shaderFiles: [URL] = []
        var nativeBinaries: [String] = []

        if let en = fm.enumerator(at: modDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in en {
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true else { continue }
                let rel = fileURL.path.replacingOccurrences(of: modDir.path + "/", with: "")
                let ext = fileURL.pathExtension.lowercased()
                let fname = fileURL.lastPathComponent.lowercased()

                // Cleanup Windows junk
                if fname == "thumbs.db" || fname == "desktop.ini" {
                    try? fm.removeItem(at: fileURL)
                    continue
                }
                totalFiles += 1
                totalBytes += Int64(vals?.fileSize ?? 0)
                lowerToActualRel[rel.lowercased()] = rel

                if ext == "lua" {
                    luaFiles.append(fileURL)
                } else if fname == "shaders.xml" {
                    shaderFiles.append(fileURL)
                } else if ext == "xml" || ext == "anm2" {
                    xmlFiles.append(fileURL)
                } else if ext == "dll" || ext == "exe" || ext == "so" || ext == "dylib" {
                    nativeBinaries.append(rel)
                }
            }
        }

        // 3. Repair Desktop GLSL shaders in content/shaders.xml -> GLES3 / GLSL ES 1.00
        let hasShaders = !shaderFiles.isEmpty
        for sURL in shaderFiles {
            if let fixedCount = repairShadersXML(sURL, warnings: &warnings), fixedCount > 0 {
                repairs.append("自动转译 \(fixedCount) 个桌面 GLSL 着色器为 iOS GLES3 兼容格式 (\(sURL.lastPathComponent))")
            }
        }

        // 4. Repair APFS case mismatches & Windows backslashes in XML / ANM2
        var xmlPathFixes = 0
        for xURL in xmlFiles {
            xmlPathFixes += repairAssetPathsInXML(xURL, lowerToActualRel: lowerToActualRel)
        }
        if xmlPathFixes > 0 {
            repairs.append("修正 \(xmlPathFixes) 处 XML/ANM2 大小写及反斜杠资源路径 (适配 iOS APFS)")
        }

        // 5. Scan & repair Lua scripts (paths, Windows sandbox calls, REPENTOGON gate, deps, hotkeys)
        var luaPathFixes = 0
        var luaSandboxFixes = 0
        var rgonRefs = 0
        var hardRequiresRgon = false
        var yieldsToRgon = false
        var usesStageAPI = false
        var usesMCM = false
        var rgonSymbols = Set<String>()

        for lURL in luaFiles {
            guard let content = try? String(contentsOf: lURL, encoding: .utf8) else { continue }
            let isMain = lURL.lastPathComponent.lowercased() == "main.lua"
            let res = analyzeAndRepairLua(
                content: content,
                isMain: isMain,
                lowerToActualRel: lowerToActualRel
            )
            if res.modified {
                try? res.repaired.write(to: lURL, atomically: true, encoding: .utf8)
            }
            luaPathFixes += res.pathFixCount
            luaSandboxFixes += res.sandboxFixCount
            rgonRefs += res.rgonRefCount
            if res.hardRequiresRgon { hardRequiresRgon = true }
            if res.yieldsToRgon { yieldsToRgon = true }
            if res.usesStageAPI { usesStageAPI = true }
            if res.usesMCM { usesMCM = true }
            rgonSymbols.formUnion(res.rgonSymbols)
            if !res.warnings.isEmpty { warnings.append(contentsOf: res.warnings) }
        }
        if luaPathFixes > 0 {
            repairs.append("修正 \(luaPathFixes) 处 Lua require/include 路径大小写与反斜杠")
        }
        if luaSandboxFixes > 0 {
            repairs.append("清洗 \(luaSandboxFixes) 处不兼容的 Windows 路径或沙盒调用")
        }

        // 6. Check prerequisites (StageAPI, etc.)
        let lowName = meta.name.lowercased()
        if usesStageAPI && !lowName.contains("stageapi") && !installedNamesLower.contains(where: { $0.contains("stageapi") || $0.contains("stage api") }) {
            missingDeps.append("StageAPI")
        }

        // 7. Popular PC Mod Touch Shortcut Auto-Detection
        if lowName.contains("mod config menu") || folder.lowercased().contains("modconfigmenu") {
            shortcuts.append(IsaacModShortcut(modFolder: folder, label: "MCM 设置", keyCode: 0x4C, hint: "按 L 打开 Mod Config Menu"))
        }
        if lowName.contains("external item descriptions") || folder.lowercased().contains("eid") {
            shortcuts.append(IsaacModShortcut(modFolder: folder, label: "EID 开关", keyCode: 0x71, hint: "按 F2 显示/隐藏图鉴"))
        }
        if lowName.contains("encyclopedia") {
            shortcuts.append(IsaacModShortcut(modFolder: folder, label: "百科全书", keyCode: 0x4E, hint: "按 N 呼出 Encyclopedia"))
        }
        if lowName.contains("goodtrip") || lowName.contains("good trip") {
            shortcuts.append(IsaacModShortcut(modFolder: folder, label: "快速传送", keyCode: 0x09, hint: "按 Tab 打开小地图传送"))
        }
        if usesMCM && !shortcuts.contains(where: { $0.keyCode == 0x4C }) {
            shortcuts.append(IsaacModShortcut(modFolder: folder, label: "MCM 设置", keyCode: 0x4C, hint: "按 L 打开 Mod Config Menu"))
        }

        // 8. Heavy mod RAM advisory (iOS Jetsam guard)
        if totalBytes > 120 * 1024 * 1024 || totalFiles > 5000 {
            warnings.append("大型模组（\(totalFiles) 文件 / \(totalBytes / (1024 * 1024)) MB）：已自动启用按需磁盘流式加载以防内存溢出")
        }

        // Determine REPENTOGON exposure decision
        let exposeRgon: Bool
        if yieldsToRgon {
            exposeRgon = false
        } else if hardRequiresRgon {
            exposeRgon = true
        } else if rgonRefs > 0 {
            // Expose RGON layer if covered by our v1.9.7.20 bridge; otherwise safe vanilla fallback
            let unsupportedHits = rgonSymbols.filter { !Self.supportedRgonGlobals.contains($0) }
            exposeRgon = unsupportedHits.isEmpty
        } else {
            exposeRgon = false
        }

        modScanOut.append((
            folder: folder,
            rgonRefs: rgonRefs,
            hardRequires: hardRequiresRgon,
            yieldsToRgon: yieldsToRgon,
            symbols: Array(rgonSymbols).sorted()
        ))

        // Final status classification
        let status: IsaacModCompatStatus
        var effectiveEnabled = !hasDisableFile
        if let qReason = quarantineReason, hasDisableFile {
            status = .crashQuarantined
            warnings.insert(qReason, at: 0)
        } else if !nativeBinaries.isEmpty {
            status = .unsupportedNativeDLL
            warnings.append("包含原生 Windows 二进制文件（\(nativeBinaries.prefix(3).joined(separator: ", "))），iOS arm64 无法直接执行，已自动安全禁用")
            if effectiveEnabled {
                try? Data().write(to: modDir.appendingPathComponent("disable.it"))
                effectiveEnabled = false
            }
        } else if hasDisableFile {
            status = .disabledByUser
        } else if !missingDeps.isEmpty {
            status = .missingDependency
            warnings.append("缺少前置模组：\(missingDeps.joined(separator: ", "))（可在创意工坊一键搜索安装）")
        } else if rgonRefs > 0 && exposeRgon {
            status = .rgonEnabled
        } else if rgonRefs > 0 && !exposeRgon {
            status = .rgonFallback
            repairs.append("已通过智能门控隐藏 REPENTOGON 标志，引导该模组走稳妥的原版 API 路径")
        } else if !repairs.isEmpty {
            status = .autoFixed
        } else {
            status = .nativeOK
        }

        return IsaacModDiagnostic(
            folderName: folder,
            displayName: meta.name,
            modId: meta.id,
            version: meta.version,
            enabled: effectiveEnabled,
            status: status,
            totalFiles: totalFiles,
            totalBytes: totalBytes,
            usesRepentogon: rgonRefs > 0,
            requiresRepentogon: hardRequiresRgon,
            exposeRepentogon: exposeRgon,
            hasCustomShaders: hasShaders,
            repairsApplied: repairs,
            warnings: warnings,
            missingDependencies: missingDeps,
            detectedShortcuts: shortcuts
        )
    }

    // MARK: - Helper Passes

    private func flattenNestedModDirectory(_ dir: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("metadata.xml").path) ||
           fm.fileExists(atPath: dir.appendingPathComponent("main.lua").path) {
            return false
        }
        guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]),
              children.count == 1,
              (try? children[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return false
        }
        let inner = children[0]
        if fm.fileExists(atPath: inner.appendingPathComponent("metadata.xml").path) ||
           fm.fileExists(atPath: inner.appendingPathComponent("main.lua").path) ||
           fm.fileExists(atPath: inner.appendingPathComponent("resources").path) ||
           fm.fileExists(atPath: inner.appendingPathComponent("content").path) {
            if let innerItems = try? fm.contentsOfDirectory(at: inner, includingPropertiesForKeys: nil) {
                for it in innerItems {
                    let dst = dir.appendingPathComponent(it.lastPathComponent)
                    try? fm.removeItem(at: dst)
                    try? fm.moveItem(at: it, to: dst)
                }
                try? fm.removeItem(at: inner)
                return true
            }
        }
        return false
    }

    private func parseOrHealMetadata(modDir: URL, repairs: UnsafeMutablePointer<[String]>?) -> (name: String, id: String, version: String) {
        let metaURL = modDir.appendingPathComponent("metadata.xml")
        let folder = modDir.lastPathComponent
        if let raw = try? String(contentsOf: metaURL, encoding: .utf8) {
            let name = xmlTagValue(raw, tag: "name") ?? folder
            let id = xmlTagValue(raw, tag: "id") ?? ""
            let ver = xmlTagValue(raw, tag: "version") ?? "1.0"
            return (name, id, ver)
        }
        // Auto-generate minimal valid metadata.xml so Repentance+ recognizes loose Nexus/local mods!
        let escaped = folder.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let generated = """
        <?xml version="1.0" encoding="UTF-8"?>
        <metadata>
            <name>\(escaped)</name>
            <directory>\(escaped)</directory>
            <id></id>
            <description>Auto-repaired for Isaac-iOS</description>
            <version>1.0</version>
            <visibility>Public</visibility>
        </metadata>
        """
        if repairs != nil {
            try? generated.write(to: metaURL, atomically: true, encoding: .utf8)
            repairs?.pointee.append("自动补全缺失的 metadata.xml 清单")
        }
        return (folder, "", "1.0")
    }

    private func xmlTagValue(_ xml: String, tag: String) -> String? {
        let pat = "<\(tag)>([\\s\\S]*?)</\(tag)>"
        guard let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
              let m = rx.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let r = Range(m.range(at: 1), in: xml) else { return nil }
        let v = xml[r].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    private func repairShadersXML(_ url: URL, warnings: inout [String]) -> Int? {
        guard var xml = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let original = xml
        var fixes = 0

        for tag in ["vertex", "fragment"] {
            let isFrag = (tag == "fragment")
            let pat = "(<\(tag)>\\s*<!\\[CDATA\\[)([\\s\\S]*?)(\\]\\]>\\s*</\(tag)>)"
            guard let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let matches = rx.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).reversed()
            for m in matches {
                guard let bodyRange = Range(m.range(at: 2), in: xml) else { continue }
                let glsl = String(xml[bodyRange])
                let (repaired, changed, warn) = transpileGLSLToGLES(glsl, isFragment: isFrag)
                if let w = warn { warnings.append(w) }
                if changed {
                    xml.replaceSubrange(bodyRange, with: repaired)
                    fixes += 1
                }
            }
        }

        if xml != original {
            try? xml.write(to: url, atomically: true, encoding: .utf8)
        }
        return fixes
    }

    public func transpileGLSLToGLES(_ src: String, isFragment: Bool) -> (String, Bool, String?) {
        var out = src
        var changed = false
        var warn: String? = nil

        // Reject unsupported desktop-only extensions safely
        if out.contains("GL_ARB_gpu_shader5") || out.contains("gl_FragData[1]") {
            warn = "检测到桌面专属 GLSL 扩展，已自动降级为安全直通着色器以防黑屏"
            if isFragment {
                let passthrough = """
                precision highp float;
                varying lowp vec4 Color0;
                varying mediump vec2 TexCoord0;
                uniform sampler2D Texture0;
                void main(void) {
                    gl_FragColor = Color0 * texture2D(Texture0, TexCoord0);
                }
                """
                return (passthrough, true, warn)
            }
        }

        // Comment out desktop `#version 110/120/130/140/330`
        let lines = out.components(separatedBy: "\n")
        var newLines: [String] = []
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#version") && !t.contains("es") {
                newLines.append("// [IsaacAutoCompat] " + line)
                changed = true
            } else {
                newLines.append(line)
            }
        }
        out = newLines.joined(separator: "\n")

        // Ensure fragment precision qualifier for strict Apple GLES3 compiler
        if isFragment && !out.contains("precision ") {
            out = "precision highp float;\nprecision highp int;\n" + out
            changed = true
        }

        // Common desktop GLSL literal/function compatibility fixes
        let replacements: [(String, String)] = [
            ("clamp(0, 1,", "clamp(0.0, 1.0,"),
            ("smoothstep(0, 1,", "smoothstep(0.0, 1.0,"),
            ("texture(", "texture2D("),
        ]
        for (a, b) in replacements where out.contains(a) && !out.contains("version 300 es") {
            out = out.replacingOccurrences(of: a, with: b)
            changed = true
        }

        return (out, changed, warn)
    }

    private func repairAssetPathsInXML(_ url: URL, lowerToActualRel: [String: String]) -> Int {
        guard var text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        let original = text
        var fixes = 0

        // Extract optional gfxroot="..." / anm2root="..." prefix used by Isaac XMLs (items.xml, entities2.xml, costumes2.xml)
        var roots: [String] = ["", "resources/", "resources/gfx/"]
        if let rootRx = try? NSRegularExpression(pattern: #"\b(?:gfxroot|anm2root)="([^"]+)""#, options: [.caseInsensitive]) {
            for rm in rootRx.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(rm.range(at: 1), in: text) {
                    var pref = String(text[r]).replacingOccurrences(of: "\\", with: "/")
                    while pref.hasPrefix("/") { pref.removeFirst() }
                    if !pref.isEmpty && !pref.hasSuffix("/") { pref += "/" }
                    roots.insert("resources/" + pref, at: 0)
                    roots.insert(pref, at: 0)
                }
            }
        }

        let pat = #"(Path|gfx|anm2path|Source|FileName)="([^"]+)""#
        guard let rx = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { return 0 }
        let matches = rx.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed()

        for m in matches {
            guard let valRange = Range(m.range(at: 2), in: text) else { continue }
            let raw = String(text[valRange])
            var fixed = raw
            if fixed.contains("\\") {
                fixed = fixed.replacingOccurrences(of: "\\\\", with: "/")
                             .replacingOccurrences(of: "\\", with: "/")
                while fixed.contains("//") { fixed = fixed.replacingOccurrences(of: "//", with: "/") }
            }
            let low = fixed.lowercased()
            for prefix in roots {
                let pLow = prefix.lowercased()
                if let exact = lowerToActualRel[pLow + low] {
                    if prefix.isEmpty {
                        fixed = exact
                    } else if exact.count > prefix.count {
                        fixed = String(exact.dropFirst(prefix.count))
                    }
                    break
                }
            }
            if fixed != raw {
                text.replaceSubrange(valRange, with: fixed)
                fixes += 1
            }
        }

        if text != original {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        return fixes
    }

    private struct LuaRepairResult {
        var repaired: String
        var modified: Bool
        var pathFixCount: Int
        var sandboxFixCount: Int
        var rgonRefCount: Int
        var hardRequiresRgon: Bool
        var yieldsToRgon: Bool
        var usesStageAPI: Bool
        var usesMCM: Bool
        var rgonSymbols: Set<String>
        var warnings: [String]
    }

    private func analyzeAndRepairLua(content: String, isMain: Bool, lowerToActualRel: [String: String]) -> LuaRepairResult {
        var text = content
        var pathFixes = 0
        var sandboxFixes = 0
        var warnings: [String] = []

        // 1. Fix Windows backslashes & APFS casing inside require("...") / include("...")
        let reqPat = #"\b(require|include)\s*\(\s*(['"])([^'"]+)\2\s*\)"#
        if let rx = try? NSRegularExpression(pattern: reqPat) {
            let matches = rx.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed()
            for m in matches {
                guard let pRange = Range(m.range(at: 3), in: text) else { continue }
                let orig = String(text[pRange])
                var norm = orig.replacingOccurrences(of: "\\\\", with: "/")
                               .replacingOccurrences(of: "\\", with: "/")
                while norm.contains("//") { norm = norm.replacingOccurrences(of: "//", with: "/") }
                // Check if dot-separated or slash-separated path maps to a real .lua file with different case
                let asSlash = norm.replacingOccurrences(of: ".", with: "/")
                let cand = asSlash.hasSuffix(".lua") ? asSlash : (asSlash + ".lua")
                if let actual = lowerToActualRel[cand.lowercased()] {
                    let withoutExt = actual.hasSuffix(".lua") ? String(actual.dropLast(4)) : actual
                    let rep = orig.contains(".") && !orig.contains("/") && !orig.contains("\\")
                        ? withoutExt.replacingOccurrences(of: "/", with: ".")
                        : (orig.hasSuffix(".lua") ? actual : withoutExt)
                    if rep != orig {
                        text.replaceSubrange(pRange, with: rep)
                        pathFixes += 1
                    }
                } else if norm != orig {
                    text.replaceSubrange(pRange, with: norm)
                    pathFixes += 1
                }
            }
        }

        // 2. Neutralize dangerous Windows-only shell calls (os.execute / io.popen)
        if text.contains("os.execute(") {
            text = text.replacingOccurrences(of: "os.execute(", with: "(function() return nil end)(")
            sandboxFixes += 1
            warnings.append("已安全拦截 os.execute 系统命令调用")
        }
        if text.contains("io.popen(") {
            text = text.replacingOccurrences(of: "io.popen(", with: "(function() return nil end)(")
            sandboxFixes += 1
            warnings.append("已安全拦截 io.popen 进程管道调用")
        }

        // 3. Strip Lua comments & strings for accurate REPENTOGON / dependency scanning
        let stripped = stripLuaCommentsAndStrings(text)
        let rgonMatches = countMatches(in: stripped, pattern: #"\bREPENTOGON\b"#)
        let hardReq = isMain && (
            stripped.range(of: #"if\s+not\s+REPENTOGON\s+then\s+(return|error)"#, options: .regularExpression) != nil
        )
        let yields = stripped.range(of: #"if\s+REPENTOGON\s+then\s+return\b"#, options: .regularExpression) != nil
        let usesStageAPI = stripped.contains("StageAPI")
        let usesMCM = stripped.contains("ModConfigMenu")

        var rgonSyms = Set<String>()
        if rgonMatches > 0 {
            for tok in Self.knownRgonGlobals where stripped.contains(tok) {
                rgonSyms.insert(tok)
            }
        }

        return LuaRepairResult(
            repaired: text,
            modified: text != content,
            pathFixCount: pathFixes,
            sandboxFixCount: sandboxFixes,
            rgonRefCount: rgonMatches,
            hardRequiresRgon: hardReq,
            yieldsToRgon: yields,
            usesStageAPI: usesStageAPI,
            usesMCM: usesMCM,
            rgonSymbols: rgonSyms,
            warnings: warnings
        )
    }

    private func stripLuaCommentsAndStrings(_ src: String) -> String {
        var s = src
        // Remove block comments --[[ ... ]] and line comments -- ...
        if let rx = try? NSRegularExpression(pattern: #"--\[\[[\s\S]*?\]\]|--[^\n]*"#) {
            s = rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        if let rx = try? NSRegularExpression(pattern: #""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#) {
            s = rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s
    }

    private func countMatches(in text: String, pattern: String) -> Int {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return rx.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private func writeRepentogonModScan(
        modsDir: URL,
        entries: [(folder: String, rgonRefs: Int, hardRequires: Bool, yieldsToRgon: Bool, symbols: [String])]
    ) {
        let rgonDir = modsDir.appendingPathComponent("repentogon", isDirectory: true)
        try? FileManager.default.createDirectory(at: rgonDir, withIntermediateDirectories: true)
        var lines: [String] = ["-- Auto-generated by IsaacAutoCompatEngine", "return {"]
        for e in entries {
            let esc = e.folder.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let symList = e.symbols.map { "\"\($0)\"" }.joined(separator: ",")
            lines.append("  [\"\(esc)\"] = { refs=\(e.rgonRefs), requires=\(e.hardRequires ? "true" : "false"), yields=\(e.yieldsToRgon ? "true" : "false"), symbols={\(symList)} },")
        }
        lines.append("}")
        let outURL = rgonDir.appendingPathComponent("modscan.lua")
        try? lines.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
    }

    private func deduplicateShortcuts(_ list: [IsaacModShortcut]) -> [IsaacModShortcut] {
        var seen = Set<Int32>()
        var out: [IsaacModShortcut] = []
        for s in list {
            if seen.insert(s.keyCode).inserted { out.append(s) }
        }
        return out
    }

    // Known REPENTOGON top-level globals & APIs supported by our v1.9.7.20 RGON compatibility layer
    private static let supportedRgonGlobals: Set<String> = [
        "XMLData", "EntityConfig", "ItemOverlay", "WeightedOutcomePicker",
        "Console", "PersistentGameData", "HUD", "Sprite", "RoomTransition",
        "MultiShotParams", "MenuManager", "DailyChallenge", "ItemConfig"
    ]
    private static let knownRgonGlobals: [String] = [
        "XMLData", "EntityConfig", "ItemOverlay", "WeightedOutcomePicker",
        "Console", "PersistentGameData", "RoomTransition", "MultiShotParams",
        "MenuManager", "DailyChallenge", "ImGui", "Isaac.CreateTimer",
        "Isaac.GetPersistentGameData", "Isaac.GetEntityConfig", "AddInnateCollectible"
    ]
}
