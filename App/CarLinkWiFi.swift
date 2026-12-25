import Foundation
import Network
import NetworkExtension

enum CarLinkWiFiError: LocalizedError {
    case invalidParameters
    case joinFailed(String)
    case routeTimeout
    case ssidMismatch

    var errorDescription: String? {
        switch self {
        case .invalidParameters:
            return CWL("车机返回的网络参数无效。")
        case .joinFailed(let reason):
            return CWL("无法加入车机 Wi-Fi：{1}", [reason])
        case .routeTimeout:
            // 与原版 CarMode joinLinkWiFi 超时文案保持一致。
            return CWL("iOS 未完成无线 CarPlay 自动组网。请在车机上重新打开配对页面，然后重试。")
        case .ssidMismatch:
            return CWL("Wi-Fi 已变化，请重新连接 CarLink。")
        }
    }
}

/// 对齐原版 `CarModeSession.joinLinkWiFi` + `findLinkRoute`：
/// - 不调用 NEHotspotConfigurationManager / MobileWiFi，组网仍交给 SameDeviceProbe 的 0x5703 通道；
/// - 不按时钟定时补发 0x5703，超时后不自动重搜蓝牙；
/// - 独立后台串行队列 + 0.35s 间隔轮询 + 14s 硬超时（不依赖主队列 DispatchSourceTimer）；
/// - 判据：SSID 匹配（系统未返回 SSID 时看本机路由变化）+ en0 非 169.254 IPv4
///   + NWPathMonitor(.wifi) 为 satisfied 且 supportsIPv4 + 真实 path.gateways 有同子网网关。
enum CarLinkWiFi {
    private static let maximumPollDuration: TimeInterval = 14
    private static let pollInterval: TimeInterval = 0.35
    private static let lock = NSLock()
    private static var activeSession: RouteSession?

    static func cancel() {
        lock.lock()
        let session = activeSession
        activeSession = nil
        lock.unlock()
        session?.cancel()
    }

    private static func clearSession(token: UUID) {
        lock.lock()
        if activeSession?.token == token { activeSession = nil }
        lock.unlock()
    }

    static func join(handoff: CarLinkHandoff,
                     configurationSentCount: @escaping () -> Int,
                     onStatus: @escaping (String) -> Void,
                     onLog: @escaping (String) -> Void,
                     completion: @escaping (Result<Void, CarLinkWiFiError>) -> Void) {
        cancel()
        guard handoff.valid else {
            completion(.failure(.invalidParameters))
            return
        }
        onStatus(CWL("CarLink 请求系统按无线 CarPlay 配置加入车机网络"))
        let token = UUID()
        let session = RouteSession(token: token,
                                   handoff: handoff,
                                   configurationSentCount: configurationSentCount,
                                   onStatus: { text in DispatchQueue.main.async { onStatus(text) } },
                                   onLog: { text in DispatchQueue.main.async { onLog(text) } },
                                   onFinish: { result in
                                       clearSession(token: token)
                                       DispatchQueue.main.async { completion(result) }
                                   })
        lock.lock()
        activeSession = session
        lock.unlock()
        session.start()
    }

    private final class RouteSession {
        let token: UUID
        private let handoff: CarLinkHandoff
        private let configurationSentCount: () -> Int
        private let onStatus: (String) -> Void
        private let onLog: (String) -> Void
        private let onFinish: (Result<Void, CarLinkWiFiError>) -> Void
        private let queue = DispatchQueue(label: "CarLinkWiFi.route")
        private let pathMonitor = Network.NWPathMonitor(requiredInterfaceType: .wifi)
        private let started = Date()
        private let initialLocal: String?
        private let netmask: UInt32
        private var finished = false
        private var lastStateKey: String?
        private var loggedWaitingConfig = false

        init(token: UUID,
             handoff: CarLinkHandoff,
             configurationSentCount: @escaping () -> Int,
             onStatus: @escaping (String) -> Void,
             onLog: @escaping (String) -> Void,
             onFinish: @escaping (Result<Void, CarLinkWiFiError>) -> Void) {
            self.token = token
            self.handoff = handoff
            self.configurationSentCount = configurationSentCount
            self.onStatus = onStatus
            self.onLog = onLog
            self.onFinish = onFinish
            self.initialLocal = ReceiverConfiguration.wifiIPv4Address()
            self.netmask = Self.en0Netmask() ?? 0xffffff00
        }

        func start() {
            pathMonitor.start(queue: queue)
            onStatus(CWL("正在等待 iOS 自动连接车机网络。"))
            queue.async { [weak self] in self?.pollOnce() }
        }

        func cancel() {
            queue.async { [weak self] in
                guard let self, !self.finished else { return }
                self.finished = true
                self.pathMonitor.cancel()
            }
        }

        private func finish(_ result: Result<Void, CarLinkWiFiError>) {
            guard !finished else { return }
            finished = true
            pathMonitor.cancel()
            onFinish(result)
        }

