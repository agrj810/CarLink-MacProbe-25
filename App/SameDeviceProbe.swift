import Foundation

/// Main-queue session for the direct accessory transport.
///
/// Mirrors CarMode's split flow for CarLink:
///   1. `startWireless` opens the iAP2 accessory session as soon as the BLE handoff
///      delivers the car Wi-Fi credentials (config is still nil, so an early 0x4300
///      is only latched as `receivedAvailability`).
///   2. `startWirelessSession` binds the ReceiverConfiguration / AirPlay public key once
///      the local RTSP listener is ready, and immediately sends 0x4301 if availability
///      was already announced.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var accessoryName: String?
    private var accessoryDeviceID: String?
    private var receivedAvailability = false
    private var messageBytes = Data()
    private var requested = false
    private var controlConnected = false
    private var controlVerified = false
    private var receivedVideo = false
    private var expectsLocalControl = true
    private var retryStalledControl = false
    private var retryScheduled = false
    private var wirelessPublicKey: String?
    private var wireless: AccessoryMessages.WiFi?
    private var wifiConfigurationsSent = 0
    private let wifiSentLock = NSLock()
    private var wifiSentSnapshot = 0
    private var startupTimeoutsScheduled = false
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    /// Thread-safe read for CarLinkWiFi polling on its background queue.
    var wifiConfigurationsSentCount: Int {
        wifiSentLock.lock(); defer { wifiSentLock.unlock() }
        return wifiSentSnapshot
    }

    /// True when an early `startWireless` probe is open and only waiting for `startWirelessSession`.
    var waitingForWirelessSession: Bool { active && wireless != nil && configuration == nil }

    /// One-shot start used for iPad remote mode and manual/local CarPlay sessions.
    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true,
               wirelessPublicKey: String? = nil, retryStalledControl: Bool = false) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.accessoryName = configuration.name
        self.accessoryDeviceID = configuration.deviceID
        self.expectsLocalControl = expectsLocalControl
        self.retryStalledControl = retryStalledControl
        self.retryScheduled = false
        self.wirelessPublicKey = wirelessPublicKey
        self.wireless = nil
        if !configuration.ssid.isEmpty {
            self.wireless = try? AccessoryMessages.WiFi(
                ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        }
        openTransport(deviceID: configuration.deviceID, scheduleTimeouts: true)
    }

    /// Original CarMode `SameDeviceProbe.startWireless(name:deviceID:wifi:identity:)`.
    /// Opens the accessory session with Wi-Fi transport declarations before the local
    /// RTSP listener exists, so iOS can authenticate/identify the accessory and announce
    /// 0x4300 while the phone is still joining the car's Wi-Fi network.
    func startWireless(name: String, deviceID: String, wifi: AccessoryMessages.WiFi,
                       identity: AccessoryIdentity, expectsLocalControl: Bool = true,
                       retryStalledControl: Bool = true, deferStartupTimeouts: Bool = false) {
        stop(); active = true; self.identity = identity
        self.configuration = nil
        self.accessoryName = name
        self.accessoryDeviceID = deviceID
        self.wireless = wifi
        self.wirelessPublicKey = nil
        self.expectsLocalControl = expectsLocalControl
        self.retryStalledControl = retryStalledControl
        self.retryScheduled = false
        // 原版 startWireless 纯组网阶段不挂 20s/45s 启动超时，等 startWirelessSession 绑定后再挂。
        openTransport(deviceID: deviceID, scheduleTimeouts: !deferStartupTimeouts)
    }

    private func openTransport(deviceID: String, scheduleTimeouts: Bool = true) {
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            if scheduleTimeouts { scheduleStartupTimeouts() }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }

    private func scheduleStartupTimeouts() {
        guard active, !startupTimeoutsScheduled else { return }
        startupTimeoutsScheduled = true
        let run = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested, !self.controlVerified else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if self.receivedVideo { return }
                if !self.requested && !self.controlVerified {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                } else if self.expectsLocalControl && !self.controlConnected {
                    self.finish(CWL("45 秒内未收到 CarPlay 控制连接，请检查 Wi-Fi 后重试。"))
                } else if self.expectsLocalControl && !self.controlVerified {
                    self.finish(CWL("CarPlay 控制连接已建立，但配对验证尚未完成，请重试。"))
                } else if self.expectsLocalControl {
                    if #available(iOS 17, *) { return }
                    self.finish(CWL("CarPlay 控制连接已通过验证，但 45 秒内未收到首帧。"))
                }
            }
    }

    /// Original CarMode `SameDeviceProbe.startWirelessSession(configuration:publicKey:)`.
    func startWirelessSession(configuration: ReceiverConfiguration, publicKey: String?) {
        guard active, wireless != nil, self.configuration == nil else {
            // Listener restarted after a session was already bound. Rebind the address/port
            // and re-request if availability is already known and no control link exists yet.
            if active, self.configuration != nil, !controlConnected, !controlVerified {
                self.configuration = configuration
                self.wirelessPublicKey = publicKey
                if receivedAvailability {
                    do { try issueSessionRequest(configuration) }
                    catch { finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
                }
            }
            return
        }
        self.configuration = configuration
        self.wirelessPublicKey = publicKey
        scheduleStartupTimeouts()
        onLog?(CWL("本机配件会话已绑定控制监听：{1}:{2}", [String(describing: configuration.address), String(describing: configuration.port)]))
        if receivedAvailability {
            do { try issueSessionRequest(configuration) }
            catch { finish(CWL("会话启动失败：{1}", [String(describing: error)])) }
        }
    }

    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; accessoryName = nil; accessoryDeviceID = nil
        receivedAvailability = false; wirelessPublicKey = nil; wireless = nil; wifiConfigurationsSent = 0
        wifiSentLock.lock(); wifiSentSnapshot = 0; wifiSentLock.unlock()
        startupTimeoutsScheduled = false
        messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false; controlVerified = false; receivedVideo = false; retryStalledControl = false; retryScheduled = false
    }
    func didConnectControl() {
        guard active, !controlConnected else { return }
        controlConnected = true
        stage(CWL("CarPlay 控制连接已建立"))
    }
    func didVerifyControl() {
        guard active, !controlVerified else { return }
        controlConnected = true
        controlVerified = true
        stage(CWL("CarPlay 控制连接已验证，等待视频"))
    }
    private func restartForStalledControl(configuration: ReceiverConfiguration, identity: AccessoryIdentity, wirelessPublicKey: String?) {
        let expectsLocal = expectsLocalControl
        guard expectsLocal, let wifi = wireless, let name = accessoryName, let deviceID = accessoryDeviceID else {
            stop(); return
        }
        stop()
        stage(CWL("重新建立本机配件会话，再次请求 CarPlay"))
        startWireless(name: name, deviceID: deviceID, wifi: wifi, identity: identity,
                      expectsLocalControl: true, retryStalledControl: false)
        startWirelessSession(configuration: configuration, publicKey: wirelessPublicKey)
    }
    func didReceiveVideo() {
        guard active else { return }
        receivedVideo = true
    }
    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        // Original CarMode calls ReceiverConfiguration.sessionRequest(wirelessPublicKey:) here:
        // group 1 carries the head-unit Wi-Fi credentials and parameter 4 carries the AirPlay key.
        let wifi: AccessoryMessages.WiFi? = configuration.ssid.isEmpty ? nil
            : try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi, wirelessPublicKey: wirelessPublicKey))
    }
    private func issueSessionRequest(_ configuration: ReceiverConfiguration) throws {
        try requestSession(configuration)
        if !requested {
            requested = true
            if expectsLocalControl {
                let run = generation
                for delay in [3.0, 6.0, 9.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.active, self.generation == run, !self.controlVerified else { return }
                        do { try self.requestSession(configuration) }
                        catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
                    }
                }
            }
            if expectsLocalControl, retryStalledControl, !retryScheduled {
                retryScheduled = true
                let run = generation
                DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                    guard let self, self.active, self.generation == run, !self.controlConnected,
                          let configuration = self.configuration, let identity = self.identity else { return }
                    self.restartForStalledControl(configuration: configuration, identity: identity,
                                                  wirelessPublicKey: self.wirelessPublicKey)
                }
            }
        }
        stage(expectsLocalControl
            ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: configuration.address), String(describing: configuration.port)])
            : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00:
            let name = accessoryName ?? configuration?.name ?? "CarMode"
            let deviceID = accessoryDeviceID ?? configuration?.deviceID ?? ""
            try send(AccessoryMessages.identification(name: name, deviceID: deviceID, wireless: wireless))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4e0d:
            onLog?(CWL("iOS 已确认 Wi-Fi 配置通道（0x4E0D）"))
        case 0x4e0e, 0x5702:
            onLog?(CWL("iOS 正在请求配件 Wi-Fi 配置（0x{1}）", [String(format: "%04X", message.id)]))
            // 原版 SameDeviceProbe 上限为 3 次（计数 0/1/2 时允许发送）。
            if authenticated, identified, wifiConfigurationsSent < 3, !controlConnected, let wifi = wireless {
                wifiConfigurationsSent += 1
                wifiSentLock.lock(); wifiSentSnapshot = wifiConfigurationsSent; wifiSentLock.unlock()
                try send(AccessoryMessages.wifiConfiguration(wifi: wifi))
                onLog?(CWL("已发送 Wi-Fi 配置（0x5703），第 {1} 次", [String(describing: wifiConfigurationsSent)]))
            }
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            receivedAvailability = true
            guard let configuration else {
                onLog?(CWL("CarPlay 可用通知已缓存，等待控制监听器就绪"))
                return
            }
            if controlVerified || requested { return }
            try issueSessionRequest(configuration)
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}