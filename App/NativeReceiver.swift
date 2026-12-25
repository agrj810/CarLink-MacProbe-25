import Foundation
import Network
import CoreGraphics

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localVideoEnabled = true

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
        }
    }
    #if DEBUG
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0, diagnosticMainDelay = 0.0, diagnosticMainWork = 0.0
private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        log(String(format: CWL("接收性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，最大处理 %.1f ms，热状态 %d，低电量模式 %d"),
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000,
            Int(ProcessInfo.processInfo.thermalState.rawValue), ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
        diagnosticStarted = arrival; diagnosticFrames = 0; diagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    private var nightMode: Bool?
    private var generation = UUID()
    private var airPlayIdentity: AirPlayCredentials?
    private lazy var carLinkOutput = CarLinkOutput(queue: queue)
    private var carLinkMusic: CarLinkMusic?
    /// CarLink voice stream 1：导航/提示音（CarPlay type 101），仅真实人声刷新活跃计时，静音填充包不续命。
    private var carLinkAlertVoice: CarLinkVoice?
    /// CarLink voice stream 2：通话/Siri（CarPlay type 100），活跃时请求车机麦克风。
    private var carLinkCallVoice: CarLinkVoice?
    /// 已向 CarLink 原生层登记的语音流；静默时 stopVoice 释放，下一次活跃前重新 configureVoice。
    private var carLinkConfiguredVoiceStreams = Set<UInt32>()
    private var mediaSessionConnectionIDs = Set<UUID>()
    private var lastDeliveredMediaActive = false
    var onCarLinkState: ((String) -> Void)?
    /// 主线程回调：已建立媒体会话（state.media 非空）的控制连接集合是否非空。
    var onMediaControlActive: ((Bool) -> Void)?
    var onCarLinkPairing: ((CarLinkOutput.PairingRequest, UUID) -> Void)?
    var onCarLinkPairingEnded: (() -> Void)?
    var onCarLinkPairingInvalid: (() -> Void)?
    var onCarLinkPlaying: (() -> Void)?
    /// Main thread: the primary browser's screen changed.
    /// Main thread: a browser keeps hitching.
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    // NetService must be published/stopped on a thread with a run loop (main).
    private var discoveryService: NetService?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16, String?) -> Void)?
    var onControlConnected: (() -> Void)?
    var onControlVerified: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onProjectionVideoReady: (() -> Void)?
    var onFailure: (() -> Void)?



    /// 手动重置 ZXMOTO EYLink 链路（设置页「重置 EYLink 连接」按钮）。


