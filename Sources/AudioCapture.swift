import AVFoundation
import Foundation

// Tap callbacks and the main queue run independently. Keep the final PCM blocks
// ahead of the finish marker; only an explicit cancellation may discard them.
final class PCMDelivery {
    private let lock = NSLock()
    private var accepting = true
    private var cancelled = false
    private let schedule: (@escaping () -> Void) -> Void
    private let receive: (Data, Float) -> Void
    private let failure: () -> Void

    init(schedule: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         receive: @escaping (Data, Float) -> Void, failure: @escaping () -> Void) {
        self.schedule = schedule; self.receive = receive; self.failure = failure
    }
    func submit(_ convert: () throws -> (Data, Float)) {
        lock.lock(); defer { lock.unlock() }
        guard accepting else { return }
        let result = Result { try convert() }
        schedule { [self] in
            guard !isCancelled else { return }
            switch result {
            case .success(let (data, level)): if !data.isEmpty { receive(data, level) }
            case .failure: failure()
            }
        }
    }
    func finish(_ completion: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard accepting else { return }
        accepting = false
        schedule { [self] in if !isCancelled { completion() } }
    }
    func cancel() {
        lock.lock(); accepting = false; cancelled = true; lock.unlock()
    }
    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }
}

final class AudioCapture {
    private var engine: AVAudioEngine?
    private var delivery: PCMDelivery?
    var onPCM: ((Data, Float) -> Void)?
    var onError: ((String) -> Void)?

    func start() throws {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0, source.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else {
            throw VoiceError.message("麦克风不可用。请检查系统默认音频输入设备。")
        }
        let delivery = PCMDelivery(receive: { [weak self] data, level in self?.onPCM?(data, level) },
            failure: { [weak self] in self?.onError?("麦克风音频转换失败，请重新选择系统输入设备。") })
        self.delivery = delivery
        input.installTap(onBus: 0, bufferSize: 2048, format: source) { buffer, _ in
            delivery.submit { try Self.convert(buffer, using: converter, to: target) }
        }
        engine.prepare()
        do { try engine.start(); self.engine = engine }
        catch { input.removeTap(onBus: 0); delivery.cancel(); self.delivery = nil; throw error }
    }
    static func convert(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter,
                        to target: AVAudioFormat) throws -> (Data, Float) {
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw VoiceError.message("无法分配音频缓冲区。")
        }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed { inputStatus.pointee = .noDataNow; return nil }
            consumed = true; inputStatus.pointee = .haveData; return buffer
        }
        if let error { throw error }
        guard output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return (Data(), 0) }
        let count = Int(output.frameLength)
        var energy: Double = 0
        for i in 0..<count { let sample = Double(samples[i]) / 32768; energy += sample * sample }
        return (Data(bytes: samples, count: count * MemoryLayout<Int16>.size), Float(sqrt(energy / Double(count))))
    }
    private func stopEngine() { engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil }
    func finish(_ completion: @escaping () -> Void) {
        stopEngine()
        guard let delivery else { completion(); return }
        delivery.finish(completion)
    }
    func stop() { delivery?.cancel(); stopEngine(); delivery = nil }
    deinit { stop() }
}
