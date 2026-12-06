# Isaac-iOS Companion Co-op Relay & PC Proxy

## 1. Wi-Fi 局域网直连（零配置）
两台安装本 IPA 的 iOS 设备连入同一 Wi-Fi 后，直接在游戏内打开 **Online / Co-op** 即可自动发现彼此的房间：
- 发现广播：UDP `25091` (`ISLB` 协议包)
- 帧同步 P2P：UDP `25092` (`ISP2` 协议包)

## 2. 跨网络 / 异地房间码联机（自建中继）
在任意带公网 IP 的服务器 / 云主机上运行零依赖 Node.js 中继脚本：
```bash
node tools/coop_relay_server.mjs 25093
```
然后在 iOS App 顶部的 **联机设置 (`CoopView`)** 中填写：
- 中继服务器 IP 与端口（默认 `25093`）
- 相同的房间码（如 `ISAAC01`，底层使用 `IRLY` 20 字节房间信封转发 `ISLB`/`ISP2`）

## 3. 协议兼容说明
`tools/pc_eos_proxy/eos_proxy.c` 提供了与 `runtime/host/src/host_eos_coop.c` 共享同一 UDP 线协议的 PC 端 32-bit 代理骨架，方便开发者进一步扩展 iOS ↔ PC 联机互通。