func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.displaySize = (configuration.width, configuration.height)
            let carLinkActive = configuration.carLinkHeadUnitAddress != nil || configuration.carLinkHandoff != nil
            if carLinkActive {
                if let localIP = ReceiverConfiguration.wifiIPv4Address() {
                    let peerIP: String? = {
                        if let handoff = configuration.carLinkHandoff {
                            return configuration.carLinkHeadUnitAddress ?? NetworkGateway.gateway(for: localIP)
                        }
                        return configuration.carLinkHeadUnitAddress
                    }()
                    if let peerIP, ReceiverConfiguration.validCarLinkAddress(peerIP), peerIP != localIP {
                        self.carLinkOutput.onState = { [weak self] status in
                            self?.log(status)
                            DispatchQueue.main.async { [weak self] in self?.onCarLinkState?(status) }
                        }
                        self.carLinkOutput.onLog = { [weak self] message in
                            self?.log(message)
                        }
                        self.carLinkOutput.onInterrupted = { [weak self] in
                            self?.queue.async { [weak self] in
                                guard let self else { return }
                                self.carLinkConfiguredVoiceStreams.removeAll()
                                self.log(CWL("CarLink 连接中断：释放语音流登记，重连后按需恢复"))
                            }
                        }
                        self.carLinkOutput.onPlaying = { [weak self] in
                            DispatchQueue.main.async { [weak self] in self?.onCarLinkPlaying?() }
                            self?.queue.async { [weak self] in
                                guard let self else { return }
                                let streams: [(UInt32, Bool)] = [
                                    (1, self.carLinkAlertVoice?.isActive == true),
                                    (2, self.carLinkCallVoice?.isActive == true)
                                ]
                                for (stream, active) in streams where active {
                                    if !self.carLinkConfiguredVoiceStreams.contains(stream),
                                       self.carLinkOutput.configureVoice(stream: stream, sampleRate: 16000, channels: 1) {
                                        self.carLinkConfiguredVoiceStreams.insert(stream)
                                        self.log(CWL("CarLink 重连后恢复语音流 {1}", [String(stream)]))
                                    }
                                }
                                if self.carLinkCallVoice?.isActive == true {
                                    self.carLinkOutput.setMicrophone(enabled: true)
                                    self.log(CWL("CarLink 重连后恢复车机麦克风上传"))
                                }
                            }
                        }
                        self.carLinkOutput.onPairing = { [weak self] request, id in
                            DispatchQueue.main.async { [weak self] in self?.onCarLinkPairing?(request, id) }
                        }
                        self.carLinkOutput.onPairingEnded = { [weak self] in
                            DispatchQueue.main.async { [weak self] in self?.onCarLinkPairingEnded?() }
                        }
                        self.carLinkOutput.onPairingInvalid = { [weak self] in
                            DispatchQueue.main.async { [weak self] in self?.onCarLinkPairingInvalid?() }
                        }
                        self.carLinkOutput.onTouches = { [weak self] in self?.touches(source: "carlink-direct", $0) }
                        self.carLinkOutput.onControl = { [weak self] in self?.press($0) }
                        // 车机 CarLink 请求关键帧时，走本机 AirPlay 控制通道向 iOS 请求新 IDR。
                        // 吉利星愿 build23 日志已验证此通道请求 ~110ms 返回关键帧且不影响 CarLink 会话。
                        self.carLinkOutput.onKeyframe = { [weak self] in
                            self?.requestKeyFrame(reason: CWL("CarLink 直连"))
                        }
                        let port = configuration.carLinkHandoff?.authPort ?? 57209
                        let peerID = configuration.carLinkHandoff?.name ?? peerIP
                        let deviceID = configuration.deviceID
                        let run = self.generation
                        self.carLinkMusic?.end()
                        let music = CarLinkMusic { [weak self] data, ptsUs in
                            self?.queue.async { [weak self] in
                                guard let self, self.generation == run else { return }
                                self.carLinkOutput.appendMusic(data, ptsUs: ptsUs)
                            }
                        }
                        music.onLog = { [weak self] message in self?.log(message) }
                        self.carLinkMusic = music
                        self.carLinkOutput.onMicrophone = { [weak self] data in
                            self?.queue.async { [weak self] in
                                self?.activeMedia?.injectCarMicrophone(data)
                            }
                        }
                        self.carLinkAlertVoice?.end()
                        self.carLinkAlertVoice = nil
                        self.carLinkCallVoice?.end()
                        self.carLinkCallVoice = nil
                        self.carLinkOutput.start(localIP: localIP, peerIP: peerIP, port: port,
                                                 peerID: peerID, deviceID: deviceID,
                                                 fps: configuration.maxFPS)
                        // 语音流按需登记：首次收到语音包时再 configureVoice，静默后 stopVoice，
                        // 避免空闲时在原生 VoiceDelivery 里留下永不结束的无声流。
                        self.carLinkConfiguredVoiceStreams.removeAll()
                        let alertReady = true
                        let callReady = true
                        if alertReady {
                            let voice = CarLinkVoice(label: "导航/提示音(流1)", ignoreSilentForActivity: true) { [weak self] data, pts in
                                self?.queue.async { [weak self] in
                                    guard let self, self.generation == run else { return }
                                    self.carLinkOutput.appendVoice(data, ptsMs: pts, stream: 1)
                                }
                            }
                            voice.onLog = { [weak self] message in self?.log(message) }
                            voice.onActiveChange = { [weak self] active in
                                self?.queue.async { [weak self] in
                                    guard let self, self.generation == run else { return }
                                    if active {
                                        if !self.carLinkConfiguredVoiceStreams.contains(1) {
                                            if self.carLinkOutput.configureVoice(stream: 1, sampleRate: 16000, channels: 1) {
                                                self.carLinkConfiguredVoiceStreams.insert(1)
                                            } else {
                                                self.log(CWL("CarLink 导航/提示音语音流 1 登记失败"))
                                            }
                                        }
                                    } else if self.carLinkConfiguredVoiceStreams.remove(1) != nil {
                                        self.carLinkOutput.stopVoice(stream: 1)
                                        self.log(CWL("CarLink 导航/提示音通道静默：释放语音流 1"))
                                    }
                                }
                            }
                            self.carLinkAlertVoice = voice
                        }
                        if callReady {
                            let voice = CarLinkVoice(label: "通话/Siri(流2)") { [weak self] data, pts in
                                self?.queue.async { [weak self] in
                                    guard let self, self.generation == run else { return }
                                    self.carLinkOutput.appendVoice(data, ptsMs: pts, stream: 2)
                                }
                            }
                            voice.onLog = { [weak self] message in self?.log(message) }
                            voice.onActiveChange = { [weak self] active in
                                self?.queue.async { [weak self] in
                                    guard let self, self.generation == run else { return }
                                    if active {
                                        if !self.carLinkConfiguredVoiceStreams.contains(2) {
                                            if self.carLinkOutput.configureVoice(stream: 2, sampleRate: 16000, channels: 1) {
                                                self.carLinkConfiguredVoiceStreams.insert(2)
                                            } else {
                                                self.log(CWL("CarLink 通话/Siri 语音流 2 登记失败"))
                                            }
                                        }
                                        self.log(CWL("CarLink 通话/Siri 通道活跃：请求车机麦克风上传"))
                                    } else {
                                        if self.carLinkConfiguredVoiceStreams.remove(2) != nil {
                                            self.carLinkOutput.stopVoice(stream: 2)
                                        }
                                        self.log(CWL("CarLink 通话/Siri 通道静默：关闭车机麦克风"))
                                    }
                                    self.carLinkOutput.setMicrophone(enabled: active)
                                }
                            }
                            self.carLinkCallVoice = voice
                        }
                        self.log(alertReady && callReady
                                 ? CWL("CarLink 双通道路由已就绪：音乐 AAC 48 kHz 双声道 + 双路语音 PCM S16LE 16 kHz 单声道（导航/提示音→流1，通话/Siri→流2）")
                                 : CWL("CarLink 语音 PCM 通道不完整（导航=\(alertReady)，通话=\(callReady)），仅保留可用通道"))
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            self?.onCarLinkState?(CWL("未找到有效的 CarLink 车机地址，请重新连接车机 Wi-Fi 后重试。"))
                        }
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in self?.onCarLinkState?(CWL("请先加入 CarLink 车机可访问的 Wi-Fi。")) }
                }
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16, String?) -> Void)?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in self?.log(CWL("Bonjour 注册状态：{1}", [String(describing: change)])) }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.log(CWL("原生 RTSP 监听器已在端口 {1} 就绪", [String(describing: actualPort)]))
                    let advertiseDiscovery = self.airPlayIdentity != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if advertiseDiscovery {
                            let service = NetService(domain: "local.", type: ReceiverConfiguration.discoveryType,
                                name: configuration.name, port: Int32(actualPort))
                            service.setTXTRecord(NetService.data(fromTXTRecord: [
                                "app": Data("TDSCarKit".utf8), "deviceid": Data(configuration.deviceID.utf8)]))
                            self.discoveryService?.stop(); self.discoveryService = service; service.publish()
                            self.onLog?(CWL("正在通过 {1} 发布 {2}", [String(describing: ReceiverConfiguration.discoveryType), String(describing: configuration.name)]))
                        }
                        let publicKey = self.airPlayIdentity?.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
                        onReady?(actualPort, publicKey)
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else { self.fail(CWL("监听器失败：{1}", [String(describing: error.localizedDescription)])) }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    guard self.connections[id] === connection, self.sessions[id] === state else { return }
                    switch update {
                    case .ready:
                        self.log(CWL("收到控制连接"))
                        DispatchQueue.main.async { [weak self] in self?.onControlConnected?() }
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed, .cancelled:
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                        self.mediaSessionConnectionIDs.remove(id); self.notifyMediaControlActive()
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }

    private func fail(_ message: String) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }
    func replyToCarLinkPairing(_ value: String, request: UUID) {
        queue.async { [weak self] in self?.carLinkOutput.reply(value, to: request) }
    }

    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((min(max(entry.x, 0), 1) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((min(max(entry.y, 0), 1) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }


    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in self?.pressOnQueue(control) }
    }

    private func pressOnQueue(_ control: CarPlayControl) {
        guard let media = activeMedia else {
            log(CWL("CarPlay 尚未连接，无法发送「{1}」", [control.title]))
            return
        }
        let knobUp = CarPlayInfo.knobReport()
        switch control {
        case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
        case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
        case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
        case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
        case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
        case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
        case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
        case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
        case .siri: media.requestSiri()
        case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, browser viewers) that need a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in self?.requestKeyFrameOnQueue(reason: reason) }
    }
