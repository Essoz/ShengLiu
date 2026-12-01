import Foundation

final class QwenConnection: NSObject, URLSessionWebSocketDelegate {
    var onReady: (() -> Void)?
    var onEvent: (([String: Any]) -> Void)?
    var onFinished: (() -> Void)?
    var onError: ((String) -> Void)?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var config: CloudConfiguration?
    private var queue: [String] = []
    private var queuedBytes = 0
    private var sending = false
    private var closed = false
    private var finishing = false
    private var timeout: Timer?

    func start(_ config: CloudConfiguration) throws {
        let url = try config.url()
        self.config = config
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 900
        settings.urlCache = nil; settings.httpCookieStorage = nil
        session = URLSession(configuration: settings, delegate: self, delegateQueue: .main)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        socket = session!.webSocketTask(with: request)
        socket!.resume()
        armTimeout(seconds: 20, message: "连接超时。请检查网络、工作空间 ID 和 API Key 所属地域。")
        receive()
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard !closed, let config = config else { return }
        enqueue(config.sessionEvent())
    }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        if !closed { fail("识别连接提前关闭（\(closeCode.rawValue)）。已停止录音，现有文字保留。") }
    }
    func append(_ data: Data) {
        guard !closed, !finishing else { return }
        enqueue(["event_id": UUID().uuidString, "type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
    }
    func finish() {
        guard !closed, !finishing else { return }
        finishing = true
        enqueue(["event_id": UUID().uuidString, "type": "session.finish"])
        armTimeout(seconds: 15, message: "等待最终结果超时。已停止录音，现有文字保留。")
    }
    func cancel() {
        guard !closed else { return }
        closed = true; timeout?.invalidate(); timeout = nil
        queue.removeAll(); queuedBytes = 0
        socket?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel(); socket = nil; session = nil
        config = nil
    }
    private func armTimeout(seconds: Double, message: String) {
        timeout?.invalidate()
        timeout = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.fail(message) }
    }
    private func enqueue(_ object: [String: Any]) {
        guard !closed else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: object), let string = String(data: data, encoding: .utf8) else {
            fail("无法构造识别请求。"); return
        }
        // About 5 seconds of PCM after Base64: bounded memory under weak networks.
        guard queuedBytes + data.count <= 240_000 else {
            fail("网络发送速度跟不上录音，已停止，避免继续积压音频。"); return
        }
        queue.append(string); queuedBytes += data.count; sendNext()
    }
    private func sendNext() {
        guard !closed, !sending, let message = queue.first else { return }
        sending = true
        socket?.send(.string(message)) { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self, !self.closed else { return }
                self.sending = false
                if error != nil { self.fail("音频发送失败，请检查网络连接。"); return }
                if !self.queue.isEmpty { self.queuedBytes -= self.queue.removeFirst().utf8.count }
                self.sendNext()
            }
        }
    }
    private func receive() {
        socket?.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, !self.closed else { return }
                switch result {
                case .failure:
                    self.fail("无法连接识别服务。请检查 API Key、工作空间 ID、所属地域及服务开通状态。")
                case .success(let message):
                    let data: Data
                    switch message {
                    case .string(let string): data = Data(string.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: self.fail("收到不支持的识别消息。"); return
                    }
                    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let type = object["type"] as? String else { self.fail("识别服务返回了无效消息。"); return }
                    switch type {
                    case "session.updated":
                        self.timeout?.invalidate(); self.timeout = nil; self.onReady?()
                    case "session.finished":
                        self.cancel(); self.onFinished?(); return
                    case "error", "conversation.item.input_audio_transcription.failed":
                        let detail = object["error"] as? [String: Any]
                        let code = detail?["code"] as? String ?? "unknown"
                        // Show the error code, never echo credentials or raw requests.
                        self.fail("识别服务报错：\(code.prefix(120))。请检查账户、模型权限与余额。"); return
                    default: self.onEvent?(object)
                    }
                    if !self.closed { self.receive() }
                }
            }
        }
    }
    private func fail(_ message: String) { guard !closed else { return }; cancel(); onError?(message) }
}
