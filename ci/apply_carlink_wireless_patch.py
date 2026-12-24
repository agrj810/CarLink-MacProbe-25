from pathlib import Path

def patch(path, replacements):
    p = Path(path)
    s = p.read_text()
    for old, new in replacements:
        if new in s:
            continue
        if old not in s:
            raise SystemExit(f"anchor not found in {path}:\n{old[:160]}")
        s = s.replace(old, new, 1)
    p.write_text(s)
    print("patched", path)

# 1. AccessoryMessages: wireless identification + 0x4301 wirelessPublicKey path
p = Path("Sources/TDSCarKitCore/AccessoryMessages.swift")
s = p.read_text()
if "wirelessPublicKey: String? = nil" not in s:
    start = s.index("    public static func identification(")
    new_tail = '''    public static func identification(name: String, deviceID: String, wireless: WiFi? = nil) throws -> IAP2Message {
        let mac = deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6 else { throw ProtocolError.malformed("accessory device ID") }
        let wirelessActive = !(wireless?.ssid.isEmpty ?? true)
        let id6 = wirelessActive ? Data([0x43, 0x01, 0x57, 0x03]) : Data([0x43, 0x01])
        let id7 = wirelessActive ? Data([0x43, 0x00, 0x4e, 0x0d, 0x4e, 0x0e, 0x57, 0x02]) : Data([0x43, 0x00])
        var fields = [string(0, name), string(1, "CP-Receiver-1"), string(2, "OEM"), string(3, "SN000001"),
            string(4, "1.0.0"), string(5, "1.0.0"),
            IAP2Parameter(id: 6, value: id6), IAP2Parameter(id: 7, value: id7),
            IAP2Parameter(id: 8, value: Data([0])), IAP2Parameter(id: 9, value: Data([0, 0])),
            string(12, "en"), string(13, "en")]
        if wirelessActive, let wireless {
            fields.append(try group(17, [IAP2Parameter(id: 0, value: Data([0, 0])), string(1, "Bluetooth"),
                IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data(mac)),
                string(4, "Bluetooth"), IAP2Parameter(id: 5, value: Data())]))
            fields.append(try group(24, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, wireless.ssid),
                IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data([0, 1])),
                IAP2Parameter(id: 4, value: Data()), IAP2Parameter(id: 5, value: Data())]))
        } else {
            fields.append(try group(16, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, "USBHost"),
                IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data([1])), IAP2Parameter(id: 4, value: Data())]))
        }
        return IAP2Message(id: 0x1d01, parameters: fields)
    }
    public static func startSession(address: String, port: UInt16, deviceID: String, wifi: WiFi? = nil,
                                    wirelessPublicKey: String? = nil) throws -> IAP2Message {
        // sendCarPlayStartSessionManual calls appendU32TLV for parameter 2.
        let portBytes = Data([0, 0, UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)])
        let key = wirelessPublicKey?.isEmpty == false ? wirelessPublicKey : nil
        var fields: [IAP2Parameter]
        if let key {
            guard let wifi, !wifi.ssid.isEmpty else { throw ProtocolError.malformed("wireless CarPlay endpoint") }
            fields = []
            fields.append(try group(1, [string(0, wifi.ssid), string(1, wifi.password),
                IAP2Parameter(id: 2, value: Data([wifi.channel])), string(3, address),
                IAP2Parameter(id: 4, value: Data([wifi.password.isEmpty ? 0 : 2]))]))
            fields += [IAP2Parameter(id: 2, value: portBytes), string(3, deviceID), string(4, key), string(5, "509.11")]
        } else {
            fields = [try group(0, [string(0, address)])]
            if let wifi {
                fields.append(try group(1, [string(0, wifi.ssid), string(1, wifi.password),
                    IAP2Parameter(id: 2, value: Data([wifi.channel])), string(3, address),
                    IAP2Parameter(id: 4, value: Data([wifi.password.isEmpty ? 0 : 2]))]))
            }
            fields += [IAP2Parameter(id: 2, value: portBytes), string(3, deviceID), string(4, ""), string(5, "509.11")]
        }
        return IAP2Message(id: 0x4301, parameters: fields)
    }

}
'''
    p.write_text(s[:start] + new_tail)
    print("patched", p)
else:
    print("already patched", p)

# 2. NativeReceiver: publicKey callback + hex public key
patch("App/NativeReceiver.swift", [
    ("var onListening: ((UInt16) -> Void)?", "var onListening: ((UInt16, String?) -> Void)?"),
    ("private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {",
     "private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16, String?) -> Void)?) {"),
    ('''                        onReady?(actualPort)
                    }''',
     '''                        let publicKey = self.airPlayIdentity?.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
                        onReady?(actualPort, publicKey)
                    }'''),
])

# 3. SameDeviceProbe: wirelessPublicKey + wireless identification
patch("App/SameDeviceProbe.swift", [
    ('''    private var expectsLocalControl = true
    var onLog: ((String) -> Void)?''',
     '''    private var expectsLocalControl = true
    private var wirelessPublicKey: String?
    var onLog: ((String) -> Void)?'''),
    ('''    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl''',
     '''    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true,
               wirelessPublicKey: String? = nil) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        self.wirelessPublicKey = wirelessPublicKey'''),
    ('''        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0''',
     '''        identity = nil; configuration = nil; wirelessPublicKey = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0'''),
    ('''    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }''',
     '''    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi: AccessoryMessages.WiFi? = configuration.ssid.isEmpty ? nil
            : try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi, wirelessPublicKey: wirelessPublicKey))
    }'''),
    ('''        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))''',
     '''        case 0x1d00:
            let wifi: AccessoryMessages.WiFi? = configuration.ssid.isEmpty ? nil
                : try? AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
            try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID, wireless: wifi))'''),
])

# 4. ReceiverViewController: pass publicKey into SameDeviceProbe
patch("App/ReceiverViewController.swift", [
    ('''            receiver.onListening = { [weak self] port in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \\(elapsed) ms")
                var live = config; live.port = port
                self.controlBrowser.start()
                self.sameDevice.start(configuration: live, identity: identity)
            }''',
     '''            receiver.onListening = { [weak self] port, publicKey in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \\(elapsed) ms；无线公钥\\(publicKey == nil ? "缺失" : "已就绪")")
                var live = config; live.port = port
                self.controlBrowser.start()
                self.sameDevice.start(configuration: live, identity: identity,
                                      wirelessPublicKey: live.ssid.isEmpty ? nil : publicKey)
            }'''),
    ('''        receiver.onListening = { [weak self] port in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.statusLabel.text = CWL("正在等待 iPhone 连接")
            if self.bluetoothSetupSwitch.isOn { self.bluetooth.start(configuration: live) }
        }''',
     '''        receiver.onListening = { [weak self] port, _ in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.statusLabel.text = CWL("正在等待 iPhone 连接")
            if self.bluetoothSetupSwitch.isOn { self.bluetooth.start(configuration: live) }
        }'''),
])