private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        sendLegacyKeyFrameRequest()
    }
    private func sendLegacyKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendLegacyKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
private func stopOnQueue() {
        DispatchQueue.main.async { [weak self] in self?.discoveryService?.stop(); self?.discoveryService = nil }
        generation = UUID(); listener?.cancel(); listener = nil
        carLinkOutput.stop()
        carLinkMusic?.end()
        carLinkMusic = nil
        carLinkAlertVoice?.end()
        carLinkAlertVoice = nil
        carLinkCallVoice?.end()
        carLinkCallVoice = nil
        carLinkConfiguredVoiceStreams.removeAll()
        mediaSessionConnectionIDs.removeAll()
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
        #endif
        keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0
        touchSlots.reset()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }
    private final class SessionState {
        let verifiedStreams = CarPlayMediaSession.VerifiedMediaStreams()
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            guard self.connections[id] === connection, self.sessions[id] === state else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        let response = try self.respond(request, id: id, state: state, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log(CWL("控制通道写入失败：{1}", [String(describing: error.localizedDescription)])); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制"))
                            let run = self.generation
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.generation == run else { return }
                                self.onControlVerified?()
                            }
                        }
                    }
                }
                if complete || error != nil {
                    self.finishReceive(connection, id: id, state: state)
                }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}", [String(describing: error)]))
                self.finishReceive(connection, id: id, state: state)
            }
        }
    }
