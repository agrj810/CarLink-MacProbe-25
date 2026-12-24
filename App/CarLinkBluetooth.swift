import Foundation
import CoreBluetooth

enum CarLinkHandoffError: Error {
    case invalid
}

/// 车机通过 CarLink BLE GATT (`...9102`) 下发的组网参数。
/// 字段顺序、类型与语义对齐原版 CarMode 5.0 `LinkHandoff`：
/// `name / ssid / psk / freq / port / type`，六个字段均为必填；
/// `port == 0` 是合法值，表示使用默认认证端口 57209。
struct CarLinkHandoff: Codable, Equatable {
    let name: String
    let ssid: String
    let psk: String
    let freq: Int
    let port: Int
    let type: Int

    enum CodingKeys: String, CodingKey {
        case name, ssid, psk, freq, port, type
    }

    init(name: String, ssid: String, psk: String, freq: Int = 0, port: Int = 0, type: Int) {
        self.name = name
        self.ssid = ssid
        self.psk = psk
        self.freq = freq
        self.port = port
        self.type = type
    }

    /// 与原版 `didUpdateValueForCharacteristic` 的校验完全一致：
    /// type ∈ {1001, 1002}，ssid 1...32 字节，psk 8...63 字节，
    /// port 为 0...65535（0 允许，原版 `port >> 16 == 0`）。
    var valid: Bool {
        guard type == 1001 || type == 1002 else { return false }
        let ssidBytes = ssid.utf8.count
        let pskBytes = psk.utf8.count
        guard (1...32).contains(ssidBytes), (8...63).contains(pskBytes) else { return false }
        guard (0...Int(UInt16.max)).contains(port) else { return false }
        return true
    }

    /// 认证/控制端口，缺省 57209（原版 `0xdf79`）。
    var authPort: UInt16 {
        if port > 0, port <= Int(UInt16.max) { return UInt16(port) }
        return 57209
    }

    /// 原版由 freq 换算 Wi-Fi 信道：
    /// 2484 → 14；2.4G `(freq - 2407) / 5`；5G `(freq - 5000) / 5`。
    var channel: Int? {
        if freq == 2484 { return 14 }
        if (2412...2472).contains(freq) { return (freq - 2407) / 5 }
        if (5000...5900).contains(freq) { return (freq - 5000) / 5 }
        return nil
    }
}

