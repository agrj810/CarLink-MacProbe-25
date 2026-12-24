import Foundation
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
            return CWL("iOS 未完成无线 CarPlay 自动组网。请确认车机已打开 CarLink 热点后重试。")
        case .ssidMismatch:
            return CWL("Wi-Fi 已变化，请重新连接 CarLink。")
        }
    }
}

/// 原版 `CarModeSession.joinLinkWiFi` 并不调用 `NEHotspotConfigurationManager`：
/// 它先由 `SameDeviceProbe.startWireless` 以本机虚拟配件身份完成 iAP2 认证/识别，
/// 并把车机 BLE 下发的 SSID / PSK / 信道作为无线 CarPlay 网络配置（0x5703）交给
/// iOS 系统的无线 CarPlay 组网会话；系统随后自动加入车机 Wi-Fi，应用这边只负责
/// 轮询本地 Wi-Fi 地址、网关与当前 SSID，等路由就绪后开始车机认证。
enum CarLinkWiFi {
    private static let maximumPollDuration: TimeInterval = 30

    static func gateway(for localIP: String) -> String? {
        guard let candidate = NetworkGateway.gateway(for: localIP),
              ReceiverConfiguration.validCarLinkAddress(candidate),
              candidate != localIP else { return nil }
        return candidate
    }

    static func join(handoff: CarLinkHandoff,
                     onStatus: @escaping (String) -> Void,
                     completion: @escaping (Result<Void, CarLinkWiFiError>) -> Void) {
        guard handoff.valid else {
            completion(.failure(.invalidParameters))
            return
        }
        // 与 build19/20/21 的 NEHotspotConfiguration.apply 和 MobileWiFi 私有关联不同：
        // 这里绝不能再主动调用系统 HotspotConfiguration 加入网络，否则会弹出系统
        // 「要加入 Wi-Fi 网络吗？」确认框；私有 MobileWiFi 关联则会绕过 CarPlay 的
        // 网络管理，出现连上 Wi-Fi 却无法建立 CarPlay TCP 的问题。交给 SameDeviceProbe
        // 的无线 CarPlay 配置通道，让 iOS 自己静默完成组网。
        onStatus(CWL("CarLink 请求系统按无线 CarPlay 配置加入车机网络"))
        pollRoute(handoff: handoff, onStatus: onStatus, completion: completion)
    }

    private static func pollRoute(handoff: CarLinkHandoff,
                                  onStatus: @escaping (String) -> Void,
                                  completion: @escaping (Result<Void, CarLinkWiFiError>) -> Void) {
        let started = Date()
        let initialLocal = ReceiverConfiguration.wifiIPv4Address()
        var finished = false
        var inFlight = false
        var fetchStart: Date?
        var fetchToken = UUID()
        var mismatchTicks = 0
        var verifiedSSID = false
        var timer: DispatchSourceTimer?

        onStatus(CWL("正在等待 iOS 自动连接车机网络。"))

        func finish(_ result: Result<Void, CarLinkWiFiError>) {
            guard !finished else { return }
            finished = true
            timer?.cancel()
            timer = nil
            completion(result)
        }

        func acceptIfReady(_ elapsed: TimeInterval, routeReady: Bool) -> Bool {
            guard routeReady else { return false }
            // 若系统不返回当前 SSID（未授权定位等），以本地地址/网关变化为准。
            if #available(iOS 14.0, *) {
                if inFlight {
                    if let fetchStart, Date().timeIntervalSince(fetchStart) > 1.5 {
                        inFlight = false
                        finish(.success(()))
                        return true
                    }
                    return false
                }
                if verifiedSSID {
                    finish(.success(()))
                    return true
                }
                inFlight = true
                fetchStart = Date()
                fetchToken = UUID()
                let token = fetchToken
                NEHotspotNetwork.fetchCurrent { network in
                    DispatchQueue.main.async {
                        guard !finished, inFlight, fetchToken == token else { return }
                        inFlight = false
                        fetchStart = nil
                        let ssid = network?.ssid ?? ""
                        if ssid.isEmpty {
                            finish(.success(()))
                        } else if ssid == handoff.ssid {
                            verifiedSSID = true
                            mismatchTicks = 0
                            finish(.success(()))
                        } else {
                            if elapsed > 3.0 { mismatchTicks += 1 }
                            if mismatchTicks >= 6 && elapsed > 4.0 {
                                finish(.failure(.ssidMismatch))
                            }
                        }
                    }
                }
                return false
            }
            finish(.success(()))
            return true
        }

        func check() {
            guard !finished else { return }
            let elapsed = Date().timeIntervalSince(started)
            if elapsed > maximumPollDuration {
                finish(.failure(.routeTimeout))
                return
            }
            let localIP = ReceiverConfiguration.wifiIPv4Address()
            let routeReady: Bool = {
                guard let localIP, gateway(for: localIP) != nil else { return false }
                return initialLocal == nil || localIP != initialLocal || verifiedSSID || elapsed >= 2.5
            }()
            _ = acceptIfReady(elapsed, routeReady: routeReady)
        }

        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + 0.35, repeating: 0.35)
        source.setEventHandler { check() }
        timer = source
        source.resume()
    }
}