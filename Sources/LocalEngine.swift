import Foundation

final class LocalEngine {
    var onReady: (() -> Void)?
    var onMessage: (([String: Any]) -> Void)?
    var onError: ((String) -> Void)?
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()
    private let ioQueue = DispatchQueue(label: "shengliu.engine.stdin")
    private(set) var ready = false
    private(set) var model = ""
    var pid: pid_t? { process?.isRunning == true ? process?.processIdentifier : nil }

    func launch(model: String) throws {
        terminate()
        guard let resources = Bundle.main.resourceURL else { throw VoiceError.message("应用资源丢失。") }
        let python = resources.appendingPathComponent("Python/bin/python3")
        let worker = resources.appendingPathComponent("asr_worker.py")
        let weights = resources.appendingPathComponent("Models/\(model)")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.fileExists(atPath: weights.appendingPathComponent("config.json").path) else {
            throw VoiceError.message("本地运行环境或模型不完整，请重新运行安装脚本。")
        }
        let task = Process(); task.executableURL = python
        task.arguments = ["-u", worker.path, "--model", weights.path]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"; env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"; env["DO_NOT_TRACK"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"; env["PYTHONNOUSERSITE"] = "1"
        env.removeValue(forKey: "PYTHONPATH"); env.removeValue(forKey: "PYTHONHOME")
        task.environment = env
        let stdin = Pipe(), stdout = Pipe()
        task.standardInput = stdin; task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        input = stdin.fileHandleForWriting; output = stdout.fileHandleForReading
        output?.readabilityHandler = { [weak self, weak task] handle in
            let bytes = handle.availableData
            guard !bytes.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self = self, let task = task, self.process === task else { return }
                self.buffer.append(bytes)
                while let end = self.buffer.firstIndex(of: 10) {
                    let line = self.buffer.prefix(upTo: end)
                    self.buffer.removeSubrange(...end)
                    if let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                        if message["type"] as? String == "ready" { self.ready = true; self.onReady?() }
                        else if message["type"] as? String == "error" { self.onError?(message["message"] as? String ?? "本地识别失败。") }
                        else { self.onMessage?(message) }
                    }
                }
            }
        }
        task.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self = self, self.process === ended else { return }
                self.ready = false; self.process = nil
                self.onError?("本地识别进程已退出（\(ended.terminationStatus)）。请重试，或切换到轻量模型。")
            }
        }
        process = task; self.model = model
        do { try task.run() } catch { terminate(); throw error }
    }
    func send(_ object: [String: Any]) {
        guard let handle = input, let task = process, task.isRunning,
              var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        ioQueue.async { [weak self, weak task] in
            do { try handle.write(contentsOf: data) }
            catch { DispatchQueue.main.async {
                guard let self = self, let task = task, self.process === task else { return }
                self.onError?("本地识别连接中断。")
            } }
        }
    }
    func terminate() {
        let old = process; process = nil; ready = false
        output?.readabilityHandler = nil
        try? input?.close(); input = nil
        try? output?.close(); output = nil; buffer.removeAll()
        if old?.isRunning == true {
            old?.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if let old = old, old.isRunning { kill(old.processIdentifier, SIGKILL) }
            }
        }
    }
    deinit { terminate() }
}
