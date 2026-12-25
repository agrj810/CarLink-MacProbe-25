import Foundation
import AVFoundation

/// CarLink 音频混音器（方案 A）：
/// - 音乐（type 102 / media）经 CarLifeMusicConverter 转成 48 kHz 双声道 S16LE PCM 后送入本类；
/// - 导航/提示音（type 101）在本类内转成 48 kHz 单声道 Float PCM 后与音乐实时混音，
///   统一经 CarLinkMusic（固定 source=0，连续写入）编码 AAC 发往车机音乐通道（cm_link_music），
///   不再占用 CarLink 语音流 1，避免吉利星愿语音流 1 静音包假活跃导致的长时间媒体压低。
/// - 媒体音量策略：默认 1.0；检测到提示音有效人声时 60 ms 平滑压至 0.6（原音量的 60%），
///   句间 200 ms 内保持压低防抖，最后有效人声后超过 200 ms 即在 60 ms 内恢复 1.0。
final class CarLinkAudioMixer {
    private let music: CarLinkMusic
    private let queue = DispatchQueue(label: "xylink.CarLinkAudioMixer", qos: .userInteractive)

    // 导航格式转换（writeNav 可能在音频解码队列调用，用锁保护转换器复用）
    private let navConvertLock = NSLock()
    private let navFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
    private var navConverter: AVAudioConverter?
    private var navInputRate: Double = 0
    private var navInputChannels: AVAudioChannelCount = 0

    // 以下缓冲仅在 queue 上访问
    private var musicPCM = [Int16](repeating: 0, count: 0)
    private var musicPos = 0
    private var navPCM = [Float](repeating: 0, count: 0)
    private var navPos = 0
    private var timer: DispatchSourceTimer?
    private var running = false
    private var currentMusicGain: Float = 1.0
    private var lastNavVoiceAt: Double = 0
    private var lastEnqueueAt: Double = 0
    private var isDucking = false
    private var duckStartedAt: Double = 0
    private var hasLoggedNavFormat = false
    private var hasLoggedNavOnly = false

    /// 每次节拍输出 20 ms（960 帧 × 2 声道 = 1920 个 Int16 采样）。
    private let tickFrames = 960
    private lazy var outputSamples = [Int16](repeating: 0, count: tickFrames * 2)
    /// 车机音乐 AAC 采样率（每秒采样数）。
    private let mixSampleRate: Double = 48000
    /// 音乐保持原音量；压低目标为原音量的 60%。
    private let duckedMusicGain: Float = 0.6
    /// 完整过渡（1.0→0.6 或 0.6→1.0）用 3 个 20 ms 节拍完成，即 60 ms。
    private var gainStepPerTick: Float { (1.0 - duckedMusicGain) / 3.0 }

