import SwiftUI
import UIKit

// Native CAEAGLLayer surface backing OpenGL ES 3.0 rendering on iOS (lazy-loaded in ObjC++).
struct IsaacGLSurfaceView: UIViewRepresentable {
    func makeUIView(context: Context) -> IsaacGLHostView {
        IsaacGLHostView(frame: UIScreen.main.bounds)
    }

    func updateUIView(_ uiView: IsaacGLHostView, context: Context) {
        isaac_bridge_mark_surface_dirty()
    }
}

@objc(IsaacAppDelegate)
final class IsaacAppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    static var isEngineActive: Bool = false

    static func requestLandscapeIfNeeded() {
        isEngineActive = true
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            if #available(iOS 16.0, *) {
                ws.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
            }
            for win in ws.windows {
                win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                win.rootViewController?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            }
        }
        UIViewController.attemptRotationToDeviceOrientation()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        isaac_trace_write("STEP 3: didFinishLaunching")
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        isaac_trace_write("STEP 4: configurationForConnecting")
        let cfg = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        cfg.delegateClass = IsaacSceneDelegate.self
        return cfg
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return Self.isEngineActive ? .landscape : .allButUpsideDown
    }
}

final class IsaacHostViewController: UIViewController {
    private var hostingVC: UIViewController?

    override func viewDidLoad() {
        super.viewDidLoad()
        isaac_trace_write("STEP 6: rootVC_viewDidLoad")
        view.backgroundColor = .black

        // Pure UIKit fallback banner visible instantly even before SwiftUI renders
        let fallback = UILabel()
        fallback.text = "以撒的结合：忏悔+ iOS 启动中…"
        fallback.textColor = .white
        fallback.font = .boldSystemFont(ofSize: 16)
        fallback.textAlignment = .center
        fallback.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(fallback)
        NSLayoutConstraint.activate([
            fallback.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            fallback.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        let model = IsaacAppViewModel()
        let rootView = IsaacRootView(model: model)
            .preferredColorScheme(.dark)
            .statusBar(hidden: true)
        let host = UIHostingController(rootView: rootView)
        host.view.backgroundColor = .black
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
        self.hostingVC = host
        isaac_trace_write("STEP 7: swiftui_attached")
    }

    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        IsaacAppDelegate.isEngineActive ? .landscape : .allButUpsideDown
    }
}

@objc(IsaacSceneDelegate)
final class IsaacSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        isaac_trace_write("STEP 5: scene_willConnect")
        guard let windowScene = scene as? UIWindowScene else { return }
        let win = UIWindow(windowScene: windowScene)
        win.backgroundColor = .black
        win.rootViewController = IsaacHostViewController()
        win.makeKeyAndVisible()
        self.window = win
    }
}

@MainActor
final class IsaacAppViewModel: ObservableObject {
    @Published var compatReport: IsaacCompatReport = IsaacCompatReport(
        generatedAt: 0, mods: [], activeShortcuts: [], lastCrashCulprit: nil, lastCrashReason: nil
    )
    @Published var bootError: String? = nil
    @Published var lastCrashLog: String? = nil
    @Published var liveBootLog: String = ""
    @Published var bootStage: String = "就绪"
    @Published var engineStarted: Bool = false
    @Published var renderedFirstFrame: Bool = false
    @Published var bootHealthyMarked: Bool = false
    @Published var targetFPS: Int = 60
    @Published var hasSegsFile: Bool = false
    @Published var hasResourcesDir: Bool = false
    @Published var hasLiftedDylib: Bool = false
    @Published var gameLanguage: String = UserDefaults.standard.string(forKey: "isaac.game.language") ?? "auto" {
        didSet {
            UserDefaults.standard.set(gameLanguage, forKey: "isaac.game.language")
        }
    }

    let documentsURL: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Documents", isDirectory: true)

    private var preparedOnce = false

