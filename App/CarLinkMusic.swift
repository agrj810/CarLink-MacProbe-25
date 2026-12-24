import Foundation
import AVFoundation

/// 对齐原版 CarMode `CarLinkMusic`：
/// - 输入：`CarLifeMusicConverter` 产出的 PCM Int16 / 48 kHz / 双声道交错数据（每帧 4 字节）。
/// - 内部按 1024 帧（4096 字节）切块，用 AVAudioConverter 编码为 AAC-LC 48 kHz 双声道 128 kbps。
/// - 每个 AAC 包的时间戳为：`epoch + packetIndex * 1024000000 / 48000`，单位为微秒（uptime µs）。
/// - 音源切换、首包或超过 500 ms 无写入时重建编码器与 epoch。
final class CarLinkMusic {
    private let emit: (Data, Int64) -> Void
    private let queue = DispatchQueue(label: "CarMode.CarLinkMusic", qos: .userInteractive)
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var pending = Data()
    private var source: Int?
    private var epoch: UInt64 = 0
    private var packets: Int64 = 0
    private var lastWriteEnd: UInt64?
    private var failed = false
    private var loggedStart = false
    var onLog: ((String) -> Void)?

    init(emit: @escaping (Data, Int64) -> Void) {
        self.emit = emit
        guard let input = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true) else {
            fatalError("CarLinkMusic input format unavailable")
        }
        self.inputFormat = input
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128000
        ]
        guard let output = AVAudioFormat(settings: settings) else {
            fatalError("CarLinkMusic AAC output format unavailable")
        }
        self.outputFormat = output
    }

    /// pcm 必须是 PCM Int16 / 48 kHz / 双声道交错字节（长度需为 4 的倍数）。
    /// `first` 标记该 CarPlay 音频流的首个包；`source` 为 CarPlay 流类型（100/101/102）。
    func write(_ pcm: Data, source: Int, first: Bool) {
        guard !pcm.isEmpty, pcm.count % 4 == 0 else { return }
        queue.async { [weak self] in
            self?.process(pcm, source: source, first: first)
        }
    }

    func end() {
        queue.async { [weak self] in
            guard let self else { return }
            self.converter = nil
            self.pending.removeAll(keepingCapacity: false)
            self.source = nil
            self.epoch = 0
            self.packets = 0
            self.lastWriteEnd = nil
            self.failed = false
            self.loggedStart = false
        }
    }

    private func process(_ pcm: Data, source: Int, first: Bool) {
        let nowUs = DispatchTime.now().uptimeNanoseconds / 1000
        let sourceChanged = self.source != source
        let gapTooLong = lastWriteEnd.map { nowUs > $0 && nowUs - $0 > 500_000 } ?? false
        if first || sourceChanged || gapTooLong {
            converter = nil
            pending.removeAll(keepingCapacity: true)
            packets = 0
            epoch = nowUs
            failed = false
            loggedStart = false
            self.source = source
        }
        if failed { return }

        if converter == nil {
            guard let created = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                fail("创建 CarLink AAC 编码器失败（48 kHz / 双声道）")
                return
            }
            created.primeMethod = .none
            converter = created
        }
        guard let converter else { return }

        pending.append(pcm)
        let maxPacketSize = max(8192, Int(converter.maximumOutputPacketSize))
        while pending.count >= 4096 {
            let chunk = pending.prefix(4096)
            pending.removeFirst(4096)

            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 1024),
                  let samples = pcmBuffer.int16ChannelData?[0] else {
                fail("创建 CarLink 1024 帧 PCM 缓冲区失败")
                return
            }
            pcmBuffer.frameLength = 1024
            chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(samples, base, 4096)
            }

            let compressed = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: 1,
                                                     maximumPacketSize: maxPacketSize)
            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: compressed, error: &conversionError) { _, state in
                if supplied {
                    state.pointee = .noDataNow
                    return nil
                }
                supplied = true
                state.pointee = .haveData
                return pcmBuffer
            }
            if status == .error {
                fail("CarLink AAC 编码失败：\(conversionError?.localizedDescription ?? "unknown")")
                return
            }
            guard compressed.packetCount == 1, compressed.byteLength != 0 else {
                fail("CarLink AAC 编码未产出单包（packetCount=\(compressed.packetCount), bytes=\(compressed.byteLength)）")
                return
            }
            let data = Data(bytes: compressed.data, count: Int(compressed.byteLength))
            let pts = Int64(epoch + UInt64(packets) * 1_024_000_000 / 48_000)
            emit(data, pts)
            packets += 1
            if !loggedStart {
                loggedStart = true
                onLog?("CarLink 音乐 AAC 编码已启动（PCM S16LE 48 kHz 双声道 → AAC-LC 128 kbps，首包 \(data.count) 字节）")
            }
        }
        lastWriteEnd = nowUs
    }

    private func fail(_ message: String) {
        guard !failed else { return }
        failed = true
        onLog?("CarLink 音乐编码失败：\(message)")
    }
}