/// 原版 CarMode `CarLinkBluetooth`：
/// 扫描广播短 UUID `FCFB` / 服务 `2abcc850-9935-4f8a-ba84-123456789100`，
/// 连接后向 `...9101` 写 ClientInfo JSON，并订阅 `...9102` 通知接收 CarLinkHandoff。
final class CarLinkBluetooth: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    struct Peer: Identifiable, Equatable {
        let id: UUID
        let name: String
        let carID: String
        let rssi: Int
    }

    private static let advertisementUUID = CBUUID(string: "FCFB")
    private static let serviceDataA = CBUUID(string: "0001")
    private static let serviceDataB = CBUUID(string: "0002")
    private static let serviceUUID = CBUUID(string: "2abcc850-9935-4f8a-ba84-123456789100")
    private static let phoneUUID = CBUUID(string: "2abcc850-9935-4f8a-ba84-123456789101")
    private static let replyUUID = CBUUID(string: "2abcc850-9935-4f8a-ba84-123456789102")
    private static let maximumHandoffLength = 4096

    var onStatus: ((String) -> Void)?
    var onLog: ((String) -> Void)?
    var onPeers: (([Peer]) -> Void)?
    var onSinglePeer: ((Peer) -> Void)?
    var onNetwork: ((Peer, CarLinkHandoff) -> Void)?
    var onError: ((String) -> Void)?

    private let identity: String
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peers: [UUID: Peer] = [:]
    private var peerOrder: [UUID] = []
    private var selectedID: UUID?
    private var phoneCharacteristic: CBCharacteristic?
    private var replyCharacteristic: CBCharacteristic?
    private var handshakeBuffer = Data()
    private var timeoutWork: DispatchWorkItem?
    private var scanTimeoutWork: DispatchWorkItem?
    private var autoSelectWork: DispatchWorkItem?
    private var scanRequested = false
    private var scanning = false
    private var connecting = false
    private var requestedNetwork = false
    private var writeAcknowledged = false
    private var autoSelected = false
    private var stopped = false
    private var failed = false

    init(identity: String) {
        self.identity = identity
        super.init()
    }

    deinit {
        timeoutWork?.cancel()
        scanTimeoutWork?.cancel()
        autoSelectWork?.cancel()
    }

    func scan() {
        stopped = false
        failed = false
        scanRequested = true
        selectedID = nil
        autoSelected = false
        peripheral = nil
        peripherals.removeAll()
        peers.removeAll()
        peerOrder.removeAll()
        phoneCharacteristic = nil
        replyCharacteristic = nil
        handshakeBuffer.removeAll()
        requestedNetwork = false
        writeAcknowledged = false
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if let central, central.state == .poweredOn {
            beginScan()
        }
        onStatus?("CarLink 开始搜索蓝牙接收端")
    }

    func select(_ id: UUID) {
        guard !stopped, central != nil, let peripheral = peripherals[id] else { return }
        autoSelectWork?.cancel()
        autoSelectWork = nil
        selectedID = id
        autoSelected = true
        self.peripheral = peripheral
        scanTimeoutWork?.cancel()
        scanTimeoutWork = nil
        if scanning {
            central?.stopScan()
            scanning = false
        }
        connecting = true
        peripheral.delegate = self
        central?.connect(peripheral, options: nil)
        onStatus?("正在连接车机蓝牙…")
        scheduleTimeout(after: 20, message: "车机未完成 CarLink 蓝牙网络协商。请回到车机的 CarLink 配对页面后重试。")
        if let peer = peers[id] {
            onLog?("CarLink 选中接收端：\(peer.name) [\(peer.carID)]")
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        scanRequested = false
        timeoutWork?.cancel()
        timeoutWork = nil
        scanTimeoutWork?.cancel()
        scanTimeoutWork = nil
        autoSelectWork?.cancel()
        autoSelectWork = nil
        if let central {
            if scanning {
                central.stopScan()
                scanning = false
            }
            if let peripheral {
                peripheral.delegate = nil
                central.cancelPeripheralConnection(peripheral)
            }
            central.delegate = nil
        }
        central = nil
        peripheral = nil
        peripherals.removeAll()
        peers.removeAll()
        peerOrder.removeAll()
        selectedID = nil
        phoneCharacteristic = nil
        replyCharacteristic = nil
        handshakeBuffer.removeAll()
        requestedNetwork = false
        writeAcknowledged = false
        connecting = false
    }

    private func beginScan() {
        guard !stopped, scanRequested, let central, central.state == .poweredOn, !scanning else { return }
        central.scanForPeripherals(withServices: nil, options: nil)
        scanning = true
        onStatus?("CarLink 开始搜索蓝牙接收端")
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped, self.selectedID == nil else { return }
            self.fail("未发现 CarLink 接收端。请开启两端蓝牙，并在车机的 CarLink 页面开始配对。")
        }
        scanTimeoutWork?.cancel()
        scanTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 35, execute: work)
    }

    private func scheduleTimeout(after seconds: TimeInterval, message: String) {
        timeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            if self.writeAcknowledged {
                self.fail("车机已收到 CarLink 组网请求，但未返回 Wi-Fi 参数。请在车机配对页面重试。")
            } else {
                self.fail(message)
            }
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func fail(_ message: String) {
        guard !stopped, !failed else { return }
        failed = true
        stop()
        onLog?("CarLink BLE 失败：\(message)")
        onError?(message)
    }

    // MARK: - CBCentralManagerDelegate / CBPeripheralDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !stopped else { return }
        switch central.state {
        case .poweredOn:
            if scanRequested, selectedID == nil { beginScan() }
        case .poweredOff, .unauthorized, .unsupported:
            fail("请开启蓝牙，并在系统设置中允许 CarMode 使用蓝牙。")
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !stopped, selectedID == nil else { return }
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let overflowUUIDs = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        let hasMarker = serviceData[Self.advertisementUUID] != nil ||
            serviceData[Self.serviceDataA] != nil || serviceData[Self.serviceDataB] != nil
        let hasGATT = serviceUUIDs.contains(Self.serviceUUID) || overflowUUIDs.contains(Self.serviceUUID)
        guard hasMarker || hasGATT else { return }

        let name = advertisedName(peripheral: peripheral, advertisementData: advertisementData, serviceData: serviceData)
        let carID = advertisedCarID(peripheral: peripheral, serviceData: serviceData)
        let peer = Peer(id: peripheral.identifier, name: name, carID: carID, rssi: RSSI.intValue)
        let wasKnown = peers[peripheral.identifier] != nil
        peers[peripheral.identifier] = peer
        peripherals[peripheral.identifier] = peripheral
        if !wasKnown {
            peerOrder.append(peripheral.identifier)
            onLog?("CarLink 发现接收端：\(name) rssi=\(RSSI.intValue) id=\(carID)")
        }
        let current = peerOrder.compactMap { peers[$0] }
        if current.count > 1 {
            autoSelectWork?.cancel()
            autoSelectWork = nil
            scanTimeoutWork?.cancel()
            scanTimeoutWork = nil
            onStatus?("发现多个 CarLink 接收端，请点选设备名")
            onPeers?(current)
        } else if current.count == 1, !autoSelected, autoSelectWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped, self.selectedID == nil, self.peerOrder.count == 1,
                      let peer = self.peerOrder.compactMap({ self.peers[$0] }).first else { return }
                self.scanTimeoutWork?.cancel()
                self.scanTimeoutWork = nil
                self.autoSelected = true
                self.onSinglePeer?(peer)
            }
            autoSelectWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !stopped else { return }
        connecting = false
        onStatus?("已连接车机蓝牙")
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard !stopped else { return }
        fail("CarLink 蓝牙连接失败。")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard !stopped else { return }
        if requestedNetwork {
            fail("获取车机网络前蓝牙已断开，请重新连接。")
        } else if connecting {
            fail("CarLink 蓝牙连接失败。")
        } else {
            fail("CarLink 蓝牙连接失败。")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard !stopped else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            fail("接收端没有提供 CarLink 蓝牙服务。")
            return
        }
        onStatus?("已找到 CarLink 蓝牙服务")
        peripheral.discoverCharacteristics([Self.phoneUUID, Self.replyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard !stopped else { return }
        guard error == nil else {
            fail("接收端没有提供网络协商通道。")
            return
        }
        let characteristics = service.characteristics ?? []
        guard let phone = characteristics.first(where: { $0.uuid == Self.phoneUUID && $0.properties.contains(.write) }),
              let reply = characteristics.first(where: {
                  $0.uuid == Self.replyUUID && ($0.properties.contains(.notify) || $0.properties.contains(.indicate))
              }) else {
            fail("接收端没有提供网络协商通道。")
            return
        }
        phoneCharacteristic = phone
        replyCharacteristic = reply

        // 原版 ClientInfo：6 个字段，name/model 固定，id/mac 来自 persistentDeviceID()。
        let info: [String: Any] = [
            "id": identity,
            "name": "CarMode",
            "model": "iPhone",
            "mac": identity,
            "band": 1,
            "type": 1001
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: info) else {
            fail("蓝牙连接无法传送网络请求。")
            return
        }
        guard body.count <= peripheral.maximumWriteValueLength(for: .withResponse) else {
            fail("蓝牙连接无法传送网络请求。")
            return
        }

        requestedNetwork = true
        writeAcknowledged = false
        handshakeBuffer.removeAll()
        onStatus?("正在请求车机创建连接网络")
        scheduleTimeout(after: 20, message: "车机未完成 CarLink 蓝牙网络协商。请回到车机的 CarLink 配对页面后重试。")
        peripheral.writeValue(body, for: phone, type: .withResponse)
        peripheral.setNotifyValue(true, for: reply)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !stopped, characteristic.uuid == Self.phoneUUID else { return }
        if error != nil {
            fail("车机拒绝了 CarLink 组网请求。请在车机配对页面重试。")
            return
        }
        writeAcknowledged = true
        onStatus?("车机已收到组网请求，正在等待 Wi-Fi 参数")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !stopped, characteristic.uuid == Self.replyUUID else { return }
        if error != nil { return }
        guard let value = characteristic.value, !value.isEmpty else { return }
        if handshakeBuffer.count + value.count > Self.maximumHandoffLength {
            fail("车机返回的网络信息过长。")
            return
        }
        handshakeBuffer.append(value)
        if let handoff = try? JSONDecoder().decode(CarLinkHandoff.self, from: handshakeBuffer) {
            guard handoff.valid else {
                fail("车机返回的网络参数无效。")
                return
            }
            let peer = selectedPeer() ?? Peer(id: peripheral.identifier, name: handoff.name,
                                              carID: peripheral.identifier.uuidString, rssi: 0)
            timeoutWork?.cancel()
            timeoutWork = nil
            stop()
            onLog?("CarLink 收到车机网络参数：name=\(handoff.name) ssid=\(handoff.ssid) type=\(handoff.type) freq=\(handoff.freq) port=\(handoff.port)（认证端口 \(handoff.authPort)）")
            onNetwork?(peer, handoff)
        } else {
            onLog?("CarLink 蓝牙通知 \(value.count) 字节，已缓冲 \(handshakeBuffer.count) 字节：\(Self.redactedPreview(handshakeBuffer))")
        }
    }

    /// 日志里展示车机返回内容时隐藏 psk 明文，便于继续排查协议问题。
    private static func redactedPreview(_ data: Data) -> String {
        var text = String(decoding: data.prefix(512), as: UTF8.self)
        if let regex = try? NSRegularExpression(pattern: #"("psk"\s*:\s*")[^"]*(")"#) {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1***$2")
        }
        return text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func selectedPeer() -> Peer? {
        if let selectedID, let peer = peers[selectedID] { return peer }
        if peerOrder.count == 1, let id = peerOrder.first { return peers[id] }
        return peerOrder.compactMap { peers[$0] }.first
    }

    private func advertisedName(peripheral: CBPeripheral, advertisementData: [String: Any],
                                serviceData: [CBUUID: Data]) -> String {
        if let raw = serviceData[Self.serviceDataB], !raw.isEmpty {
            let prefix = raw.prefix(16)
            let decoded = String(decoding: prefix, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            if !decoded.isEmpty { return decoded }
        }
        if let local = advertisementData[CBAdvertisementDataLocalNameKey] as? String,
           !local.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return local
        }
        if let name = peripheral.name, !name.isEmpty { return name }
        return "CarLink 接收端"
    }

    private func advertisedCarID(peripheral: CBPeripheral, serviceData: [CBUUID: Data]) -> String {
        if let data = serviceData[Self.advertisementUUID], !data.isEmpty {
            if let text = Self.printableString(data) { return text }
            return Self.hexString(data)
        }
        if let data = serviceData[Self.serviceDataA], !data.isEmpty {
            return Self.hexString(data)
        }
        return peripheral.identifier.uuidString
    }

    private static func printableString(_ data: Data) -> String? {
        guard !data.isEmpty, data.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
        let string = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return string.isEmpty ? nil : string
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }
}