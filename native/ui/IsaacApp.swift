import SwiftUI
import UIKit
import QuartzCore

// Native CAEAGLLayer surface backing OpenGL ES 3.0 rendering on iOS.
final class IsaacGLView: UIView {
    override class var layerClass: AnyClass { CAEAGLLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isOpaque = true
        contentScaleFactor = UIScreen.main.scale
        if let glLayer = layer as? CAEAGLLayer {
            glLayer.isOpaque = true
            glLayer.contentsScale = UIScreen.main.scale
            glLayer.drawableProperties = [
                kEAGLDrawablePropertyRetainedBacking: false,
                kEAGLDrawablePropertyColorFormat: kEAGLColorFormatRGBA8,
            ]
            isaac_bridge_attach_gl_layer(Unmanaged.passUnretained(glLayer).toOpaque())
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let glLayer = layer as? CAEAGLLayer {
            glLayer.contentsScale = UIScreen.main.scale
        }
        isaac_bridge_mark_surface_dirty()
    }
}

struct IsaacGLSurfaceView: UIViewRepresentable {
    func makeUIView(context: Context) -> IsaacGLView {
        IsaacGLView(frame: UIScreen.main.bounds)
    }

    func updateUIView(_ uiView: IsaacGLView, context: Context) {
        isaac_bridge_mark_surface_dirty()
    }
}

@main
struct IsaacIOSApp: App {
    @StateObject private var model = IsaacAppViewModel()

    var body: some Scene {
        WindowGroup {
            IsaacRootView(model: model)
                .preferredColorScheme(.dark)
                .statusBar(hidden: true)
        }
    }
}

@MainActor
final class IsaacAppViewModel: ObservableObject {
    @Published var compatReport: IsaacCompatReport = IsaacCompatReport(
        generatedAt: 0, mods: [], activeShortcuts: [], lastCrashCulprit: nil, lastCrashReason: nil
    )
    @Published var bootError: String? = nil
    @Published var engineStarted: Bool = false
    @Published var bootHealthyMarked: Bool = false
    @Published var targetFPS: Int = 60

    let documentsURL: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!

    func bootstrapAndLaunch() {
        guard !engineStarted else { return }
        engineStarted = true

        // 1. Seed bundled REPENTOGON v1.9.7.20 Lua compatibility layer into Documents/Isaac/mods/repentogon/ if present
        syncBundledRepentogonIfNeeded()

        // 2. Run IsaacAutoCompat 8-pass pre-boot scan/repair + Crash Sentinel inspection
        compatReport = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: true)

        // 3. Configure physical Bluetooth/MFi controller monitoring & saved EOS Co-op profile
        isaac_bridge_start_controller_monitor()
        let nick = UserDefaults.standard.string(forKey: "isaac.coop.nickname") ?? UIDevice.current.name
        let relayHost = UserDefaults.standard.string(forKey: "isaac.coop.relayHost") ?? ""
        let relayPort = UInt16(max(1, min(65535, UserDefaults.standard.integer(forKey: "isaac.coop.relayPort") == 0 ? 25093 : UserDefaults.standard.integer(forKey: "isaac.coop.relayPort"))))
        let roomCode = UserDefaults.standard.string(forKey: "isaac.coop.roomCode") ?? ""
        isaac_bridge_coop_configure(nick, relayHost, relayPort, roomCode)

        // 4. Locate bundled or Documents-placed game payload (isaac.segs.bin + resources/ + Frameworks/libisaac_lifted.dylib)
        let bundleURL = Bundle.main.bundleURL
        let docsIsaac = IsaacAutoCompatEngine.shared.isaacRootURL(documentsURL: documentsURL)
        let segsCandidates = [
            bundleURL.appendingPathComponent("isaac.segs.bin"),
            docsIsaac.appendingPathComponent("isaac.segs.bin"),
        ]
        guard let segsURL = segsCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            bootError = "未找到本地打包的 isaac.segs.bin 与游戏资源包。请在电脑上运行 scripts/package_local_ipa.ps1 将你本地的《以撒的结合 Repentance+ v1.9.7.20》资源注入此壳包后重签安装。"
            IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
            return
        }