    init(music: CarLinkMusic) {
        self.music = music
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            self.musicPCM.removeAll(keepingCapacity: true)
            self.musicPos = 0
            self.navPCM.removeAll(keepingCapacity: true)
            self.navPos = 0
            self.currentMusicGain = 1.0
            self.lastNavVoiceAt = 0
            self.lastEnqueueAt = 0
            self.isDucking = false
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.timer?.cancel()
            self.timer = nil
            self.musicPCM.removeAll(keepingCapacity: false)
            self.musicPos = 0
            self.navPCM.removeAll(keepingCapacity: false)
            self.navPos = 0
        }
    }

    /// CarLink 中断时清空残留音频缓冲，防止重连后播放过期提示音尾音。
    func flushBuffers() {
        queue.async { [weak self] in
            guard let self else { return }
            self.musicPos = self.musicPCM.count
            self.navPos = self.navPCM.count
            self.compactBuffersIfNeeded()
        }
    }

    /// 音乐流回调：pcm 为 48 kHz 双声道交错 S16LE。
    func writeMusic(_ pcm: Data) {
        guard !pcm.isEmpty, pcm.count % 4 == 0 else { return }
        var samples = [Int16](repeating: 0, count: pcm.count / 2)
        samples.withUnsafeMutableBytes { dst in
            pcm.withUnsafeBytes { src in
                if let d = dst.baseAddress, let s = src.baseAddress { memcpy(d, s, pcm.count) }
            }
        }
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.musicPCM.append(contentsOf: samples)
            self.lastEnqueueAt = ProcessInfo.processInfo.systemUptime
            // 音乐队列最多保留 120 ms，超出丢弃最旧数据，防止解码偶发突发后长期偏时。
            self.trimMusic(maxSamples: Int(self.mixSampleRate * 2 * 0.12))
        }
    }

    /// 导航/提示音流回调：原始解码 AVAudioPCMBuffer（通常为 Opus 48 kHz 单声道）。
    func writeNav(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let inputFormat = buffer.format
        guard inputFormat.sampleRate > 0 else { return }

        navConvertLock.lock()
        defer { navConvertLock.unlock() }
        if navConverter == nil || navInputRate != inputFormat.sampleRate || navInputChannels != inputFormat.channelCount {
            guard let converter = AVAudioConverter(from: inputFormat, to: navFormat) else {
                return
            }
            converter.primeMethod = .none
            navConverter = converter
            navInputRate = inputFormat.sampleRate
            navInputChannels = inputFormat.channelCount
        }
        guard let converter = navConverter else { return }
        let ratio = navFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(max(64, Int(ceil(Double(buffer.frameLength) * ratio)) + 64))
        guard let converted = AVAudioPCMBuffer(pcmFormat: navFormat, frameCapacity: capacity),
              let channel = converted.floatChannelData?[0] else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, converted.frameLength > 0 else { return }
        let count = Int(converted.frameLength)
        var mono = [Float](repeating: 0, count: count)
        mono.withUnsafeMutableBufferPointer { dst in
            if let base = dst.baseAddress { memcpy(base, channel, count * MemoryLayout<Float>.size) }
        }
        let rate = inputFormat.sampleRate
        let channels = inputFormat.channelCount
        queue.async { [weak self] in
            guard let self, self.running else { return }
            if !self.hasLoggedNavFormat {
                self.hasLoggedNavFormat = true
                self.onLog?("导航混音器已接入提示音：\(Int(rate)) Hz / \(channels) 声道 → 48 kHz 单声道 PCM，与音乐混音走车机音乐通道（流 1 已停用）")
            }
            self.navPCM.append(contentsOf: mono)
            self.lastEnqueueAt = ProcessInfo.processInfo.systemUptime
            self.trimNav(maxSamples: Int(self.mixSampleRate * 0.15))
        }
    }

    var onLog: ((String) -> Void)?

    private func trimMusic(maxSamples: Int) {
        let available = musicPCM.count - musicPos
        guard available > maxSamples else { return }
        musicPos += (available - maxSamples)
        compactBuffersIfNeeded()
    }

    private func trimNav(maxSamples: Int) {
        let available = navPCM.count - navPos
        guard available > maxSamples else { return }
        navPos += (available - maxSamples)
        compactBuffersIfNeeded()
    }

    private func compactBuffersIfNeeded() {
        if musicPos >= 16384 || (musicPos > 0 && musicPos >= musicPCM.count) {
            if musicPos >= musicPCM.count { musicPCM.removeAll(keepingCapacity: true) }
            else { musicPCM.removeFirst(musicPos) }
            musicPos = 0
        }
        if navPos >= 8192 || (navPos > 0 && navPos >= navPCM.count) {
            if navPos >= navPCM.count { navPCM.removeAll(keepingCapacity: true) }
            else { navPCM.removeFirst(navPos) }
            navPos = 0
        }
    }

    private func tick() {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime

        // 无新输入超过 350 ms 后停止向 AAC 编码器写静音，让编码器自然休眠、避免后台空转发热。
        if now - lastEnqueueAt >= 0.35 {
            if isDucking {
                isDucking = false
                onLog?("导航混音：提示音/音乐输入结束，媒体音量恢复 100%")
            }
            currentMusicGain = 1.0
            lastNavVoiceAt = 0
            musicPos = musicPCM.count
            navPos = navPCM.count
            compactBuffersIfNeeded()
            return
        }

        let availableMusic = musicPCM.count - musicPos
        let availableNav = navPCM.count - navPos

        // 1) 先读取本次 20 ms 导航采样并计算人声能量。
        var navMono = [Float](repeating: 0, count: tickFrames)
        var navConsumed = 0
        var sumSquares = 0.0
        var peak: Float = 0
        for frame in 0..<tickFrames {
            if frame < availableNav {
                var v = navPCM[navPos + frame]
                if !v.isFinite { v = 0 }
                navMono[frame] = v
                let absV = abs(v)
                if absV > peak { peak = absV }
                sumSquares += Double(v) * Double(v)
                navConsumed = frame + 1
            }
        }
        let rms = navConsumed > 0 ? sqrt(sumSquares / Double(navConsumed)) : 0
        // 有效人声：RMS > 0.0035 或瞬时峰值 > 0.03（过滤 Opus 静音填充包，不误触发压低）。
        let navVoice = (rms > 0.0035 && navConsumed >= 480) || peak > 0.03
        if navVoice { lastNavVoiceAt = now }

        // 句间 200 ms 内保持压低窗口；结束后 targetGain 立即切回 1.0，增益 3 拍（60 ms）线性恢复。
        let inWindow = navVoice || (lastNavVoiceAt > 0 && now - lastNavVoiceAt < 0.20)
        let targetGain: Float = inWindow ? duckedMusicGain : 1.0
        if currentMusicGain < targetGain {
            currentMusicGain = min(targetGain, currentMusicGain + gainStepPerTick)
        } else if currentMusicGain > targetGain {
            currentMusicGain = max(targetGain, currentMusicGain - gainStepPerTick)
        }

        if inWindow {
            if !isDucking {
                isDucking = true
                duckStartedAt = now
                onLog?("导航混音：检测到提示音人声，媒体音量平滑压至 60%")
            }
        } else if isDucking && currentMusicGain >= 1.0 - 0.0001 {
            isDucking = false
            onLog?(String(format: "导航混音：提示音静默超过 200 ms，媒体音量恢复 100%%（本次压低 %.1f 秒）", now - duckStartedAt))
        }

        // 2) 用平滑后的增益混合音乐（双声道）与导航（单声道复制到双声道）。
        for frame in 0..<tickFrames {
            var mLeft: Float = 0
            var mRight: Float = 0
            if (frame * 2 + 1) < availableMusic {
                let idx = musicPos + frame * 2
                mLeft = Float(musicPCM[idx]) / 32768.0
                mRight = Float(musicPCM[idx + 1]) / 32768.0
            }
            let n = navMono[frame]
            let mixedL = max(-1.0, min(1.0, mLeft * currentMusicGain + n * 0.95))
            let mixedR = max(-1.0, min(1.0, mRight * currentMusicGain + n * 0.95))
            outputSamples[frame * 2] = Int16((mixedL * 32767.0).rounded())
            outputSamples[frame * 2 + 1] = Int16((mixedR * 32767.0).rounded())
        }
        musicPos += min(tickFrames, max(0, availableMusic / 2)) * 2
        navPos += navConsumed
        compactBuffersIfNeeded()

        // 3) 固定 source=0、first=false 连续喂给 CarLinkMusic，避免编码器重建。
        let data = outputSamples.withUnsafeBytes { Data($0) }
        music.write(data, source: 0, first: false)

        if !hasLoggedNavOnly, availableMusic == 0, navConsumed > 0 {
            hasLoggedNavOnly = true
            onLog?("导航混音：当前无音乐输入，提示音已单独混入音乐 AAC 通道输出到车机")
        }
    }}