        private func scheduleNext() {
            queue.asyncAfter(deadline: .now() + CarLinkWiFi.pollInterval) { [weak self] in
                self?.pollOnce()
            }
        }

        private func timeout() {
            onLog("CarLink 系统组网超时，已发送无线配置 \(configurationSentCount()) 次")
            finish(.failure(.routeTimeout))
        }

        private func pollOnce() {
            guard !finished else { return }
            if Date().timeIntervalSince(started) >= CarLinkWiFi.maximumPollDuration {
                timeout()
                return
            }
            // 原版判据：还没发出过 0x5703（wifiConfigurationsSent < 1）时只等下一轮，不查路由。
            if configurationSentCount() < 1 {
                if !loggedWaitingConfig {
                    loggedWaitingConfig = true
                    onLog("组网等待：尚未发出 0x5703 配置，等待 iOS 请求配件 Wi-Fi 参数")
                }
                scheduleNext()
                return
            }
            NEHotspotNetwork.fetchCurrent { [weak self] network in
                guard let self else { return }
                self.queue.async { [weak self] in self?.evaluate(network: network) }
            }
        }

        private func evaluate(network: NEHotspotNetwork?) {
            guard !finished else { return }
            let elapsed = Date().timeIntervalSince(started)
            let sent = configurationSentCount()
            if elapsed >= CarLinkWiFi.maximumPollDuration {
                timeout()
                return
            }
            let ssid = network?.ssid ?? ""
            let localIP = ReceiverConfiguration.wifiIPv4Address()
            let path = pathMonitor.currentPath
            let pathOK = path.status == .satisfied && path.supportsIPv4
            let gateways = Self.ipv4Gateways(path)
            let matchedGateway: String? = localIP.flatMap { local in
                gateways.first { gw in
                    gw != local && ReceiverConfiguration.validCarLinkAddress(gw) && self.sameSubnet(local, gw)
                }
            }
            let stateKey = "\(ssid)|\(localIP ?? "-")|\(pathOK)"
            if stateKey != lastStateKey {
                lastStateKey = stateKey
                onLog("组网探测：当前 SSID=\(ssid.isEmpty ? "未返回" : ssid)，本机 Wi-Fi IP=\(localIP ?? "无")，Wi-Fi 路径=\(pathOK ? "satisfied" : "未就绪")，0x5703 已发 \(sent) 次")
            }
            // 原版：SSID 非空时须等于目标 SSID（不符继续等，不提前报“Wi-Fi 已变化”）；
            // SSID 为 nil 时比较组网前后路由是否变化。
            let ssidReady: Bool
            if !ssid.isEmpty {
                ssidReady = (ssid == handoff.ssid)
            } else {
                ssidReady = localIP != nil && (localIP != initialLocal || elapsed >= 3.0)
            }
            if ssidReady && pathOK, let local = localIP, let gw = matchedGateway {
                onLog(String(format: "路由检查通过：耗时 %.2fs，SSID=%@，本机=%@，网关=%@，0x5703 共发 %d 次", elapsed, ssid, local, gw, sent))
                let readyResult: Result<Void, CarLinkWiFiError> = .success(Void())
                finish(readyResult)
                return
            }
            scheduleNext()
        }

        private func sameSubnet(_ a: String, _ b: String) -> Bool {
            guard let ua = Self.ipv4ToUInt32(a), let ub = Self.ipv4ToUInt32(b) else { return false }
            return (ua & netmask) == (ub & netmask)
        }

        private static func ipv4ToUInt32(_ s: String) -> UInt32? {
            var addr = in_addr()
            guard inet_pton(AF_INET, s, &addr) == 1 else { return nil }
            return UInt32(bigEndian: addr.s_addr)
        }

        private static func ipv4Gateways(_ path: Network.NWPath) -> [String] {
            path.gateways.compactMap { endpoint in
                guard case .hostPort(host: .ipv4(let address), port: _) = endpoint else { return nil }
                let raw = String(describing: address).components(separatedBy: "%")[0]
                return ReceiverConfiguration.validCarLinkAddress(raw) ? raw : nil
            }
        }

        private static func en0Netmask() -> UInt32? {
            var first: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&first) == 0 else { return nil }
            defer { freeifaddrs(first) }
            var current = first
            while let entry = current {
                defer { current = entry.pointee.ifa_next }
                guard String(cString: entry.pointee.ifa_name) == "en0",
                      let maskPtr = entry.pointee.ifa_netmask,
                      maskPtr.pointee.sa_family == UInt8(AF_INET) else { continue }
                var sin = sockaddr_in()
                withUnsafeMutableBytes(of: &sin) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: maskPtr, count: MemoryLayout<sockaddr_in>.size))
                }
                let value = UInt32(bigEndian: sin.sin_addr.s_addr)
                if value != 0 { return value }
            }
            return nil
        }
    }
}