private func finishReceive(_ connection: NWConnection, id: UUID, state: SessionState) {
        connection.cancel(); connections.removeValue(forKey: id)
        mediaSessionConnectionIDs.remove(id); notifyMediaControlActive()
    }
    private func notifyMediaControlActive() {
        let active = !mediaSessionConnectionIDs.isEmpty
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastDeliveredMediaActive != active else { return }
            self.lastDeliveredMediaActive = active
            self.onMediaControlActive?(active)
        }
    }
private func respond(_ request: RTSPRequest, id: UUID, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled, hevc: configuration.videoCodec == .h265,
                                                verifiedStreams: nil)
                media.onLog = { [weak self] in self?.log($0) }
                let carLinkActive = configuration.carLinkHeadUnitAddress != nil || configuration.carLinkHandoff != nil
                media.useCarLinkMicrophone = carLinkActive
                if carLinkActive {
                    media.onCarLinkMusic = { [weak self] stream, pcm, _, first in
                        self?.carLinkMusic?.write(pcm, source: stream, first: first)
                    }
                    media.onCarLinkVoice = { [weak self] stream, _, buffer, stamp in
                        guard let self else { return }
                        let pts = Int64(stamp / 1000)
                        if stream == 101 {
                            self.carLinkAlertVoice?.write(buffer, ptsMs: pts)
                        } else {
                            self.carLinkCallVoice?.write(buffer, ptsMs: pts)
                        }
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                var reportedProjectionVideo = false
                let projectionVideoReady = onProjectionVideoReady
                media.onVideo = { [weak self] data, codec in
                    guard let self else { return }
                    #if DEBUG
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if keyframe, !reportedProjectionVideo, let projectionVideoReady {
                        reportedProjectionVideo = true
                        DispatchQueue.main.async { projectionVideoReady() }
                    }
                    if keyframe { self.keyframeArrived() }
                    if configuration.carLinkHeadUnitAddress != nil || configuration.carLinkHandoff != nil {
                        self.carLinkOutput.append(data, codec: codec)
                    }
                    guard self.localVideoEnabled else { return }
                    DispatchQueue.main.async { [weak self] in self?.onVideo?(data, codec) }
                }
                state.media = media
                mediaSessionConnectionIDs.insert(id)
                notifyMediaControlActive()
            }
            do {
                return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
            } catch let refusal as CarPlayMediaSession.VerifiedMediaStreams.Refusal {
                log(refusal == .reusedID ? "CarPlay screen: retired stream ID; a fresh video SETUP is required"
                                         : "CarPlay screen: stream ID history full; a new verified control session is required")
                return RTSPResponse(status: 455, reason: "Method Not Valid in This State")
            }
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频"))
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let pairingState = fields[6]?.first ?? 0
            if pairingState == 3 {
                let publicKeyLength = fields[3].map { String($0.count) } ?? "缺失"
                let proofLength = fields[4].map { String($0.count) } ?? "缺失"
                log("Pair-Setup SRP 字段长度：公钥 \(publicKeyLength) 字节，证明 \(proofLength) 字节")
            }
            let started = ProcessInfo.processInfo.systemUptime
            defer {
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                log("Pair-Setup 状态 \(pairingState) 处理耗时：\(elapsed) ms")
            }
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端")) }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("CarPlay 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}
