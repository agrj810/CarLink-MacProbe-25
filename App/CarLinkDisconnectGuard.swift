import Foundation
import Network
import NetworkExtension
import CoreBluetooth

/// CarLink 运行期断连守护（仅在会话就绪后启动，全部判定均在主线程汇总）：
/// 1. 车机 Wi-Fi 断开 / 本机丢失车机热点 IP / 明确切到其它 SSID：连续 5 秒异常即触发断开。
/// 2. 手机蓝牙被关闭（.poweredOff）：持续 8 秒确认后触发断开（短暂开关抖动不误杀）。
/// 3. 承载 CarPlay 媒体流的控制连接断开：持续 8 秒未恢复触发断开。
/// 4. CarLink 会话终态（自动重连多次仍未恢复 / 会话已结束）：立即触发断开。
/// 5. CarLink 进入中断重连后超过 35 秒仍未恢复：兜底触发断开。
final class CarLinkDisconnectGuard: NSObject, CBCentralManagerDelegate {
    var onDisconnect: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private(set) var isRunning = false
    private var targetSSID: String?
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "xylink.guard.wifiPath")
    private var latestWifiPath: Network.NWPath?
    private var timer: Timer?
    private var bluetoothManager: CBCentralManager?
    private var fetchSSIDInFlight = false
    private var cachedSSID: String?
    private var tickCount = 0

    private var wifiBadSince: Double?
    private var btOffSince: Double?
    private var controlLostSince: Double?
    private var controlConnected = true
    private var carLinkInterrupted = false
    private var interruptedSince: Double?
    private var fired = false

    func start(targetSSID: String?, controlConnected: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.start(targetSSID: targetSSID, controlConnected: controlConnected)
            }
            return
        }
        stop()
        isRunning = true
        fired = false
        let trimmed = (targetSSID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.targetSSID = trimmed.isEmpty ? nil : trimmed
        self.controlConnected = controlConnected

        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { [weak self] in self?.latestWifiPath = path }
        }
        pathMonitor = monitor
        monitor.start(queue: pathQueue)
        latestWifiPath = monitor.currentPath

        // 只读取系统蓝牙开关状态，不发起扫描。
        let central = CBCentralManager(delegate: self, queue: nil)
        bluetoothManager = central

        fetchCurrentSSID()
        let timer = Timer(timeInterval: 1.0, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        onLog?("断连守护已启动：车机 Wi-Fi 5 秒 / 蓝牙关闭 8 秒 / 控制会话断开 8 秒确认，CarLink 终态立即断开")
    }

    func stop() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.stop() }
            return
        }
        isRunning = false
        timer?.invalidate()
        timer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        bluetoothManager?.delegate = nil
        bluetoothManager = nil
        wifiBadSince = nil
        btOffSince = nil
        controlLostSince = nil
        interruptedSince = nil
        carLinkInterrupted = false
        fetchSSIDInFlight = false
        cachedSSID = nil
        latestWifiPath = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // 状态在每秒 tick 中读取；此处无需主动扫描。
    }

    func setControlConnected(_ connected: Bool) {
        let work: () -> Void = { [weak self] in self?.controlConnected = connected }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    func notifyCarLinkState(_ message: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.notifyCarLinkState(message) }
            return
        }
        guard isRunning, !fired else { return }
        if message.contains("自动重连多次仍未恢复") {
            fire("CarLink 多次重连仍未恢复，已自动断开")
        } else if message.contains("CarLink 会话已结束") {
            fire("CarLink 会话已结束，已自动断开")
        } else if message.contains("自动重连成功") || message.contains("车机已就绪") {
            carLinkInterrupted = false
            interruptedSince = nil
        } else if message.contains("正在自动重连") || message.contains("连接中断") {
            if !carLinkInterrupted {
                carLinkInterrupted = true
                interruptedSince = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    private func fetchCurrentSSID() {
        guard !fetchSSIDInFlight else { return }
        fetchSSIDInFlight = true
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }
                self.fetchSSIDInFlight = false
                if let ssid = network?.ssid, !ssid.isEmpty {
                    self.cachedSSID = ssid
                }
            }
        }
    }

    @objc private func tick() {
        guard isRunning, !fired else { return }
        let now = ProcessInfo.processInfo.systemUptime
        tickCount += 1
        if tickCount % 3 == 0 { fetchCurrentSSID() }

        // 1. 车机 Wi-Fi 状态
        let path = latestWifiPath
        let pathSatisfied = (path?.status == .satisfied) && (path?.usesInterfaceType(.wifi) ?? false)
        let ip = ReceiverConfiguration.wifiIPv4Address()
        let validIP = (ip != nil && !(ip?.hasPrefix("169.254.") ?? true))
        let wrongSSID: Bool = {
            guard let target = targetSSID, let current = cachedSSID, !current.isEmpty else { return false }
            return current != target
        }()
        let wifiBad = !pathSatisfied || !validIP || wrongSSID
        if wifiBad {
            if wifiBadSince == nil {
                wifiBadSince = now
                let statusText = path.map { String(describing: $0.status) } ?? "nil"
                onLog?("断连守护：车机 Wi-Fi 出现异常（路由状态=\(statusText)，本机 IP=\(ip ?? "无")，当前 SSID=\(cachedSSID ?? "未知")），开始 5 秒确认")
            } else if now - wifiBadSince! >= 5.0 {
                fire(wrongSSID ? "手机已离开车机 Wi-Fi，CarLink 已自动断开" : "车机 Wi-Fi 已断开，CarLink 已自动断开")
                return
            }
        } else {
            wifiBadSince = nil
        }

        // 2. 手机蓝牙开关（仅 poweredOff 采信；unauthorized/unknown 不触发）
        if let central = bluetoothManager, central.state == .poweredOff {
            if btOffSince == nil {
                btOffSince = now
                onLog?("断连守护：检测到手机蓝牙关闭，进入 8 秒确认（短暂开关恢复将忽略）")
            } else if now - btOffSince! >= 8.0 {
                fire("手机蓝牙已关闭，CarLink 已自动断开")
                return
            }
        } else {
            btOffSince = nil
        }

        // 3. CarPlay 媒体控制连接断开
        if !controlConnected {
            if controlLostSince == nil {
                controlLostSince = now
                onLog?("断连守护：CarPlay 媒体控制连接已关闭，进入 8 秒恢复宽限")
            } else if now - controlLostSince! >= 8.0 {
                fire("CarPlay 控制连接已断开，CarLink 已自动断开")
                return
            }
        } else {
            controlLostSince = nil
        }

        // 4. CarLink 长时间重连未恢复兜底（35 秒）
        if carLinkInterrupted, let since = interruptedSince, now - since > 35.0 {
            fire("CarLink 中断后超过 35 秒未恢复，已自动断开")
        }
    }

    private func fire(_ reason: String) {
        guard isRunning, !fired else { return }
        fired = true
        onLog?("断连守护判定断开：\(reason)")
        stop()
        onDisconnect?(reason)
    }
}
