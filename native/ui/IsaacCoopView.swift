import SwiftUI

// Native EOS Co-op Lobby & P2P Configuration UI (LAN Wi-Fi + Optional Relay Room Code).
// Replaces Windows-only OnlineFix.dll with real UDP LAN discovery (25091) + P2P (25092) + Relay!

public struct IsaacCoopView: View {
    @Environment(\.dismiss) private var dismiss

    @AppStorage("isaac.coop.nickname") private var nickname: String = UIDevice.current.name
    @AppStorage("isaac.coop.relayHost") private var relayHost: String = ""
    @AppStorage("isaac.coop.relayPort") private var relayPort: Int = 25093
    @AppStorage("isaac.coop.roomCode") private var roomCode: String = ""

    @State private var statusJSON: [String: Any] = [:]
    @State private var savedBanner: String? = nil

    private let pollTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    public var body: some View {
        NavigationView {
            Form {
                Section(header: Text("联机引擎状态（原生 EOS 兼容层）")) {
                    HStack {
                        Text("本地节点 ID")
                        Spacer()
                        Text((statusJSON["localUserId"] as? String) ?? "启动游戏中…")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("局域网发现 (UDP 25091)")
                        Spacer()
                        Text("发现 \(statusJSON["discoveredLobbies"] as? Int ?? 0) 个房间")
                            .foregroundColor(.green)
                    }
                    HStack {
                        Text("当前房间")
                        Spacer()
                        Text((statusJSON["activeLobby"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "未加入（可在游戏内联机菜单创建/搜索）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("收发 P2P 数据包")
                        Spacer()
                        let tx = statusJSON["packetsSent"] as? Int ?? 0
                        let rx = statusJSON["packetsRecv"] as? Int ?? 0
                        Text("发 \(tx) / 收 \(rx)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("玩家与房间设置"), footer: Text("同一 Wi-Fi / 热点下无需填写中继服务器，直接在游戏内点「Online」即可自动发现彼此。跨公网联机时，填写你部署的 coop_relay_server.mjs 地址与相同 6 位房间码即可穿透 NAT。")) {
                    HStack {
                        Text("玩家昵称")
                        TextField("输入昵称", text: $nickname)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("中继服务器 (可选)")
                        TextField("留空=纯局域网广播", text: $relayHost)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                    HStack {
                        Text("中继端口")
                        TextField("25093", value: $relayPort, format: .number)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                    HStack {
                        Text("公网房间码 (可选)")
                        TextField("如 ISAAC1", text: $roomCode)
                            .multilineTextAlignment(.trailing)
                            .autocapitalization(.allCharacters)
                            .disableAutocorrection(true)
                    }

                    Button {
                        applyConfig()
                    } label: {
                        HStack {
                            Spacer()
                            Label("应用联机配置", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                            Spacer()
                        }
                    }

                    if let msg = savedBanner {
                        Text(msg)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                }

                Section(header: Text("关于 PC 端《联机补丁》与跨平台说明")) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• 原 PC 联机补丁（OnlineFix.dll）依赖 Windows 32 位 Steam 客户端劫持 AppID 480，无法在无 JIT 的 iOS 原生 ARM64 运行。")
                        Text("• 本移植版内置完整 107 接口原生 EOS 联机层（host_eos_coop.c），支持 iOS ↔ iOS 局域网零延迟联机、中继公网联机。")
                        Text("• 如需 iOS ↔ PC 联机，可将随项目附带的 companion PC 版 EOSSDK-Win32-Shipping.dll 放入 PC 游戏目录即可互通！")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
            }
            .navigationTitle("原生 Repentance+ 联机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear {
            applyConfig(silent: true)
            refreshStatus()
        }
        .onReceive(pollTimer) { _ in refreshStatus() }
    }

    private func applyConfig(silent: Bool = false) {
        let port = UInt16(max(1, min(65535, relayPort)))
        isaac_bridge_coop_configure(nickname, relayHost, port, roomCode)
        if !silent {
            savedBanner = relayHost.isEmpty
                ? "已切换到局域网自动发现模式 (UDP 25091/25092)"
                : "已配置中继联机 \(relayHost):\(port) 房间 \(roomCode)"
        }
        refreshStatus()
    }

    private func refreshStatus() {
        var buf = [CChar](repeating: 0, count: 1024)
        let n = isaac_bridge_coop_status_json(&buf, Int32(buf.count))
        if n > 0 {
            let str = String(cString: buf)
            if let data = str.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                statusJSON = obj
            }
        }
    }
}
