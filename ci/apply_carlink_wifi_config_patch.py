from pathlib import Path

def replace_once(path, old, new):
    p = Path(path); s = p.read_text()
    if new in s: return
    if old not in s: raise SystemExit(f"anchor not found in {path}: {old[:120]}")
    p.write_text(s.replace(old, new, 1))

replace_once("Sources/TDSCarKitCore/AccessoryMessages.swift",
    "    public static func startSession(",
    '''    public static func wifiConfiguration(wifi: WiFi) -> IAP2Message {
        IAP2Message(id: 0x5703, parameters: [
            string(1, wifi.ssid), string(2, wifi.password),
            IAP2Parameter(id: 3, value: Data([wifi.password.isEmpty ? 0 : 2])),
            IAP2Parameter(id: 4, value: Data([wifi.channel]))
        ])
    }
    public static func startSession(''')

replace_once("App/SameDeviceProbe.swift",
    "    private var wirelessPublicKey: String?\n    var onLog: ((String) -> Void)?",
    "    private var wirelessPublicKey: String?\n    private var wifiConfigurationsSent = 0\n    var onLog: ((String) -> Void)?")

replace_once("App/SameDeviceProbe.swift",
    "        identity = nil; configuration = nil; wirelessPublicKey = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0",
    "        identity = nil; configuration = nil; wirelessPublicKey = nil; wifiConfigurationsSent = 0; messageBytes = Data(); sequence = 0x10; acknowledgement = 0")

replace_once("App/SameDeviceProbe.swift",
    "        case 0x4300:",
    '''        case 0x4e0d:
            onLog?(CWL("iOS 已确认 Wi-Fi 配置通道（0x4E0D）"))
        case 0x4e0e, 0x5702:
            onLog?(CWL("iOS 正在请求配件 Wi-Fi 配置（0x{1}）", [String(format: "%04X", message.id)]))
            if authenticated, identified, wifiConfigurationsSent < 3, !configuration.ssid.isEmpty,
               let wifi = try? AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel) {
                wifiConfigurationsSent += 1
                try send(AccessoryMessages.wifiConfiguration(wifi: wifi))
                onLog?(CWL("已发送 Wi-Fi 配置（0x5703），第 {1} 次", [String(describing: wifiConfigurationsSent)]))
            }
        case 0x4300:''')
print("wifi config patch applied")
