import Foundation

enum VoiceError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

// Qwen's `text` is a stable prefix; `stash` is provisional and never typed.
// Keep item identity: duplicate finals and late partials must not duplicate input.
struct TranscriptAccumulator {
    struct Segment { var stable = ""; var draft = ""; var final = false }
    private(set) var order: [String] = []
    private(set) var segments: [String: Segment] = [:]

    mutating func receive(_ event: [String: Any]) throws -> Bool {
        guard let type = event["type"] as? String else { return false }
        // Reserve sentence order at speech onset, before asynchronous results
        // arrive. A short later sentence can finish before an earlier one.
        if type == "input_audio_buffer.speech_started" || type == "input_audio_buffer.committed" || type == "conversation.item.created" {
            let item = event["item"] as? [String: Any]
            if let id = event["item_id"] as? String ?? item?["id"] as? String, !id.isEmpty, segments[id] == nil {
                if let previous = event["previous_item_id"] as? String, let index = order.firstIndex(of: previous) {
                    order.insert(id, at: index + 1)
                } else { order.append(id) }
                segments[id] = Segment()
            }
            return false
        }
        guard type == "conversation.item.input_audio_transcription.text" ||
              type == "conversation.item.input_audio_transcription.completed" else { return false }
        guard let id = event["item_id"] as? String, !id.isEmpty else {
            throw VoiceError.message("识别服务返回了缺少句子编号的结果。")
        }
        if segments[id] == nil { order.append(id); segments[id] = Segment() }
        var segment = segments[id]!
        if segment.final { return false }
        if type.hasSuffix(".completed") {
            guard let result = event["transcript"] as? String else {
                throw VoiceError.message("识别服务返回了无效的最终结果。")
            }
            segment.stable = result; segment.draft = ""; segment.final = true
        } else {
            guard let stable = event["text"] as? String else {
                throw VoiceError.message("识别服务返回了无效的流式结果。")
            }
            guard stable.hasPrefix(segment.stable) else {
                throw VoiceError.message("服务修改了已确认文字，已停止写入。可在练习本检查完整结果。")
            }
            segment.stable = stable; segment.draft = event["stash"] as? String ?? ""
        }
        segments[id] = segment
        return true
    }

    static func joined(_ strings: [String]) -> String {
        strings.filter { !$0.isEmpty }.reduce("") { result, next in
            guard let a = result.unicodeScalars.last, let b = next.unicodeScalars.first else { return result + next }
            // VAD boundaries must not turn English sentences into "hello.World".
            let latinBoundary = a.value < 128 && b.value < 128 &&
                !CharacterSet.whitespacesAndNewlines.contains(a) &&
                !CharacterSet.whitespacesAndNewlines.contains(b) &&
                CharacterSet.alphanumerics.contains(b)
            return result + (latinBoundary ? " " : "") + next
        }
    }

    var stable: String {
        var parts: [String] = []
        // A later item cannot leap over an unfinished earlier utterance.
        for id in order {
            let segment = segments[id]!
            parts.append(segment.stable)
            if !segment.final { break }
        }
        return Self.joined(parts)
    }
    var preview: String { Self.joined(order.compactMap { segments[$0].map { $0.stable + $0.draft } }) }
    // Clipboard insertion cannot safely retract text from an opaque editor.
    // Only complete, ordered sentences are eligible for that path.
    var committed: String {
        Self.joined(order.prefix { segments[$0]?.final == true }.map { segments[$0]!.stable })
    }
}

struct AppendOnlyText {
    private(set) var queued = ""
    mutating func append(_ text: String) throws -> String {
        guard text.hasPrefix(queued) else {
            throw VoiceError.message("识别修改了已写入的句子，已停止写入。可从菜单复制完整结果。")
        }
        let suffix = String(text.dropFirst(queued.count))
        queued = text
        return suffix
    }
}

struct InsertionPlan {
    let range: NSRange
    let replacement: String
    let nextCaret: Int
}

// All offsets are UTF-16, as required by macOS Accessibility / NSTextView.
// Only mutate the range this recording owns, after validating value and caret.
struct OwnedText {
    let original: String
    let selection: NSRange
    private(set) var inserted = ""
    private(set) var hasWritten = false

    init(original: String, selection: NSRange) throws {
        guard selection.location != NSNotFound, selection.location >= 0,
              selection.length >= 0, selection.location <= (original as NSString).length,
              selection.length <= (original as NSString).length - selection.location else {
            throw VoiceError.message("无法读取当前光标位置，请改用练习本。")
        }
        self.original = original; self.selection = selection
    }

    var expected: String {
        hasWritten ? (original as NSString).replacingCharacters(in: selection, with: inserted) : original
    }
    var expectedSelection: NSRange {
        hasWritten ? NSRange(location: selection.location + (inserted as NSString).length, length: 0) : selection
    }
    func plan(text: String, actual: String, caret: NSRange) throws -> InsertionPlan? {
        guard actual == expected, caret == expectedSelection else {
            throw VoiceError.message("光标或输入内容已改变，已停止写入。可从菜单复制完整识别结果。")
        }
        guard text != inserted else { return nil }
        // Keep the shared prefix so each update touches only the changed suffix.
        let shared = zip(inserted, text).prefix { $0.0 == $0.1 }.map { $0.0 }
        let prefix = String(shared)
        let prefixLength = (prefix as NSString).length
        let range = hasWritten
            ? NSRange(location: selection.location + prefixLength, length: (inserted as NSString).length - prefixLength)
            : selection
        let replacement = String(text.dropFirst(shared.count))
        return InsertionPlan(range: range, replacement: replacement,
                             nextCaret: selection.location + (text as NSString).length)
    }
    mutating func commit(_ text: String) { inserted = text; hasWritten = true }
}

enum CloudRegion: String, CaseIterable { case beijing = "中国北京", singapore = "新加坡" }
struct CloudConfiguration {
    var workspace: String
    var region: CloudRegion
    var language: String
    var apiKey: String
    func url() throws -> URL {
        let id = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.range(of: "^[A-Za-z0-9][A-Za-z0-9-]{0,126}$", options: .regularExpression) != nil else {
            throw VoiceError.message("请在设置中填写百炼工作空间 ID（不是 API Key）。")
        }
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceError.message("请在设置中保存百炼 API Key。")
        }
        let location = region == .beijing ? "cn-beijing" : "ap-southeast-1"
        return URL(string: "wss://\(id).\(location).maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime")!
    }
    func sessionEvent() -> [String: Any] {
        var transcription: [String: Any] = [:]
        if !language.isEmpty { transcription["language"] = language }
        return ["event_id": UUID().uuidString, "type": "session.update", "session": [
            "input_audio_format": "pcm", "sample_rate": 16000,
            "input_audio_transcription": transcription,
            "turn_detection": ["type": "server_vad", "threshold": 0.0, "silence_duration_ms": 1200]
        ]]
    }
}
