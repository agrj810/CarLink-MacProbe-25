import Foundation
import AVFoundation

/// 原版 CarMode `CarLifeMusicConverter` 的等价实现：
/// 把 CarPlay 解码后的 PCM（Float32 等）转换为 CarLinkMusic 需要的
/// PCM Int16、48 kHz、双声道、交错排列的原始字节流。
final class CarLifeMusicConverter {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat

    init(input: AVAudioFormat) throws {
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output) else {
            throw ProtocolError.malformed(CWL("CarLifeMusicConverter 初始化失败"))
        }
        converter.primeMethod = .none
        if input.channelCount == 1 {
            // 单声道复制到左右声道，避免只出单边声音。
            converter.channelMap = [NSNumber(value: 0), NSNumber(value: 0)]
        }
        self.converter = converter
        self.outputFormat = output
    }

    func convert(_ buffer: AVAudioPCMBuffer) throws -> Data {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 48000.0 / buffer.format.sampleRate + 32.0)
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw ProtocolError.malformed(CWL("CarLifeMusicConverter 输出缓冲区分配失败"))
        }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        if status == .error {
            throw conversionError ?? ProtocolError.malformed(CWL("CarLifeMusicConverter 转换失败"))
        }
        guard output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return Data() }
        return Data(bytes: samples, count: Int(output.frameLength) * 4)
    }
}