        let gameDir = FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("resources").path)
            ? bundleURL.path
            : docsIsaac.path

        var errBuf = [CChar](repeating: 0, count: 512)
        if !isaac_bridge_load_lifted_dylib(nil, &errBuf, Int32(errBuf.count)) {
            let docsDylib = docsIsaac.appendingPathComponent("libisaac_lifted.dylib").path
            if !FileManager.default.fileExists(atPath: docsDylib) ||
               !isaac_bridge_load_lifted_dylib(docsDylib, &errBuf, Int32(errBuf.count)) {
                bootError = "无法加载原生 ARM64 静态重编译模块 libisaac_lifted.dylib：\(String(cString: errBuf))"
                IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
                return
            }
        }

        if !isaac_bridge_start_engine(segsURL.path, gameDir, docsIsaac.path, &errBuf, Int32(errBuf.count)) {
            bootError = "引擎启动失败：\(String(cString: errBuf))"
            IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
            return
        }

        // 5. Clear Crash Sentinel once the engine presents its first stable frames
        Task {
            for _ in 0..<240 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if isaac_bridge_frame_count() >= 5 {
                    IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
                    bootHealthyMarked = true
                    break
                }
            }
        }
    }

    private func syncBundledRepentogonIfNeeded() {
        let fm = FileManager.default
        guard let bundledRgon = Bundle.main.url(forResource: "rgon_mod", withExtension: nil) else { return }
        let dstRgon = IsaacAutoCompatEngine.shared.modsDirURL(documentsURL: documentsURL)
            .appendingPathComponent("repentogon", isDirectory: true)
        try? fm.createDirectory(at: dstRgon, withIntermediateDirectories: true)
        if let items = try? fm.contentsOfDirectory(at: bundledRgon, includingPropertiesForKeys: nil) {
            for src in items {
                let dst = dstRgon.appendingPathComponent(src.lastPathComponent)
                // Always refresh core scripts while preserving user-generated modscan.lua
                if src.lastPathComponent == "modscan.lua" && fm.fileExists(atPath: dst.path) { continue }
                try? fm.removeItem(at: dst)
                try? fm.copyItem(at: src, to: dst)
            }
        }
    }
}

struct IsaacRootView: View {
    @ObservedObject var model: IsaacAppViewModel

    @State private var editLayout = false
    @State private var showingMods = false
    @State private var showingWorkshop = false
    @State private var showingCoop = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            IsaacGLSurfaceView()
                .ignoresSafeArea()

            if let err = model.bootError {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.orange)
                    Text("The Binding of Isaac: Repentance+ iOS")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                    Text(err)
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.88))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    HStack(spacing: 12) {
                        Button("Mod 适配管理") { showingMods = true }
                            .buttonStyle(.borderedProminent)
                        Button("工坊 / N 网") { showingWorkshop = true }
                            .buttonStyle(.bordered)
                        Button("联机设置") { showingCoop = true }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(24)
                .background(Color.black.opacity(0.82))
                .cornerRadius(16)
                .padding(20)
            } else {
                IsaacTouchOverlayView(
                    modShortcuts: model.compatReport.activeShortcuts,
                    editMode: $editLayout,
                    onOpenMods: { showingMods = true },
                    onOpenWorkshop: { showingWorkshop = true },
                    onOpenCoop: { showingCoop = true },
                    targetFPS: $model.targetFPS
                )
            }
        }
        .onAppear {
            model.bootstrapAndLaunch()
        }
        .sheet(isPresented: $showingMods) {
            IsaacModManagerView(report: $model.compatReport, documentsURL: model.documentsURL)
        }
        .sheet(isPresented: $showingWorkshop) {
            IsaacWorkshopView(report: $model.compatReport, documentsURL: model.documentsURL)
        }
        .sheet(isPresented: $showingCoop) {
            IsaacCoopView()
        }
    }
}
