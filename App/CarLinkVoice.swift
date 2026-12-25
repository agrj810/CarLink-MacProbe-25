import Foundation
import AVFoundation

/// CarLink 通话/语音下行：把 CarPlay 电话/语音 PCM 转成 CarLink 需要的
/// PCM S16LE 16 kHz 单声道 20 ms 帧，并通过扩展 ABI 送入车机语音通道。
final class CarLinkVoice {
    private let emit: (Data, Int64) -> Void
    private let label: String
    private let queue = DispatchQueue(label: "xylink.CarLinkVoice", qos: .userInteractive)
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var pending = Data()
    private var nextPtsMs: Int64 = 0
    private var active = false
    private var activityGeneration = 0
    private var emittedFrames = 0
    private let frameBytes = 640 // 20 ms * 16 kHz * 2 bytes
    /// 为 true 时（仅导航/提示音流 1 使用），静音填充包照常发送但不刷新语音流活跃计时，防止流 1 被续命导致音乐长时间被车机压低。
    private let ignoreSilentForActivity: Bool
    private var loggedSilentHoldRelease = false

    var onActiveChange: ((Bool) -> Void)?
    var onLog: ((String) -> Void)?

    /// 供重连后恢复已经处于活跃状态的语音流；仅从其他队列查询。
    var isActive: Bool { queue.sync { active } }

    init(label: String = "CarLink 语音", ignoreSilentForActivity: Bool = false, emit: @escaping (Data, Int64) -> Void) {
        self.label = label
        self.ignoreSilentForActivity = ignoreSilentForActivity
        self.emit = emit
        self.outputFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    }

    /// 任意线程调用；缓冲会被复制到编码队列。
    func write(_ buffer: AVAudioPCMBuffer, ptsMs: Int64) {
        guard buffer.frameLength > 0, let copy = Self.copy(buffer) else { return }
        queue.async { [weak self] in
            self?.process(copy, ptsMs: ptsMs)
        }
    }

    func end() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pending.removeAll(keepingCapacity: false)
            self.nextPtsMs = 0
            self.markInactive()
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer, ptsMs: Int64) {
        if converter == nil || inputFormat?.sampleRate != buffer.format.sampleRate ||
            inputFormat?.channelCount != buffer.format.channelCount {
            guard let converter = AVAudioConverter(from: buffer.format, to: outputFormat) else { return }
            converter.primeMethod = .none
            self.converter = converter
            self.inputFormat = buffer.format
            self.pending.removeAll(keepingCapacity: true)
            emittedFrames = 0
            onLog?(CWL("{1} 语音转换器就绪：{2} Hz / {3} 声道 → 16 kHz 单声道 S16LE", [label, String(describing: buffer.format.sampleRate), String(describing: buffer.format.channelCount)]))
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(max(1, Int(ceil(Double(buffer.frameLength) * 16000.0 / buffer.format.sampleRate)) + 64))
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        if status == .error { return }
        guard let samples = converted.floatChannelData?[0], converted.frameLength > 0 else { return }

        if ignoreSilentForActivity {
            var sumSquares = 0.0
            var peak: Float = 0
            let n = Int(converted.frameLength)
            for i in 0..<n {
                let v = samples[i].isFinite ? samples[i] : 0
                sumSquares += Double(v) * Double(v)
                let a = abs(v)
                if a > peak { peak = a }
            }
            let rms = n > 0 ? sqrt(sumSquares / Double(n)) : 0
            if rms > 0.0035 || peak > 0.03 {
                loggedSilentHoldRelease = false
                markActive()
            } else if !active {
                // 流 1 已释放且收到的只是静音填充包：不再向车机发送任何流 1 数据，避免把已关闭的语音流重新顶活。
                pending.removeAll(keepingCapacity: true)
                nextPtsMs = 0
                return
            } else {
                if !loggedSilentHoldRelease {
                    loggedSilentHoldRelease = true
                    onLog?(CWL("{1} 后续仅为静音填充包：尾音照常发送但不再刷新活跃计时（约 1.2 秒后释放流）", [label]))
                }
            }
        } else {
            markActive()
        }
        for index in 0..<Int(converted.frameLength) {
            let value = samples[index].isFinite ? max(-1, min(1, samples[index])) : 0
            let sample = Int16(max(-32768, min(32767, value * 32767)))
            let bits = UInt16(bitPattern: sample)
            // CarLink 语音通道声明的是 PcmS16le（oxp-clink VoiceDelivery / PcmMixer 按小端解析）。
            // 这里必须低字节在前；build16 写成大端会把语音变成持续噪音。
            pending.append(UInt8(bits & 0xff))
            pending.append(UInt8(bits >> 8))
        }
        let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
        if nextPtsMs == 0 || now - nextPtsMs > 500 || nextPtsMs > now + 500 { nextPtsMs = now }
        while pending.count >= frameBytes {
            let frame = Data(pending.prefix(frameBytes))
            pending.removeFirst(frameBytes)
            emit(frame, nextPtsMs)
            nextPtsMs += 20
            emittedFrames += 1
        }
        if emittedFrames == 50 || emittedFrames % 250 == 0 {
            onLog?(CWL("{1} 已送入 {2} 个 20 ms 语音帧", [label, String(describing: emittedFrames)]))
        }
    }

    private func markActive() {
        if !active {
            active = true
            onLog?(CWL("{1} 语音通道开始活跃", [label]))
            onActiveChange?(true)
        }
        activityGeneration += 1
        let generation = activityGeneration
        queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.activityGeneration == generation else { return }
            self.markInactive()
        }
    }

    private func markInactive() {
        guard active else { return }
        active = false
        pending.removeAll(keepingCapacity: true)
        nextPtsMs = 0
        onLog?(CWL("{1} 语音通道停止活跃（共送入 {2} 帧）", [label, String(describing: emittedFrames)]))
        onActiveChange?(false)
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let format = buffer.format
        guard let source = buffer.floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let target = copy.floatChannelData else { return nil }
        copy.frameLength = buffer.frameLength
        for channel in 0..<Int(format.channelCount) {
            memcpy(target[channel], source[channel], Int(buffer.frameLength) * MemoryLayout<Float>.size)
        }
        return copy
    }
}
