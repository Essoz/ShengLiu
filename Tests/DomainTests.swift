import Foundation

@main
struct DomainTests {
    static func main() throws {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message); checks += 1
        }
        func rejected(_ operation: () throws -> Void) {
            do { try operation(); preconditionFailure("Expected a safety rejection") }
            catch { checks += 1 }
        }
        // A recording in the middle of existing text must preserve both sides.
        var owned = try OwnedText(original: "前文🙂选中后文", selection: NSRange(location: 4, length: 2))
        var actual = owned.original
        var caret = owned.selection
        for value in ["我", "我在测试 API", "我在测试 streaming API。", "我在测试 streaming API！"] {
            let plan = try owned.plan(text: value, actual: actual, caret: caret)!
            actual = (actual as NSString).replacingCharacters(in: plan.range, with: plan.replacement)
            caret = NSRange(location: plan.nextCaret, length: 0)
            owned.commit(value)
            expect(actual == "前文🙂" + value + "后文", "Mutated text outside the owned recording")
            expect(actual == owned.expected, "Editor and ownership state diverged")
        }
        rejected { _ = try owned.plan(text: "其他", actual: actual + "键盘输入", caret: caret) }
        rejected { _ = try owned.plan(text: "其他", actual: actual, caret: NSRange(location: 0, length: 0)) }
        let noChange = try owned.plan(text: owned.inserted, actual: actual, caret: caret)
        expect(noChange == nil, "Repeated transcript should not edit")
        rejected { _ = try OwnedText(original: "a", selection: NSRange(location: 100, length: 0)) }
        // Unicode / surrogate pairs / deletion and correction in the dictated span.
        for initial in ["", "A🙂B", "中文", "👩🏽‍💻 é"] {
            var state = try OwnedText(original: initial, selection: NSRange(location: (initial as NSString).length, length: 0))
            var document = initial
            for transcript in ["🙂", "🙂 中文", "API 中英混合", "", "👨‍👩‍👦 hello", "👨‍👩‍👦 Hello!"] {
                let plan = try state.plan(text: transcript, actual: document, caret: state.expectedSelection)
                if let plan { document = (document as NSString).replacingCharacters(in: plan.range, with: plan.replacement); state.commit(transcript) }
                expect(document == initial + transcript, "Unicode revision changed surrounding text")
            }
        }
        var stream = TranscriptAccumulator()
        _ = try stream.receive(["type": "conversation.item.input_audio_transcription.text", "item_id": "a", "text": "今天", "stash": "testing"])
        expect(stream.stable == "今天", "Provisional text leaked into direct input")
        expect(stream.committed.isEmpty, "Clipboard mode must wait for a final sentence")
        expect(stream.preview == "今天testing", "Preview must include draft")
        _ = try stream.receive(["type": "conversation.item.input_audio_transcription.text", "item_id": "b", "text": "你好", "stash": ""])
        expect(stream.stable == "今天", "Later sentence passed unfinished earlier sentence")
        _ = try stream.receive(["type": "conversation.item.input_audio_transcription.completed", "item_id": "a", "transcript": "今天测试。"])
        expect(stream.stable == "今天测试。你好", "Final did not release ordered next item")
        expect(stream.committed == "今天测试。", "Unfinished second sentence escaped into clipboard output")
        let once = stream.stable
        _ = try stream.receive(["type": "conversation.item.input_audio_transcription.completed", "item_id": "a", "transcript": "duplicate"])
        _ = try stream.receive(["type": "conversation.item.input_audio_transcription.text", "item_id": "a", "text": "late", "stash": ""])
        expect(stream.stable == once, "Duplicate final or late partial changed completed item")
        rejected { _ = try stream.receive(["type": "conversation.item.input_audio_transcription.text", "item_id": "b", "text": "再见"]) }
        expect(TranscriptAccumulator.joined(["Hello.", "World"]) == "Hello. World", "Lost space at English VAD boundary")
        var reordered = TranscriptAccumulator()
        _ = try reordered.receive(["type": "input_audio_buffer.speech_started", "item_id": "first"])
        _ = try reordered.receive(["type": "input_audio_buffer.speech_started", "item_id": "second"])
        _ = try reordered.receive(["type": "conversation.item.input_audio_transcription.completed", "item_id": "second", "transcript": "World."])
        expect(reordered.stable.isEmpty, "Later completion escaped an earlier pending sentence")
        expect(reordered.committed.isEmpty, "Out-of-order final escaped into clipboard output")
        _ = try reordered.receive(["type": "conversation.item.created", "previous_item_id": "first", "item": ["id": "second"]])
        _ = try reordered.receive(["type": "conversation.item.input_audio_transcription.completed", "item_id": "first", "transcript": "Hello."])
        expect(reordered.stable == "Hello. World.", "Asynchronous finals lost speech order")
        expect(reordered.committed == "Hello. World.", "Clipboard output lost final sentence order")
        expect(reordered.order.count == 2, "Creation event duplicated a reserved sentence")
        var append = AppendOnlyText()
        let first = try append.append("中英 API🙂")
        expect(first == "中英 API🙂", "First phrase lost Unicode characters")
        let repeatText = try append.append("中英 API🙂")
        expect(repeatText.isEmpty, "Duplicate final pasted twice")
        let next = try append.append("中英 API🙂 works.")
        expect(next == " works.", "Clipboard suffix repeated earlier text")
        rejected { _ = try append.append("中英 api🙂 works.") }
        rejected { _ = try append.append("") }
        expect(append.queued == "中英 API🙂 works.", "Rejected revision corrupted the queue")
        let config = CloudConfiguration(workspace: "workspace-123", region: .beijing, language: "", apiKey: "test-not-a-real-key")
        let url = try config.url()
        expect(url.host == "workspace-123.cn-beijing.maas.aliyuncs.com", "Cloud endpoint must be the selected provider")
        let session = config.sessionEvent()["session"] as! [String: Any]
        expect((session["input_audio_transcription"] as! [String: Any])["language"] == nil, "Auto language must stay auto")
        rejected { _ = try CloudConfiguration(workspace: "evil.com/path", region: .beijing, language: "", apiKey: "test").url() }
        rejected { _ = try CloudConfiguration(workspace: "ok", region: .beijing, language: "", apiKey: "").url() }
        print("PASS: \(checks) ownership, Unicode, streaming, duplicate-event and endpoint checks")
    }
}
