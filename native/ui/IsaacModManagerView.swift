import SwiftUI
import UniformTypeIdentifiers

// iOS Mod Manager + One-Tap IsaacAutoCompat Repair UI + Local ZIP Import + Crash Quarantine Restore.

public struct IsaacModManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var report: IsaacCompatReport
    let documentsURL: URL

    @State private var scanning = false
    @State private var showingImporter = false
    @State private var importMessage: String? = nil
    @State private var expandedFolder: String? = nil

    public var body: some View {
        NavigationView {
            List {
                // Summary Banner + One-Tap iOS Auto-Repair
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("IsaacAutoCompat · iOS Mod 适配修复引擎")
                                    .font(.headline)
                                Text("已安装 \(report.mods.count) 个 Mod · 启用 \(report.enabledCount) · 已自动修复 \(report.autoFixedCount)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if report.quarantinedCount > 0 {
                                Label("\(report.quarantinedCount) 隔离", systemImage: "shield.lefthalf.filled")
                                    .font(.caption.bold())
                                    .foregroundColor(.red)
                            }
                        }

                        if let culprit = report.lastCrashCulprit {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("崩溃哨兵已自动隔离：\(culprit)")
                                        .font(.caption.bold())
                                        .foregroundColor(.orange)
                                    if let reason = report.lastCrashReason {
                                        Text(reason)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                            .padding(8)
                            .background(Color.orange.opacity(0.12))
                            .cornerRadius(8)
                        }

                        HStack(spacing: 10) {
                            Button {
                                runFullAutoRepair()
                            } label: {
                                HStack {
                                    if scanning { ProgressView().scaleEffect(0.8) }
                                    else { Image(systemName: "wand.and.stars") }
                                    Text(scanning ? "扫描修复中…" : "一键扫描并修复 iOS 适配")
                                        .font(.subheadline.bold())
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(scanning)

                            Button {
                                showingImporter = true
                            } label: {
                                Label("导入 ZIP", systemImage: "doc.zipper")
                                    .font(.subheadline.bold())
                            }
                            .buttonStyle(.bordered)
                        }

                        if let msg = importMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundColor(.green)
                        }
                    }
                    .padding(.vertical, 4)
                }

                // LiveContainer / LCModHub Integration Status
                Section(header: Text("运行环境与 REPENTOGON 兼容层")) {
                    let lc = IsaacLCModHubBridge.shared.probeEnvironment(documentsURL: documentsURL)
                    HStack {
                        Text("LiveContainer / LCModHub")
                        Spacer()
                        Text(lc.lcModHubDetected ? "已联动 (\(lc.lcModHubVersion ?? "已发现配置"))" : (lc.isLiveContainer ? "LiveContainer 运行中" : "独立沙盒"))
                            .font(.caption)
                            .foregroundColor(lc.lcModHubDetected ? .green : .secondary)
                    }
                    HStack {
                        Text("REPENTOGON (v1.9.7.20 重定位兼容层)")
                        Spacer()
                        Text("133+ 钩子 + 智能 modscan 门控")
                            .font(.caption)
                            .foregroundColor(.cyan)
                    }
                    if !report.activeShortcuts.isEmpty {
                        HStack {
                            Text("已自动映射 PC Mod 快捷键")
                            Spacer()
                            Text(report.activeShortcuts.map { $0.label }.joined(separator: " · "))
                                .font(.caption.bold())
                                .foregroundColor(.yellow)
                        }
                    }
                }

                // Mod List
                Section(header: Text("已安装 Mod 列表 (\(report.mods.count)) — 重启游戏生效")) {
                    if report.mods.isEmpty {
                        VStack(alignment: .center, spacing: 8) {
                            Image(systemName: "shippingbox")
                                .font(.largeTitle)
                                .foregroundColor(.secondary)
                            Text("暂未安装任何 Mod")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Text("可点击顶部「工坊/N网」直接下载 Steam 创意工坊或 Nexus Mods，或点击上方「导入 ZIP」导入本地 Mod 压缩包。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    } else {
                        ForEach(report.mods) { mod in
                            modRow(mod)
                        }
                        .onDelete(perform: deleteMods)
                    }
                }
            }
            .navigationTitle("Mod 管理与 iOS 修复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [UTType.zip, UTType.archive],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
        }
    }

    private func modRow(_ mod: IsaacModDiagnostic) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(mod.displayName)
                            .font(.subheadline.bold())
                            .lineLimit(1)
                        badgeView(for: mod.status)
                    }
                    Text("\(mod.folderName) · \(mod.totalFiles) 文件 · \(ByteCountFormatter.string(fromByteCount: mod.totalBytes, countStyle: .file))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { mod.enabled },
                    set: { newVal in
                        IsaacAutoCompatEngine.shared.setModEnabled(documentsURL: documentsURL, folder: mod.folderName, enabled: newVal)
                        report = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: false)
                    }
                ))
                .labelsHidden()
                .disabled(mod.status == .unsupportedNativeDLL)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                expandedFolder = (expandedFolder == mod.folderName) ? nil : mod.folderName
            }

            if !mod.repairsApplied.isEmpty {
                Text("✓ 已修复：\(mod.repairsApplied.joined(separator: "；"))")
                    .font(.caption2)
                    .foregroundColor(.green)
            }
            if !mod.missingDependencies.isEmpty {
                Text("⚠ 建议安装前置：\(mod.missingDependencies.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
            if expandedFolder == mod.folderName {
                if !mod.warnings.isEmpty {
                    ForEach(mod.warnings, id: \.self) { w in
                        Text("• \(w)")
                            .font(.caption2)
                            .foregroundColor(.orange)
                    }
                }
                if mod.status == .crashQuarantined {
                    Button("解除崩溃隔离并重新启用") {
                        IsaacAutoCompatEngine.shared.clearQuarantine(documentsURL: documentsURL, folder: mod.folderName)
                        report = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: false)
                    }
                    .font(.caption.bold())
                    .foregroundColor(.orange)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func badgeView(for status: IsaacModCompatStatus) -> some View {
        let color: Color = {
            switch status {
            case .nativeOK:             return .green
            case .autoFixed:            return .teal
            case .rgonEnabled:          return .cyan
            case .rgonFallback:         return .blue
            case .missingDependency:    return .orange
            case .unsupportedNativeDLL: return .red
            case .crashQuarantined:     return .red
            case .disabledByUser:       return .gray
            }
        }()
        return Text(status.displayBadge)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16))
            .cornerRadius(5)
    }

    private func runFullAutoRepair() {
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let newReport = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: false)
            DispatchQueue.main.async {
                self.report = newReport
                self.scanning = false
                self.importMessage = "扫描完成：共检测 \(newReport.mods.count) 个 Mod，已自动完成 APFS 大小写/反斜杠/GLES3 着色器/RGON 门控修复。"
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            importMessage = "导入取消或失败：\(err.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let newReport = try IsaacWorkshopService.shared.installLocalArchive(archiveURL: url, documentsURL: documentsURL)
                self.report = newReport
                self.importMessage = "已成功导入并完成 iOS 自动适配修复：\(url.lastPathComponent)"
            } catch {
                self.importMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }

    private func deleteMods(at offsets: IndexSet) {
        let fm = FileManager.default
        let modsDir = IsaacAutoCompatEngine.shared.modsDirURL(documentsURL: documentsURL)
        for idx in offsets {
            let folder = report.mods[idx].folderName
            try? fm.removeItem(at: modsDir.appendingPathComponent(folder, isDirectory: true))
        }
        report = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: false)
    }
}