    func prepareLauncher() {
        guard !preparedOnce else { return }
        preparedOnce = true

        let docsIsaac = IsaacAutoCompatEngine.shared.isaacRootURL(documentsURL: documentsURL)
        try? FileManager.default.createDirectory(at: docsIsaac, withIntermediateDirectories: true)

        syncBundledRepentogonIfNeeded()
        compatReport = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL,
                                                                          writeBootSentinel: false,
                                                                          recoverPreviousCrash: true)

        // Read previous crash report BEFORE redirecting stderr for this run
        let prevCrash = readBridgeString { buf, cap in
            isaac_bridge_read_last_crash(buf, cap)
        }
        isaac_bridge_setup_logging(docsIsaac.path)
        if prevCrash.isEmpty {
            let crashAfterSetup = readBridgeString { buf, cap in
                isaac_bridge_read_last_crash(buf, cap)
            }
            if !crashAfterSetup.isEmpty { lastCrashLog = crashAfterSetup }
        } else {
            lastCrashLog = prevCrash
        }

        let bundleURL = Bundle.main.bundleURL
        let bundledGameData = bundleURL.appendingPathComponent("GameData", isDirectory: true)
        let fm = FileManager.default
        hasSegsFile = fm.fileExists(atPath: bundleURL.appendingPathComponent("isaac.segs.bin").path)
            || fm.fileExists(atPath: docsIsaac.appendingPathComponent("isaac.segs.bin").path)
        hasResourcesDir = fm.fileExists(atPath: bundledGameData.appendingPathComponent("resources").path)
            || fm.fileExists(atPath: docsIsaac.appendingPathComponent("resources").path)
        let fwDylib = Bundle.main.privateFrameworksURL?.appendingPathComponent("libisaac_lifted.dylib").path ?? ""
        hasLiftedDylib = (!fwDylib.isEmpty && fm.fileExists(atPath: fwDylib))
            || fm.fileExists(atPath: bundleURL.appendingPathComponent("Frameworks/libisaac_lifted.dylib").path)
            || fm.fileExists(atPath: docsIsaac.appendingPathComponent("libisaac_lifted.dylib").path)

