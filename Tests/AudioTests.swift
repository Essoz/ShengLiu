import AVFoundation
import Foundation

@main
struct AudioTests {
    static func main() throws {
        // Feed the production converter the same 2048-frame buffers as the tap.
        // Check laptop / headset rates, stereo downmixing and silence, without
        // opening a microphone or requesting system permissions.
        var checks = 0
        for rate in [44100.0, 48000.0] {
            for channels: AVAudioChannelCount in [1, 2] {
                for silent in [false, true] {
                    let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
                    let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
                    let converter = AVAudioConverter(from: source, to: target)!
                    var output = Data()
                    for offset in stride(from: 0, to: Int(rate), by: 2048) {
                        let count = min(2048, Int(rate) - offset)
                        let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count))!
                        buffer.frameLength = AVAudioFrameCount(count)
                        for channel in 0..<Int(channels) {
                            for i in 0..<count {
                                buffer.floatChannelData![channel][i] = silent ? 0 : Float(sin(Double(offset + i) * 2 * .pi * 440 / rate) * 0.25)
                            }
                        }
                        let (bytes, _) = try AudioCapture.convert(buffer, using: converter, to: target)
                        output.append(bytes)
                    }
                    precondition(abs(output.count / 2 - 16000) < 200, "Resampling lost audio duration")
                    let rms = output.withUnsafeBytes { raw -> Double in
                        let samples = raw.bindMemory(to: Int16.self)
                        return sqrt(samples.reduce(0.0) { $0 + pow(Double($1) / 32768, 2) } / Double(samples.count))
                    }
                    precondition(silent ? rms == 0 : (0.16...0.19).contains(rms), "Unexpected PCM amplitude")
                    checks += 2
                }
            }
        }
        // Reproduce pressing Stop while the tap's final blocks are already
        // captured but their main-queue callbacks have not run yet.
        var callbacks: [() -> Void] = []
        var events: [String] = []
        let delivery = PCMDelivery(schedule: { callbacks.append($0) }, receive: { data, _ in
            events.append(String(decoding: data, as: UTF8.self))
        }, failure: { events.append("error") })
        delivery.submit { (Data("已识别 ".utf8), 0.2) }
        delivery.submit { (Data("最后几个词 API🙂".utf8), 0.1) }
        delivery.finish { events.append("stop") }
        precondition(events.isEmpty, "Callbacks were not queued"); checks += 1
        delivery.submit { preconditionFailure("Audio accepted after finish") }
        callbacks.forEach { $0() }; callbacks.removeAll()
        precondition(events == ["已识别 ", "最后几个词 API🙂", "stop"], "Stop overtook queued final audio"); checks += 1

        let cancelled = PCMDelivery(schedule: { callbacks.append($0) }, receive: { _, _ in
            preconditionFailure("Cancelled capture leaked into a new recording")
        }, failure: { preconditionFailure("Cancelled error leaked") })
        cancelled.submit { (Data([1, 2]), 0) }
        cancelled.finish { preconditionFailure("Cancelled finish leaked") }
        cancelled.cancel()
        callbacks.forEach { $0() }; callbacks.removeAll(); checks += 1

        // Finish must also wait for an in-flight conversion on the tap thread.
        events.removeAll()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        let inflight = PCMDelivery(schedule: { callbacks.append($0) }, receive: { _, _ in
            events.append("tail")
        }, failure: { preconditionFailure("Unexpected conversion error") })
        group.enter()
        DispatchQueue.global().async {
            inflight.submit { entered.signal(); release.wait(); return (Data([7, 8]), 0.1) }
            group.leave()
        }
        precondition(entered.wait(timeout: .now() + 2) == .success)
        group.enter()
        DispatchQueue.global().async { inflight.finish { events.append("stop") }; group.leave() }
        release.signal()
        precondition(group.wait(timeout: .now() + 2) == .success)
        callbacks.forEach { $0() }; callbacks.removeAll()
        precondition(events == ["tail", "stop"], "Finish overtook tap conversion"); checks += 1

        events.removeAll()
        let errors = PCMDelivery(schedule: { callbacks.append($0) }, receive: { _, _ in }, failure: { events.append("error") })
        errors.submit { throw VoiceError.message("conversion failed") }
        errors.finish { events.append("stop") }
        callbacks.forEach { $0() }; callbacks.removeAll()
        precondition(events == ["error", "stop"], "Conversion failure was hidden at stop"); checks += 1
        print("PASS: \(checks) audio conversion, queued-tail drain and cancellation checks (no microphone used)")
    }
}
