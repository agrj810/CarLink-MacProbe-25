import Foundation

private final class CarLinkEventRouter {
    static let shared = CarLinkEventRouter()
    private let lock = NSLock()
    private var handlers: [UInt64: (String) -> Void] = [:]
    private var nextToken: UInt64 = 1

    func register(_ handler: @escaping (String) -> Void) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let token = nextToken
        nextToken &+= 1
        handlers[token] = handler
        return token
    }

    func unregister(_ token: UInt64) {
        lock.lock()
        handlers.removeValue(forKey: token)
        lock.unlock()
    }

    func dispatch(token: UInt64, text: String) {
        lock.lock()
        let handler = handlers[token]
        lock.unlock()
        handler?(text)
    }
}

private let carLinkEventCallback: @convention(c) (UInt64, UnsafePointer<CChar>?) -> Void = { token, message in
    let text = message.map { String(cString: $0) } ?? ""
    CarLinkEventRouter.shared.dispatch(token: token, text: text)
}

/// 原版 CarMode 5.0 `CarLinkOutput` 的 ABI 封装：
/// - 信任目录固定为 `Application Support/CarLinkPairing`
/// - `cm_link_open(localIPv4, peerIPv4, port, peerID, deviceID, trustDir, token, callback)`
/// - 配对认证始终通过 Swift 弹窗回调（`pin` / `confirm`）
/// - 负责 `cm_link_format` / `cm_link_video` / `cm_link_music` / `cm_link_reply` /
///   `cm_link_request_receiver_home` / `cm_link_cancel` / `cm_link_free`
final class CarLinkOutput {
    static let isAvailable: Bool = {
        #if CARLINK_DIRECT
        true
        #else
        false
        #endif
    }()

    enum PairingRequest: Equatable {
        case pin
        case confirm
    }