        refreshLogs()
    }

    func launchGame() {
        guard !engineStarted else { return }
        bootError = nil
        engineStarted = true

        // Lock landscape BEFORE starting the GL thread so Isaac initializes its
        // viewport/FBO directly in landscape (WM_SIZE also handles any later resize).
        IsaacAppDelegate.requestLandscapeIfNeeded()

        Task { @MainActor in
            // Wait up to 400ms for iOS orientation geometry update so CAEAGLLayer is landscape
            for _ in 0..<16 {
                let sz = UIScreen.main.bounds.size
                if sz.width > sz.height { break }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            isaac_bridge_mark_surface_dirty()
            self.startEngineAfterOrientation()
        }
    }

    private func startEngineAfterOrientation() {
        // Re-run AutoCompat with boot sentinel armed so crash-quarantine protects startup
        compatReport = IsaacAutoCompatEngine.shared.prepareModsForBoot(documentsURL: documentsURL, writeBootSentinel: true)

        // Load Frameworks/libisaac_host.dylib FIRST (explicit dlopen with visible error reporting)
        var errBuf = [CChar](repeating: 0, count: 1024)
        if !isaac_bridge_load_host_dylib(&errBuf, Int32(errBuf.count)) {
            bootError = "无法加载运行时 libisaac_host.dylib：\n\(String(cString: errBuf))"
            engineStarted = false
            IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
            refreshLogs()
            return
        }

        // Configure physical Bluetooth/MFi controller monitoring & saved EOS Co-op profile
        isaac_bridge_start_controller_monitor()
        let nick = UserDefaults.standard.string(forKey: "isaac.coop.nickname") ?? UIDevice.current.name
        let relayHost = UserDefaults.standard.string(forKey: "isaac.coop.relayHost") ?? ""
        let savedPort = UserDefaults.standard.integer(forKey: "isaac.coop.relayPort")
        let relayPort = UInt16(max(1, min(65535, savedPort == 0 ? 25093 : savedPort)))
        let roomCode = UserDefaults.standard.string(forKey: "isaac.coop.roomCode") ?? ""
        isaac_bridge_coop_configure(nick, relayHost, relayPort, roomCode)

        let bundleURL = Bundle.main.bundleURL
        let docsIsaac = IsaacAutoCompatEngine.shared.isaacRootURL(documentsURL: documentsURL)
        let segsCandidates = [
            bundleURL.appendingPathComponent("isaac.segs.bin"),
            docsIsaac.appendingPathComponent("isaac.segs.bin"),
        ]
        guard let segsURL = segsCandidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            bootError = "未找到 isaac.segs.bin，请使用本地完整包或将 isaac.segs.bin 与 resources/ 放入 Files/Isaac/ 目录。"
            engineStarted = false
            IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
            return
        }

        // Apple iOS forbids a top-level .app/resources directory (CFBundle treats it as a
        // macOS/NeXT Resources bundle and fails before main()). Bundled PC resources live under
        // GameData/resources/ so CFBundle stays a clean flat iOS app bundle.
        let bundledGameData = bundleURL.appendingPathComponent("GameData", isDirectory: true)
        let gameDir = FileManager.default.fileExists(atPath: bundledGameData.appendingPathComponent("resources").path)
            ? bundledGameData.path
            : docsIsaac.path

        if !isaac_bridge_load_lifted_dylib(nil, &errBuf, Int32(errBuf.count)) {
            let docsDylib = docsIsaac.appendingPathComponent("libisaac_lifted.dylib").path
            if !FileManager.default.fileExists(atPath: docsDylib) ||
               !isaac_bridge_load_lifted_dylib(docsDylib, &errBuf, Int32(errBuf.count)) {
                bootError = "无法加载 libisaac_lifted.dylib：\n\(String(cString: errBuf))"
                engineStarted = false
                IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
                refreshLogs()
                return
            }
        }

        if !isaac_bridge_start_engine(segsURL.path, gameDir, docsIsaac.path, &errBuf, Int32(errBuf.count)) {
            bootError = "引擎启动失败：\n\(String(cString: errBuf))"
            engineStarted = false
            IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
            refreshLogs()
            return
        }

        // Poll live boot progress & clear Crash Sentinel once frames render
        Task {
            for _ in 0..<400 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                refreshLogs()
                let fc = isaac_bridge_frame_count()
                if fc >= 1 && !renderedFirstFrame {
                    renderedFirstFrame = true
                }
                if fc >= 5 && !bootHealthyMarked {
                    IsaacAutoCompatEngine.shared.markBootHealthy(documentsURL: documentsURL)
                    bootHealthyMarked = true
                    break
                }
                if !isaac_bridge_is_running() && fc == 0 {
                    bootError = "引擎在启动阶段退出（\(bootStage)）。请点击下方「查看诊断日志」复制日志反馈。"
                    engineStarted = false
                    break
                }
            }
        }
    }

    func refreshLogs() {
        bootStage = readBridgeString { buf, cap in isaac_bridge_get_boot_stage(buf, cap) }
        liveBootLog = readBridgeString(capacity: 16384) { buf, cap in isaac_bridge_read_boot_log(buf, cap) }
    }

    func clearCrashLog() {
        isaac_bridge_clear_last_crash()
        lastCrashLog = nil
    }

    private func readBridgeString(capacity: Int = 8192, _ fn: (UnsafeMutablePointer<CChar>, Int32) -> Int32) -> String {
        var buf = [CChar](repeating: 0, count: capacity)
        let n = fn(&buf, Int32(capacity))
        if n <= 0 { return "" }
        return String(cString: buf)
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
    @State private var showingLogs = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.engineStarted || model.renderedFirstFrame {
                IsaacGLSurfaceView()
                    .ignoresSafeArea()
            }

            if model.renderedFirstFrame {
                IsaacTouchOverlayView(
                    modShortcuts: model.compatReport.activeShortcuts,
                    editMode: $editLayout,
                    onOpenMods: { showingMods = true },
                    onOpenWorkshop: { showingWorkshop = true },
                    onOpenCoop: { showingCoop = true },
                    targetFPS: $model.targetFPS
                )
            } else {
                launcherOverlay
            }
        }
        .onAppear {
            model.prepareLauncher()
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
        .sheet(isPresented: $showingLogs) {
            diagnosticLogSheet
        }
    }

    private var launcherOverlay: some View {
        ScrollView {
            VStack(spacing: 14) {
                Text("以撒的结合：忏悔+ iOS 原生版")
                    .font(.title2.bold())
                    .foregroundColor(.white)
                Text("v1.9.7.20.J514 · ARM64 No-JIT · OpenGL ES 3.0")
                    .font(.caption.monospaced())
                    .foregroundColor(.white.opacity(0.7))

                HStack(spacing: 10) {
                    statusPill("镜像", ok: model.hasSegsFile)
                    statusPill("资源包", ok: model.hasResourcesDir)
                    statusPill("ARM64引擎", ok: model.hasLiftedDylib)
                    statusPill("Mod \(model.compatReport.mods.count)", ok: true)
                }

                if let crash = model.lastCrashLog, !crash.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("检测到上次运行异常日志", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption.bold())
                                .foregroundColor(.orange)
                            Spacer()
                            Button("复制") { UIPasteboard.general.string = crash }
                                .font(.caption.bold())
                            Button("清除") { model.clearCrashLog() }
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Text(String(crash.prefix(700)))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.22))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.5), lineWidth: 1))
                    .cornerRadius(10)
                }

                if let err = model.bootError {
                    Text(err)
                        .font(.footnote)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                        .padding(10)
                        .background(Color.white.opacity(0.08))
                        .cornerRadius(10)
                }

                if model.engineStarted {
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text(model.bootStage)
                            .font(.subheadline.bold())
                            .foregroundColor(.cyan)
                    }
                    .padding(.vertical, 8)
                } else {
                    Button {
                        model.launchGame()
                    } label: {
                        Label("启动《以撒的结合 忏悔+》", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: 320)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }

                HStack(spacing: 10) {
                    Text("游戏语言")
                        .font(.caption.bold())
                        .foregroundColor(.white.opacity(0.85))
                    Picker("游戏语言", selection: $model.gameLanguage) {
                        Text("自动").tag("auto")
                        Text("简体中文").tag("zh")
                        Text("English").tag("en")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)
                }

                HStack(spacing: 10) {
                    Button("Mod 适配管理") { showingMods = true }.buttonStyle(.bordered)
                    Button("工坊 / N 网") { showingWorkshop = true }.buttonStyle(.bordered)
                    Button("联机设置") { showingCoop = true }.buttonStyle(.bordered)
                    Button("查看诊断日志") {
                        model.refreshLogs()
                        showingLogs = true
                    }.buttonStyle(.bordered)
                }
                .font(.caption.bold())
            }
            .padding(20)
            .frame(maxWidth: 640)
            .background(Color.black.opacity(0.84))
            .cornerRadius(16)
            .padding(16)
        }
    }

    private func statusPill(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(ok ? Color.green : Color.red).frame(width: 7, height: 7)
            Text(title).font(.caption2.bold()).foregroundColor(.white)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.12))
        .clipShape(Capsule())
    }

    private var diagnosticLogSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let crash = model.lastCrashLog, !crash.isEmpty {
                        Text("=== 上次崩溃日志 (last_crash.txt) ===")
                            .font(.caption.bold()).foregroundColor(.orange)
                        Text(crash)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Text("=== 当前启动日志 (ios_boot.log) ===")
                        .font(.caption.bold()).foregroundColor(.cyan)
                    Text(model.liveBootLog.isEmpty ? "(暂无日志)" : model.liveBootLog)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("iOS 运行诊断日志")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("复制全部") {
                        let all = [model.lastCrashLog ?? "", model.liveBootLog].joined(separator: "\n\n")
                        UIPasteboard.general.string = all
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { showingLogs = false }
                }
            }
        }
    }
}