    var onState: ((String) -> Void)?
    var onPairing: ((PairingRequest, UUID) -> Void)?
    var onPairingEnded: (() -> Void)?
    var onPairingInvalid: (() -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframe: (() -> Void)?
    var onMicrophone: ((Data) -> Void)?
    var onLog: ((String) -> Void)?
    var onInterrupted: (() -> Void)?
    var onPlaying: (() -> Void)?

    private let queue: DispatchQueue
    #if CARLINK_DIRECT
    private var session: OpaquePointer?
    private var eventToken: UInt64?
    private var pairingTokens: [UUID: UInt64] = [:]
    private var parameterSets = VideoParameterSets(codec: .h264)
    private var sentFormat = false
    private var playing = false
    private var streamStarted = false
    /// 最近一个 IDR 及其后续帧（已转 4 字节长度前缀）。CarLink Playing 前先缓存，
    /// Playing 时整段补推，避免依赖 forceKeyFrame（CabinPlay 实测会关闭事件通道）。
    private var cachedIDR: [(data: Data, keyframe: Bool)] = []
    private var cachedIDRBytes = 0
    private let maxCachedIDRFrames = 90
    private let maxCachedIDRBytes = 6 * 1024 * 1024
    private var failed = false
    private var openingPairingChannel = true
    private var peerAddress = ""
    private var peerPort: UInt16 = 57209
    private var fps = 30

    private struct Launch {
        let localIP: String
        let peerIP: String
        let port: UInt16
        let peerID: String
        let deviceID: String
        let fps: Int
    }
    private var launch: Launch?
    private var didReachPlaying = false
    private var recoverableFailure = false
    private var reconnectAttempt = 0
    private var reconnectGeneration = UUID()
    private var stableTimer: DispatchWorkItem?
    #endif

    init(queue: DispatchQueue) { self.queue = queue }

    deinit {
        #if CARLINK_DIRECT
        if let session {
            cm_link_cancel(session)
            cm_link_free(session)
        }
        if let eventToken { CarLinkEventRouter.shared.unregister(eventToken) }
        #endif
    }

    /// 原版 `CarLinkOutput.start` 对应入口。
    func start(localIP: String, peerIP: String, port: UInt16 = 57209, peerID: String,
               deviceID: String, fps: Int) {
        stop()
        #if CARLINK_DIRECT
        let launch = Launch(localIP: localIP, peerIP: peerIP, port: port,
                            peerID: peerID, deviceID: deviceID, fps: fps)
        self.launch = launch
        didReachPlaying = false
        recoverableFailure = false
        reconnectAttempt = 0
        reconnectGeneration = UUID()
        open(launch)
        #else
        onState?(CWL("当前构建未包含 CarLink 直连组件。"))
        #endif
    }

    func reset() {
        stop()
    }

    func stop() {
        #if CARLINK_DIRECT
        reconnectGeneration = UUID()
        stableTimer?.cancel()
        stableTimer = nil
        launch = nil
        didReachPlaying = false
        recoverableFailure = false
        reconnectAttempt = 0
        cleanupSession(resetVideo: true)
        peerAddress = ""
        peerPort = 57209
        #endif
    }

    #if CARLINK_DIRECT
    private func cleanupSession(resetVideo: Bool = true) {
        if let session {
            cm_link_cancel(session)
            cm_link_free(session)
            onTouches?([])
            if !pairingTokens.isEmpty { onPairingEnded?() }
        }
        session = nil
        if let eventToken {
            CarLinkEventRouter.shared.unregister(eventToken)
            self.eventToken = nil
        }
        pairingTokens.removeAll()
        if resetVideo {
            parameterSets = VideoParameterSets(codec: .h264)
            cachedIDR.removeAll()
            cachedIDRBytes = 0
        }
        playing = false
        streamStarted = false
        sentFormat = false
        failed = false
        openingPairingChannel = true
    }

    /// 参数集在本地 CarPlay 视频流建立时只下发一次；重连后必须用缓存的
    /// SPS/PPS 重新向新车机会话发送格式，否则后续 IDR 也无法解码。
    private func sendVideoFormatIfReady() {
        guard let session, !sentFormat, parameterSets.isComplete,
              let config = try? parameterSets.decoderConfigurationRecord() else { return }
        sentFormat = config.withUnsafeBytes { bytes in
            cm_link_format(session, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    private func open(_ launch: Launch) {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            onState?(CWL("无法打开 CarLink 配对存储。"))
            return
        }
        let directory = support.appendingPathComponent("CarLinkPairing", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        } catch {
            onState?(CWL("无法打开 CarLink 配对存储。"))
            return
        }

        let token = CarLinkEventRouter.shared.register { [weak self] text in
            self?.receiveEvent(text)
        }
        guard let handle = cm_link_open(launch.localIP, launch.peerIP, launch.port,
                                        launch.peerID, launch.deviceID,
                                        directory.path, token, carLinkEventCallback) else {
            CarLinkEventRouter.shared.unregister(token)
            onState?(CWL("CarLink 发送端启动失败。"))
            if didReachPlaying, launch.peerIP == self.launch?.peerIP {
                recoverableFailure = true
                scheduleReconnect(launch)
            }
            return
        }
        session = handle
        eventToken = token
        peerAddress = launch.peerIP
        peerPort = launch.port
        fps = launch.fps
        playing = false
        streamStarted = false
    }

    private static func isRecoverable(_ message: String) -> Bool {
        let markers = ["heartbeat_timeout", "audio_ack_timeout", "connect timeout",
                       "Connection reset", "Broken pipe", "connection_closed",
                       "unexpected_eof", "session_stopped", "os error 54", "os error 32"]
        return markers.contains { message.contains($0) }
    }

    private func scheduleReconnect(_ launch: Launch) {
        guard launch.peerIP == self.launch?.peerIP else { return }
        let delays: [Double] = [1, 2, 4, 8, 8]
        guard reconnectAttempt < delays.count else {
            onState?(CWL("CarLink 自动重连多次仍未恢复，请回到车机 CarLink 页面后重试。"))
            recoverableFailure = false
            stop()
            return
        }
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delay = delays[attempt - 1]
        let generation = reconnectGeneration
        onState?(CWL("CarLink 正在自动重连（第 {1} 次，{2} 秒后）…",
                     [String(attempt), String(Int(delay))]))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.reconnectGeneration == generation, self.launch != nil else { return }
            self.recoverableFailure = false
            self.open(launch)
        }
    }
    #endif

    func reply(_ value: String, to request: UUID) {
        #if CARLINK_DIRECT
        guard let session, let token = pairingTokens.removeValue(forKey: request) else { return }
        if !value.isEmpty {
            onState?(CWL("正在验证 CarLink 配对…"))
        }
        cm_link_reply(session, token, value)
        if value == "approve" {
            onState?(CWL("CarLink 已确认配对，等待验证"))
        } else if !value.isEmpty {
            onState?(CWL("CarLink 已提交配对码，等待验证"))
        }
        #endif
    }

    func append(_ unit: Data, codec: VideoCodec) {
        #if CARLINK_DIRECT
        guard codec == .h264, unit.count <= 2 * 1024 * 1024,
              let nals = try? AnnexB.units(in: unit) else { return }
        var picture: [Data] = []
        var keyframe = false
        for nal in nals {
            if codec.parameterSet(nal) != nil {
                if parameterSets.absorb(nal) {
                    sentFormat = false
                    streamStarted = false
                    cachedIDR.removeAll(keepingCapacity: true)
                    cachedIDRBytes = 0
                }
            } else {
                picture.append(nal)
                keyframe = keyframe || codec.isRandomAccess(nal)
            }
        }
        guard !picture.isEmpty, let bytes = try? AnnexB.lengthPrefixed(picture) else { return }
        // 即使 CarLink 会话尚未建立/正在重连，也持续保留最新 IDR GOP，Playing 时立即可用。
        if keyframe {
            cachedIDR.removeAll(keepingCapacity: true)
            cachedIDRBytes = 0
            cachedIDR.append((bytes, true))
            cachedIDRBytes += bytes.count
        } else if !cachedIDR.isEmpty, cachedIDR.count < maxCachedIDRFrames,
                  cachedIDRBytes + bytes.count <= maxCachedIDRBytes {
            cachedIDR.append((bytes, false))
            cachedIDRBytes += bytes.count
        }
        guard let session else { return }
        sendVideoFormatIfReady()
        guard sentFormat, playing else { return }
        if !streamStarted {
            flushPreroll(session: session)
            return
        }
        let ptsMs = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        bytes.withUnsafeBytes { data in
            cm_link_video(session, data.bindMemory(to: UInt8.self).baseAddress, data.count, ptsMs, keyframe)
        }
        #endif
    }

    #if CARLINK_DIRECT
    /// Playing 前缓存的最新 IDR GOP 一次性补推给车机；不请求 forceKeyFrame。
    private func flushPreroll(session: OpaquePointer) {
        guard playing, !streamStarted, sentFormat, !cachedIDR.isEmpty else { return }
        let count = cachedIDR.count
        let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        let start = now - Int64(max(0, count - 1)) * 33
        for (index, item) in cachedIDR.enumerated() {
            let pts = start + Int64(index) * 33
            item.data.withUnsafeBytes { raw in
                cm_link_video(session, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, pts, item.keyframe)
            }
        }
        streamStarted = true
        onLog?(CWL("CarLink 首帧预滚已推送（{1} 帧）", [String(count)]))
    }
    #endif

    /// CarMode 独有：将手机侧音乐 AAC 帧送入 CarLink media 音频通道（stream 0，pts 单位微秒）。
    func appendMusic(_ samples: Data, ptsUs: Int64) {
        #if CARLINK_DIRECT
        guard let session, !samples.isEmpty, samples.count <= 8184 else { return }
        samples.withUnsafeBytes { data in
            cm_link_music(session, data.bindMemory(to: UInt8.self).baseAddress, data.count, ptsUs)
        }
        #endif
    }

    /// 扩展：建立 CarLink 通话/语音下行通道（手机 -> 车机）。
    @discardableResult
    func configureVoice(stream: UInt32 = 1, sampleRate: UInt32 = 16000, channels: UInt8 = 1) -> Bool {
        #if CARLINK_DIRECT
        guard let session else { return false }
        return cm_link_voice_config(session, stream, sampleRate, channels)
        #else
        return false
        #endif
    }

    func appendVoice(_ samples: Data, ptsMs: Int64, stream: UInt32 = 1) {
        #if CARLINK_DIRECT
        guard let session, !samples.isEmpty, samples.count <= 192_000 else { return }
        samples.withUnsafeBytes { data in
            cm_link_voice_packet(session, stream, data.bindMemory(to: UInt8.self).baseAddress, data.count, ptsMs)
        }
        #endif
    }

    func stopVoice(stream: UInt32 = 1) {
        #if CARLINK_DIRECT
        guard let session else { return }
        // 只释放指定语音流；车机麦克风由通话/Siri 通道的 setMicrophone 单独管理，
        // 不能在导航提示音结束时误关掉正在通话的上行麦克风。
        cm_link_voice_stop(session, stream)
        #endif
    }

    /// 扩展：请求/停止车机麦克风采集（车机 -> 手机）。
    func setMicrophone(enabled: Bool, sampleRate: UInt32 = 16000, channels: UInt8 = 1) {
        #if CARLINK_DIRECT
        guard let session else { return }
        _ = cm_link_microphone(session, 1, enabled, sampleRate, channels)
        #endif
    }

    /// CarMode 独有：请求车机 CarLink 接收端回到主页（仅会话播放中有效）。
    func requestReceiverHome() -> Bool {
        #if CARLINK_DIRECT
        guard let session else { return false }
        return cm_link_request_receiver_home(session)
        #else
        return false
        #endif
    }

    #if CARLINK_DIRECT
    private func receiveEvent(_ text: String) {
        queue.async { [weak self] in
            guard let self, let data = text.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return }
            self.handle(json)
        }
    }

    private func handle(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "keyframe":
            guard let session else { return }
            streamStarted = false
            sendVideoFormatIfReady()
            flushPreroll(session: session)
        case "touch":
            guard let points = event["points"] as? [[Double]] else { return }
            onTouches?(points.compactMap { point in
                guard point.count == 3 else { return nil }
                return TouchPoint(id: Int(point[0]), x: point[1], y: point[2])
            })
        case "key":
            let keys: [CarPlayControl] = [.home, .back, .select, .knobPrevious, .knobNext, .knobPrevious,
                                           .knobNext, .playPause, .next, .previous, .siri]
            if let code = event["code"] as? Int, keys.indices.contains(code) { onControl?(keys[code]) }
        case "mic":
            guard let hex = event["data"] as? String, hex.count % 2 == 0 else { return }
            var data = Data(capacity: hex.count / 2)
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<next], radix: 16) else { return }
                data.append(byte)
                index = next
            }
            if !data.isEmpty { onMicrophone?(data) }
        case "diagnostic":
            if let message = event["message"] as? String, !message.isEmpty {
                onLog?(CWL("CarLink 核心诊断：{1}", [message]))
            }
        case "pin":
            let token = (event["token"] as? NSNumber)?.uint64Value ?? 0
            let id = UUID()
            pairingTokens[id] = token
            onState?(CWL("首次 CarLink 配对时，在弹窗输入车机显示的配对码"))
            onPairing?(.pin, id)
        case "confirm":
            let id = UUID()
            let token = (event["token"] as? NSNumber)?.uint64Value ?? 0
            pairingTokens[id] = token
            onState?(CWL("请在首页确认 CarLink 配对"))
            onPairing?(.confirm, id)
        case "pin-incorrect":
            failed = true
            onPairingInvalid?()
            onTouches?([])
            if !pairingTokens.isEmpty {
                pairingTokens.removeAll()
                onPairingEnded?()
            }
            onState?(CWL("CarLink 未通过配对码验证，请在车机上重新显示配对码后重试"))
        case "error":
            failed = true
            onTouches?([])
            if !pairingTokens.isEmpty {
                pairingTokens.removeAll()
                onPairingEnded?()
            }
            if let message = event["message"] as? String {
                let canReconnect = didReachPlaying && Self.isRecoverable(message)
                if canReconnect {
                    recoverableFailure = true
                    onInterrupted?()
                    onState?(CWL("CarLink 连接中断（{1}），等待自动重连…", [message]))
                } else if openingPairingChannel, message.contains("(os error \(ECONNREFUSED))") {
                    onState?(CWL("CarLink 配对端口被拒绝（{1}:{2}，错误 61）。请确认车机已在当前 Wi-Fi 开启 CarLink。",
                                 [peerAddress, String(describing: peerPort)]))
                } else if openingPairingChannel, message == "connect timeout" {
                    onState?(CWL("连接 CarLink 超时（{1}:{2}）。请核对当前 Wi-Fi 和车机 IP。",
                                 [peerAddress, String(describing: peerPort)]))
                } else if message.contains("auth_pin_proof_failed") || message.contains("invalid_pin") {
                    onPairingInvalid?()
                    onState?(CWL("CarLink 未通过配对码验证，请在车机上重新显示配对码后重试"))
                } else if message == "auth_pin_required" {
                    onPairingInvalid?()
                    onState?(CWL("CarLink 车机需要 6 位配对码：请在车机上重新显示配对码后重试。"))
                } else if message == "auth_timeout" {
                    onPairingInvalid?()
                    onState?(CWL("CarLink 配对验证超时，请在车机上重新显示配对码后重试。"))
                } else if message.contains("invalid_device_identity") {
                    onState?(CWL("CarLink 设备身份无效，请重新连接。"))
                } else if message.contains("auth") {
                    onState?(CWL("CarLink 未能处理车机的认证响应：{1}", [message]))
                } else {
                    onState?(CWL("CarLink 连接失败：{1}", [message]))
                }
            }
        case "state":
            switch event["value"] as? String {
            case "Connecting":
                onState?(CWL("正在连接 CarLink 车机…"))
            case "Authenticating":
                openingPairingChannel = false
                onState?(CWL("正在验证 CarLink 配对…"))
            case "Negotiating":
                openingPairingChannel = false
                onState?(CWL("配对验证通过，正在协商车机画面和音频通道"))
            case "Playing":
                openingPairingChannel = false
                playing = true
                streamStarted = false
                sendVideoFormatIfReady()
                if let session { flushPreroll(session: session) }
                didReachPlaying = true
                recoverableFailure = false
                if reconnectAttempt > 0 {
                    onState?(CWL("CarLink 自动重连成功（第 {1} 次）", [String(reconnectAttempt)]))
                } else {
                    onState?(CWL("CarLink 已协商车机画面，车机已就绪"))
                }
                onPlaying?()
                let generation = reconnectGeneration
                stableTimer?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.reconnectGeneration == generation else { return }
                    self.reconnectAttempt = 0
                }
                stableTimer = work
                queue.asyncAfter(deadline: .now() + 8, execute: work)
            case "Ended":
                playing = false
                streamStarted = false
                if recoverableFailure, let launch {
                    cleanupSession(resetVideo: false)
                    scheduleReconnect(launch)
                } else {
                    if !failed { onState?(CWL("CarLink 会话已结束。")) }
                    stop()
                }
            default: break
            }
        default: break
        }
    }
    #endif
}

/// 兼容旧引用；新代码统一使用 `CarLinkOutput`。
typealias CarLinkDirect = CarLinkOutput