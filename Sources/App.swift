import AppKit
import AVFoundation
import Carbon
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate {
    enum Phase { case idle, loading, recording, finishing }
    var phase = Phase.idle
    let defaults = UserDefaults.standard
    let engine = LocalEngine()
    let audio = AudioCapture()
    var cloud: QwenConnection?
    var accumulator = TranscriptAccumulator()
    var writer: TextWriter?
    var recordingID = ""
    var finalText = ""
    var previewText = ""
    var pausedWriting = false
    var pauseReason: String?
    var started = Date()
    var idleTimer: Timer?
    var deadline: Timer?
    var monitor: Timer?
    var modelName = "qwen-1.7b-8bit"
    var provider = "local"
    var hotKey: EventHotKeyRef?
    var hotKeyHandler: EventHandlerRef?
    var localEscapeMonitor: Any?
    var statusItem: NSStatusItem!
    var statusMenu: NSMenu!
    var phaseItem: NSMenuItem!
    var settingsWindow: NSWindow!
    var practiceWindow: NSWindow?
    var practiceText: NSTextView?
    var practiceStatus: NSTextField?
    var hud: DictationHUD!
    var hudTitle: NSTextField!
    var hudText: NSTextField!
    var hudLevel: HUDLevelView!
    var statusLabel: NSTextField!
    var memoryLabel: NSTextField!
    var providerPopup: NSPopUpButton!
    var modelPopup: NSPopUpButton!
    var inputPopup: NSPopUpButton!
    var languagePopup: NSPopUpButton!
    var writingCheckbox: NSButton!
    var cleanupNotice: String?
    var isPolishing = false
    var vocabulary: NSTextField!
    var workspace: NSTextField!
    var regionPopup: NSPopUpButton!
    var apiKey: NSSecureTextField!
    var keyStatus: NSTextField!
    var cloudGroup: NSStackView!
    var localGroup: NSStackView!
    var vocabularyGroup: NSStackView!
    var idlePopup: NSPopUpButton!
    var connectionButton: NSButton!
    var accessibilityButton: NSButton!
    var peakMemory: UInt64 = 0
    var replayPCM: Data?
    var replayOffset = 0
    var replayTimer: Timer?
    var replayReport: URL?
    var replayBeforeStop: [String: Any]?
    var replayUsesBrowserFixture = false
    var isReplayTest = false
    var firstStableSeconds: Double?
    var stopRequestedAt: Date?
    var focusAttempt: UUID?
    var finishingOutput = false
    var closeAfterFinish = false
    var hudGeneration = UUID()

    private var spellingTerms: String {
        if let saved = defaults.string(forKey: "spellingTerms") { return saved }
        // Old installs sometimes saved the pre-filled example list when saving
        // unrelated settings. Drop only that exact leading list; keep additions.
        let old = (defaults.string(forKey: "vocabulary") ?? "").split(whereSeparator: { $0.isWhitespace })
        let examples = "声流 ShengLiu Claude Codex ChatGPT API GitHub Python".split(separator: " ")
        return (old.starts(with: examples) ? Array(old.dropFirst(examples.count)) : old).joined(separator: " ")
    }
    private var writingEnabled: Bool {
        provider == "local" && (defaults.object(forKey: "sentenceWriting") as? Bool ?? true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        provider = defaults.string(forKey: "provider") ?? "local"
        modelName = defaults.string(forKey: "model") ?? "qwen-1.7b-8bit"
        setupMenu(); setupSettings(); setupHUD(); registerHotkey()
        engine.onReady = { [weak self] in
            guard let self = self, self.phase == .loading, self.provider == "local" else { return }
            self.engine.send(["cmd": "start", "id": self.recordingID,
                              "spellings": self.spellingTerms,
                              "language": self.languageValue, "writing": self.writingEnabled,
                              "can_revise": self.writer?.supportsRevision == true,
                              "compatibility": self.writer?.isCompatibility == true])
        }
        engine.onMessage = { [weak self] event in self?.handleLocal(event) }
        engine.onError = { [weak self] error in self?.fail(error) }
        audio.onPCM = { [weak self] data, level in
            guard let self = self, self.phase == .recording || self.phase == .finishing else { return }
            self.hudLevel.doubleValue = Double(min(1, level * 12))
            if self.provider == "local" {
                self.engine.send(["cmd": "audio", "id": self.recordingID, "pcm": data.base64EncodedString()])
            } else { self.cloud?.append(data) }
        }
        audio.onError = { [weak self] error in self?.fail(error) }
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.hud.isVisible == true { self?.closeHUD(); return nil }
            return event
        }
        monitor = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        let arguments = CommandLine.arguments
        let replayFlag = arguments.contains("--hotkey-replay-test") ? "--hotkey-replay-test" : "--replay-test"
        if let index = arguments.firstIndex(of: replayFlag), arguments.count > index + 2 {
            isReplayTest = true
            replayUsesBrowserFixture = replayFlag == "--hotkey-replay-test"
            if replayFlag == "--replay-test" { showPractice() } else { showSettings() }
            provider = "local"
            if arguments.contains("--small-model") { modelName = "qwen-0.6b-8bit" }
            replayReport = URL(fileURLWithPath: arguments[index + 2])
            do {
                replayPCM = try Self.readTestWAV(URL(fileURLWithPath: arguments[index + 1]))
                if replayFlag == "--replay-test" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.toggle() }
                } else {
                    setStatus("快捷键回放测试 · 不开启麦克风 · 辅助功能\(AXIsProcessTrusted() ? "已授权" : "未授权")")
                    if arguments.contains("--auto-start-test") {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.toggle() }
                    }
                }
            } catch { showError(error.localizedDescription) }
        }
        else if arguments.contains("--demo") { showPractice(); runDemo() }
        else { showSettings() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        writer?.stopWriting(); audio.stop(); cloud?.cancel(); engine.terminate()
        ClipboardPasteQueue.shared.restoreBeforeTermination()
        if let key = hotKey { UnregisterEventHotKey(key) }
        if let handler = hotKeyHandler { RemoveEventHandler(handler) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showSettings() }
        return true
    }

    var languageValue: String {
        switch defaults.integer(forKey: "language") { case 1: return "Chinese"; case 2: return "English"; default: return "" }
    }
    func setStatus(_ text: String) {
        statusLabel?.stringValue = text
        practiceStatus?.stringValue = text
        phaseItem?.title = text
    }
    func setPhase(_ phase: Phase) {
        self.phase = phase
        let active = phase != .idle
        statusItem.button?.image = NSImage(systemSymbolName: active ? "waveform.circle.fill" : "waveform", accessibilityDescription: "声流")
        statusItem.button?.contentTintColor = active ? .systemTeal : nil
        providerPopup?.isEnabled = !active; modelPopup?.isEnabled = !active; inputPopup?.isEnabled = !active
        writingCheckbox?.isEnabled = !active
        connectionButton?.isEnabled = !active
    }
    func registerHotkey() {
        var specification = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context = context else { return noErr }
            let owner = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { owner.toggle() }
            return noErr
        }, 1, &specification, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        let result = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey),
            EventHotKeyID(signature: 0x534C4955, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if result != noErr { setStatus("⌃⌥空格被其他应用占用，请从菜单启动，或释放此快捷键。") }
    }

    @objc func toggle() {
        if phase == .recording { stop(); return }
        if phase == .finishing { return } // Repeated stop must not discard the mutable tail or pending paste.
        if phase == .loading { cancel(); return }
        if focusAttempt != nil { focusAttempt = nil; setStatus("已取消准备。"); return }
        if isReplayTest && replayPCM == nil {
            showStartError("本次回放测试已结束。请退出并正常打开声流后再录音。"); return
        }
        let local = NSApp.isActive && practiceWindow?.isKeyWindow == true ? practiceText : nil
        if replayPCM != nil {
            let valid = replayUsesBrowserFixture ? TextWriter.isReplayFixtureFocused() : local != nil
            guard valid else {
                let message = "回放测试未开始：请保持指定测试输入框在前台。"
                reportReplayInterruption(message); replayPCM = nil
                showStartError(message); return
            }
        }
        if let local {
            do {
                let writer = TextWriter(); try writer.begin(local: local)
                start(with: writer)
            } catch { showStartError(error.localizedDescription) }
            return
        }
        guard AXIsProcessTrusted() else {
            showStartError("请在系统设置中允许声流使用辅助功能。更新应用后可能需要关闭再打开该权限。"); return
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid() else {
            showStartError("先点击要输入的文本框，再按 ⌃⌥空格。也可以打开练习本测试。"); return
        }
        let token = UUID(); focusAttempt = token
        TextWriter.prepareAccessibility(for: app.processIdentifier)
        setStatus("正在读取 \(app.localizedName ?? "当前应用") 的输入光标…")
        resolveTarget(pid: app.processIdentifier, token: token, attempt: 0)
    }
    func resolveTarget(pid: pid_t, token: UUID, attempt: Int) {
        // Yield to the target application's main loop after enabling Electron AX.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.focusAttempt == token, self.phase == .idle else { return }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                self.focusAttempt = nil; self.showStartError("焦点已切换，请在目标文本框中重新按快捷键。"); return
            }
            do {
                if self.replayPCM != nil && self.replayUsesBrowserFixture && !TextWriter.isReplayFixtureFocused() {
                    throw VoiceError.message("测试输入框已改变，回放未开始。")
                }
                let writer = TextWriter(); try writer.begin(expectedPID: pid,
                    preferCompatibility: self.writingEnabled || self.defaults.integer(forKey: "inputMode") == 0, allowFallback: attempt >= 3)
                self.focusAttempt = nil; self.start(with: writer)
            } catch {
                if attempt < 3 { self.resolveTarget(pid: pid, token: token, attempt: attempt + 1) }
                else { self.focusAttempt = nil; self.showStartError(error.localizedDescription) }
            }
        }
    }
    func showStartError(_ message: String) {
        if replayPCM != nil { reportReplayInterruption(message); replayPCM = nil }
        setStatus(message); hudTitle.stringValue = "尚未开始输入"; hudText.stringValue = message
        hudLevel.doubleValue = 0
        showHUD(); hideHUDAfter(10) // Keep the target input focused.
    }
    func start(with newWriter: TextWriter) {
        do {
            try newWriter.validate()
            writer?.stopWriting(); writer = newWriter
            if writingEnabled { newWriter.enableSentenceWriting() }
            newWriter.onInterruption = { [weak self] message in self?.pauseWriting(message) }
            recordingID = UUID().uuidString; finalText = ""; previewText = ""; pausedWriting = false
            pauseReason = nil; hud.hintField.toolTip = nil
            cleanupNotice = nil
            isPolishing = false
            firstStableSeconds = nil; stopRequestedAt = nil; finishingOutput = false; closeAfterFinish = false
            replayBeforeStop = nil
            accumulator = TranscriptAccumulator(); peakMemory = 0
            idleTimer?.invalidate(); deadline?.invalidate(); setPhase(.loading)
            hudTitle.stringValue = "准备中 · \(newWriter.destination)"
            hud.hintField.stringValue = "拖动浮窗可移动"
            hudText.stringValue = "麦克风开启后即可说话。"
            showHUD(); setStatus("准备识别…")
            if replayPCM != nil { prepareBackend(); return }
            let token = recordingID
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: prepareBackend()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    DispatchQueue.main.async {
                        guard let self = self, self.recordingID == token, self.phase == .loading else { return }
                        if granted { self.prepareBackend() } else { self.fail("麦克风未获授权。请在系统设置 → 隐私与安全性 → 麦克风中允许声流。") }
                    }
                }
            default: fail("麦克风未获授权。请在系统设置 → 隐私与安全性 → 麦克风中允许声流。")
            }
        } catch { showError(error.localizedDescription) }
    }

    func prepareBackend() {
        deadline = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in self?.fail("模型启动超时，请切换轻量模型后重试。") }
        if provider == "local" {
            do {
                if engine.ready && engine.model == modelName {
                    engine.send(["cmd": "start", "id": recordingID,
                                 "spellings": spellingTerms,
                                 "language": languageValue, "writing": writingEnabled,
                                 "can_revise": writer?.supportsRevision == true,
                                 "compatibility": writer?.isCompatibility == true])
                } else {
                    setStatus("正在加载本地模型…"); hudTitle.stringValue = "加载本地模型…"
                    try engine.launch(model: modelName)
                }
            } catch { fail(error.localizedDescription) }
        } else {
            engine.terminate()
            do {
                let config = cloudConfiguration()
                let connection = QwenConnection(); cloud = connection
                connection.onReady = { [weak self] in self?.beginCapture() }
                connection.onEvent = { [weak self] event in
                    guard let self = self else { return }
                    do {
                        if try self.accumulator.receive(event) { self.deliver(stable: self.accumulator.stable, preview: self.accumulator.preview, committed: self.accumulator.committed) }
                    } catch { self.fail(error.localizedDescription) }
                }
                connection.onFinished = { [weak self] in self?.finish() }
                connection.onError = { [weak self] error in self?.fail(error) }
                setStatus("正在连接千问 API…"); try connection.start(config)
            } catch { fail(error.localizedDescription) }
        }
    }
    func cloudConfiguration() -> CloudConfiguration {
        let language = languageValue == "Chinese" ? "zh" : languageValue == "English" ? "en" : ""
        return CloudConfiguration(workspace: defaults.string(forKey: "workspace") ?? "",
            region: defaults.integer(forKey: "region") == 0 ? .beijing : .singapore,
            language: language, apiKey: KeychainStore.load() ?? "")
    }
    func beginCapture() {
        guard phase == .loading else { return }
        do {
            try writer?.validate()
            if replayPCM == nil {
                guard !isReplayTest else { throw VoiceError.message("回放测试没有可用音频，未开启麦克风。") }
                try audio.start()
            }
            deadline?.invalidate(); deadline = nil
            started = Date(); setPhase(.recording)
            setStatus("正在输入 · \(writer?.destination ?? "") · ⌃⌥空格结束")
            hudTitle.stringValue = "正在聆听 · \(provider == "local" ? "本地" : "API")"
            hudText.stringValue = "开始说话，文字会陆续出现在输入框。"
            hud.hintField.stringValue = "⌃⌥空格结束 · 拖动可移动"
            if replayPCM != nil {
                setStatus("本地回放测试 · 合成语音 · 未开启麦克风")
                replayOffset = 0
                replayTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                    guard let self = self, self.phase == .recording, let pcm = self.replayPCM else { timer.invalidate(); return }
                    let end = min(self.replayOffset + 3200, pcm.count)
                    if self.replayOffset < end {
                        self.engine.send(["cmd": "audio", "id": self.recordingID, "pcm": pcm.subdata(in: self.replayOffset..<end).base64EncodedString()])
                        self.replayOffset = end
                    } else { timer.invalidate(); self.stop() }
                }
            }
        } catch { fail(error.localizedDescription) }
    }
    func handleLocal(_ event: [String: Any]) {
        guard event["id"] as? String == recordingID else { return }
        switch event["type"] as? String {
        case "started": beginCapture()
        case "polishing":
            guard phase == .recording || phase == .finishing else { return }
            isPolishing = true
            hud.hintField.stringValue = "正在本地整理句子…"
        case "transcript":
            guard phase == .recording || phase == .finishing else { return }
            isPolishing = false
            if let status = event["cleanup"] as? String {
                switch status {
                case "unavailable": cleanupNotice = "整理模型暂不可用 · 已保留原转写"
                case "timeout": cleanupNotice = "整理超时 · 已保留原转写"
                case "rejected": cleanupNotice = "整理结果改动了词语 · 已保留原转写"
                default: cleanupNotice = nil
                }
            }
            deliver(stable: event["stable"] as? String ?? "", preview: event["preview"] as? String ?? "", committed: event["committed"] as? String ?? "")
            if phase == .recording, event["endpoint"] as? String == "pause", !pausedWriting {
                hud.hintField.stringValue = cleanupNotice ?? (writer?.deliveryHint ?? "文字已识别 · 句末标点待定")
            }
        case "finished":
            guard phase == .finishing else { return }
            let text = event["text"] as? String ?? finalText
            deliver(stable: text, preview: text); finish()
        default: break
        }
    }
    func deliver(stable: String, preview: String, committed: String? = nil) {
        finalText = stable; previewText = preview
        if !stable.isEmpty && firstStableSeconds == nil { firstStableSeconds = Date().timeIntervalSince(started) }
        hud.setPreview(preview)
        if phase == .recording {
            hud.hintField.stringValue = cleanupNotice ?? (writer?.deliveryHint ?? (preview != stable ? "句尾确认中 · ⌃⌥空格补全并结束" : "⌃⌥空格结束 · 拖动可移动"))
        }
        guard !pausedWriting else { return }
        let output = writingEnabled && writer?.supportsRevision == true
            ? preview : (writer?.isCompatibility == true ? (committed ?? stable) : stable)
        do { try writer?.update(output) }
        catch { pauseWriting(error.localizedDescription) }
    }
    func pauseWriting(_ message: String) {
        guard !pausedWriting, phase != .idle else { return }
        pausedWriting = true; pauseReason = message; writer?.stopWriting()
        hudTitle.stringValue = "已停止写入 · 可复制完整识别结果"
        setStatus(message)
        if phase == .loading { cancel(); setStatus(message) }
        else if phase == .recording { stop() }
    }
    @objc func stop() {
        guard phase == .recording else { return }
        if replayReport != nil {
            replayBeforeStop = ["stable": finalText, "preview": previewText,
                                "editor_text": practiceText?.string ?? "", "paused_writing": pausedWriting]
        }
        replayTimer?.invalidate(); stopRequestedAt = Date()
        setPhase(.finishing); hudTitle.stringValue = pausedWriting ? "写入已暂停 · 正在保存识别结果" : "正在确认最后一句…"
        hud.hintField.stringValue = pausedWriting ? (pauseReason ?? "写入已暂停") : "正在补全句尾，请保持输入光标"
        hud.hintField.toolTip = pausedWriting ? pauseReason : nil
        deadline?.invalidate()
        deadline = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in self?.fail("最终识别超时，已停止。现有文字可以复制。") }
        let token = recordingID
        audio.finish { [weak self] in
            guard let self, self.recordingID == token, self.phase == .finishing else { return }
            // PCMDelivery schedules this after the final microphone callbacks.
            // LocalEngine's FIFO then puts every audio block before this stop.
            if self.provider == "local" { self.engine.send(["cmd": "stop", "id": token]) }
            else { self.cloud?.finish() }
        }
    }
    func finish() {
        guard phase == .finishing, !finishingOutput else { return }
        finishingOutput = true; audio.stop(); cloud = nil
        if !pausedWriting { hudTitle.stringValue = "正在写入最后一句…" }
        let token = recordingID
        guard let writer else { completeFinish(); return }
        writer.drain { [weak self] in
            guard let self, self.recordingID == token, self.phase == .finishing else { return }
            self.completeFinish()
        }
    }
    func completeFinish() {
        deadline?.invalidate(); deadline = nil
        setPhase(.idle)
        let unverified = writer?.hasUnverifiedDelivery == true
        let message = pausedWriting ? (pauseReason ?? "已暂停写入，可从菜单复制完整识别结果。") : "\(unverified ? "已发送，请确认输入框" : "已完成") · \(finalText.count) 字符 · 峰值 \(memory(peakMemory))"
        setStatus(message); hudTitle.stringValue = pausedWriting ? "输入已暂停" : (unverified ? "已发送 · 无法确认接收" : "已完成")
        hud.hintField.stringValue = pausedWriting ? message : (cleanupNotice ?? (unverified ? "输入框不支持回读 · 可从菜单复制全文" : "句尾已提交 · 拖动可移动"))
        hud.hintField.toolTip = pausedWriting ? message : nil
        if let output = replayReport {
            let result: [String: Any] = ["model": modelName, "text": finalText,
                "editor_text": practiceText?.string ?? "", "paused_writing": pausedWriting,
                "pause_reason": pauseReason ?? "",
                "destination": writer?.destination ?? "",
                "delivery_mode": writer?.isCompatibility == true ? "clipboard_phrases" : "tracked_text",
                "paste_submitted_characters": writer?.pastedCharacters ?? 0,
                "target_matches_expected": writer?.isCompatibility == true ? NSNull() : (writer?.matchesExpectedTextForTesting() ?? false) as Any,
                "native_plus_worker_peak_footprint_bytes": peakMemory,
                "first_stable_seconds": firstStableSeconds ?? -1,
                "finish_latency_seconds": stopRequestedAt.map { Date().timeIntervalSince($0) } ?? -1,
                "before_stop": replayBeforeStop ?? [:],
                "sample_kind": "synthetic bilingual speech; not an accuracy benchmark",
                "microphone_used": false]
            if let bytes = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) { try? bytes.write(to: output) }
            replayReport = nil; replayPCM = nil
        }
        if previewText.isEmpty { hudText.stringValue = "没有识别到语音。" }
        hudLevel.doubleValue = 0
        if closeAfterFinish && !pausedWriting { hudGeneration = UUID(); hud.orderOut(nil) }
        else { hideHUDAfter(pausedWriting ? 10 : 3) }
        scheduleUnload()
    }
    @objc func closeHUD() {
        if phase == .recording || phase == .finishing {
            closeAfterFinish = true
            if phase == .recording { stop() }
            // Keep a short finishing status visible until the final paste has
            // drained. Closing is completion, not cancellation of recognized text.
            return
        }
        if phase == .loading || focusAttempt != nil { cancel() }
        hudGeneration = UUID(); hud.orderOut(nil)
    }
    @objc func cancel() {
        focusAttempt = nil; writer?.stopWriting()
        replayTimer?.invalidate(); replayPCM = nil
        audio.stop(); cloud?.cancel(); cloud = nil
        engine.send(["cmd": "cancel"])
        if phase == .loading { engine.terminate() }
        deadline?.invalidate(); recordingID = UUID().uuidString
        setPhase(.idle); hud.orderOut(nil); setStatus("已停止。已经写入的文字保留。")
        reportReplayInterruption("cancelled")
        scheduleUnload()
    }
    func reportReplayInterruption(_ reason: String) {
        guard let output = replayReport else { return }
        let report: [String: Any] = ["interrupted": reason, "microphone_used": false,
            "phase_idle": phase == .idle, "hud_visible": hud.isVisible,
            "editor_text": practiceText?.string ?? "", "paste_submitted_characters": writer?.pastedCharacters ?? 0]
        if let bytes = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? bytes.write(to: output) }
        replayReport = nil
    }
    func fail(_ message: String) {
        focusAttempt = nil; writer?.stopWriting()
        replayTimer?.invalidate(); replayPCM = nil
        audio.stop(); cloud?.cancel(); cloud = nil
        deadline?.invalidate(); deadline = nil
        engine.terminate(); recordingID = UUID().uuidString
        setPhase(.idle); hudTitle?.stringValue = "需要处理"; hudText?.stringValue = message
        setStatus(message); hudLevel.doubleValue = 0; showHUD(); hideHUDAfter(10)
        reportReplayInterruption(message)
    }
    func scheduleUnload() {
        idleTimer?.invalidate()
        let seconds = defaults.integer(forKey: "idleDelay") == 1 ? 300.0 : 30.0
        idleTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self = self, self.phase == .idle else { return }; self.engine.terminate()
        }
    }
    @objc func releaseModel() { focusAttempt = nil; if phase != .idle { cancel() }; engine.terminate(); setStatus("模型已释放，下次输入时重新加载。") }

    func poll() {
        accessibilityButton?.title = AXIsProcessTrusted() ? "辅助功能已授权" : "授权辅助功能"
        let appMemory = Self.footprint(getpid())
        let workerMemory = engine.pid.map(Self.footprint) ?? 0
        let total = appMemory + workerMemory
        peakMemory = max(peakMemory, total)
        memoryLabel?.stringValue = "当前 \(memory(total))  ·  本次峰值 \(memory(peakMemory))  ·  预算约 5 GB"
        if total > 4_800_000_000, engine.pid != nil {
            fail("总内存接近 5 GB，已停止并释放模型。请切换到 0.6B 轻量模型。"); return
        }
        if phase == .recording {
            if Date().timeIntervalSince(started) >= 600 { stop(); return }
            do { try writer?.validate() }
            catch { pauseWriting(error.localizedDescription) }
        }
        if (phase == .recording || phase == .finishing), !pausedWriting, let hint = writer?.deliveryHint {
            hud.hintField.stringValue = isPolishing ? "正在本地整理句子…" : (cleanupNotice ?? hint)
        }
    }
    static func footprint(_ pid: pid_t) -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : 0
    }
    func memory(_ bytes: UInt64) -> String { String(format: "%.2f GB", Double(bytes) / 1_000_000_000) }

    @objc func saveSettings() {
        guard phase == .idle else { setStatus("请先结束录音，再修改设置。"); return }
        provider = providerPopup.indexOfSelectedItem == 0 ? "local" : "cloud"
        modelName = modelPopup.indexOfSelectedItem == 0 ? "qwen-1.7b-8bit" : "qwen-0.6b-8bit"
        defaults.set(provider, forKey: "provider"); defaults.set(modelName, forKey: "model")
        defaults.set(languagePopup.indexOfSelectedItem, forKey: "language")
        defaults.set(vocabulary.stringValue, forKey: "spellingTerms")
        defaults.set(workspace.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "workspace")
        defaults.set(regionPopup.indexOfSelectedItem, forKey: "region")
        defaults.set(idlePopup.indexOfSelectedItem, forKey: "idleDelay")
        defaults.set(inputPopup.indexOfSelectedItem, forKey: "inputMode")
        defaults.set(writingCheckbox.state == .on, forKey: "sentenceWriting")
        do {
            let value = apiKey.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { try KeychainStore.save(value); apiKey.stringValue = ""; keyStatus.stringValue = "API Key 已存入系统钥匙串" }
            if engine.model != modelName || provider == "cloud" { engine.terminate() }
            updateProviderVisibility(); setStatus("设置已保存。点击输入框，按 ⌃⌥空格开始。")
        } catch { showError(error.localizedDescription) }
    }
    @objc func providerChanged() { updateProviderVisibility() }
    func updateProviderVisibility() {
        let local = providerPopup.indexOfSelectedItem == 0
        localGroup.isHidden = !local; cloudGroup.isHidden = local; vocabularyGroup.isHidden = !local
    }
    @objc func forgetKey() {
        do { try KeychainStore.delete(); apiKey.stringValue = ""; keyStatus.stringValue = "未保存 API Key" }
        catch { showError(error.localizedDescription) }
    }
    @objc func requestMic() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async { self?.setStatus(granted ? "麦克风已授权。" : "请在系统设置中开启麦克风权限。") }
        }
    }
    @objc func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc func showSettings() { settingsWindow.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func copyLatest() {
        let text = previewText.isEmpty ? finalText : previewText
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        setStatus("最近识别结果已复制。")
    }
    @objc func helpKey() { NSWorkspace.shared.open(URL(string: "https://help.aliyun.com/zh/model-studio/get-api-key")!) }
    func showError(_ text: String) {
        setStatus(text)
        let alert = NSAlert(); alert.messageText = "声流"; alert.informativeText = text; alert.addButton(withTitle: "好")
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "声流")
        statusMenu = NSMenu()
        phaseItem = NSMenuItem(title: "声流 · 就绪", action: nil, keyEquivalent: ""); statusMenu.addItem(phaseItem)
        statusMenu.addItem(.separator())
        for (title, action) in [("开始 / 结束输入   ⌃⌥空格", #selector(toggle)), ("停止并保留文字", #selector(cancel)),
            ("打开练习本", #selector(showPractice)), ("复制最近识别结果", #selector(copyLatest)),
            ("设置…", #selector(showSettings)), ("立即释放模型内存", #selector(releaseModel)), ("退出声流", #selector(quit))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; statusMenu.addItem(item)
        }
        statusItem.menu = statusMenu
        let main = NSMenu(), app = NSMenuItem(); main.addItem(app)
        let appMenu = NSMenu(); app.submenu = appMenu
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ","); settingsItem.target = self; appMenu.addItem(settingsItem)
        let practiceItem = NSMenuItem(title: "打开练习本", action: #selector(showPractice), keyEquivalent: "n"); practiceItem.target = self; appMenu.addItem(practiceItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出声流", action: #selector(quit), keyEquivalent: "q"); quitItem.target = self; appMenu.addItem(quitItem)
        let edit = NSMenuItem(); edit.submenu = NSMenu(title: "编辑")
        for (title, action, key) in [("撤销", Selector(("undo:")), "z"), ("剪切", #selector(NSText.cut(_:)), "x"),
            ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.submenu?.addItem(NSMenuItem(title: title, action: action, keyEquivalent: key))
        }
        main.addItem(edit); NSApp.mainMenu = main
    }

    func label(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor) -> NSTextField {
        let value = NSTextField(wrappingLabelWithString: text); value.font = .systemFont(ofSize: size); value.textColor = color
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); return value
    }
    func button(_ title: String, _ action: Selector) -> NSButton { NSButton(title: title, target: self, action: action) }
    func stack(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let result = NSStackView(views: views); result.orientation = .vertical; result.alignment = .leading; result.spacing = spacing
        for view in views { view.translatesAutoresizingMaskIntoConstraints = false }
        return result
    }
    func row(_ views: [NSView]) -> NSStackView {
        let result = NSStackView(views: views); result.orientation = .horizontal; result.alignment = .centerY; result.spacing = 10; return result
    }
    func field(_ placeholder: String, value: String = "") -> NSTextField {
        let result = NSTextField(string: value); result.placeholderString = placeholder; result.font = .systemFont(ofSize: 13)
        result.widthAnchor.constraint(equalToConstant: 490).isActive = true; return result
    }
    func card(_ title: String, _ children: [NSView]) -> NSView {
        let box = NSView(); box.wantsLayer = true
        box.layer?.cornerRadius = 12; box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        let heading = label(title, size: 13); heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let inner = stack([heading] + children); box.addSubview(inner)
        inner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -14)])
        return box
    }
    func setupSettings() {
        settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 875),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        settingsWindow.title = "声流 · 设置"; settingsWindow.isReleasedWhenClosed = false; settingsWindow.center()
        let title = label("声流", size: 30); title.font = .systemFont(ofSize: 30, weight: .semibold)
        let intro = label("边说边输入，在你正在用的应用里。", size: 14, color: .secondaryLabelColor)
        providerPopup = NSPopUpButton(); providerPopup.addItems(withTitles: ["本地识别 · 完全离线", "千问实时 API · 联网"])
        providerPopup.selectItem(at: provider == "local" ? 0 : 1); providerPopup.target = self; providerPopup.action = #selector(providerChanged)
        modelPopup = NSPopUpButton(); modelPopup.addItems(withTitles: ["Qwen3-ASR 1.7B · 8-bit · 准确优先", "Qwen3-ASR 0.6B · 8-bit · 轻量"])
        modelPopup.selectItem(at: modelName.contains("1.7") ? 0 : 1)
        idlePopup = NSPopUpButton(); idlePopup.addItems(withTitles: ["空闲 30 秒后释放模型", "空闲 5 分钟后释放模型"]); idlePopup.selectItem(at: defaults.integer(forKey: "idleDelay"))
        writingCheckbox = NSButton(checkboxWithTitle: "本地句子整理", target: nil, action: nil)
        writingCheckbox.state = (defaults.object(forKey: "sentenceWriting") as? Bool ?? true) ? .on : .off
        localGroup = stack([modelPopup, idlePopup, writingCheckbox,
            label("整理标点、大小写和重复词。外部输入框在停顿整理后写入。", size: 11, color: .secondaryLabelColor),
            label("音频与文字在本机处理，结束后丢弃。", color: .secondaryLabelColor)])
        workspace = field("百炼工作空间 ID", value: defaults.string(forKey: "workspace") ?? "")
        regionPopup = NSPopUpButton(); regionPopup.addItems(withTitles: ["中国北京", "新加坡"]); regionPopup.selectItem(at: defaults.integer(forKey: "region"))
        apiKey = NSSecureTextField(); apiKey.placeholderString = "API Key · 留空保留已保存的 Key"; apiKey.widthAnchor.constraint(equalToConstant: 490).isActive = true
        keyStatus = label("API Key 仅保存在系统钥匙串", size: 11, color: .secondaryLabelColor)
        cloudGroup = stack([row([label("服务地域"), regionPopup]), workspace, apiKey,
            row([keyStatus, button("删除 Key", #selector(forgetKey)), button("获取 Key", #selector(helpKey))]),
            label("此模式将录音发送给阿里云，按音频时长计费。本地故障不会自动切换到云端。", size: 12, color: .secondaryLabelColor)])
        languagePopup = NSPopUpButton(); languagePopup.addItems(withTitles: ["自动 · 中英混合", "中文为主", "English"]); languagePopup.selectItem(at: defaults.integer(forKey: "language"))
        vocabulary = field("例如 AdaptGuard，多个英文名用空格分隔", value: spellingTerms)
        vocabularyGroup = stack([label("英文专名拼写（可选）", size: 12), vocabulary,
            label("校正识别结果中的专名拼写和已知误听。留空可关闭。", size: 11, color: .secondaryLabelColor)])
        let recognition = card("识别方式", [providerPopup, localGroup, cloudGroup, row([label("语言"), languagePopup]), vocabularyGroup])
        inputPopup = NSPopUpButton(); inputPopup.addItems(withTitles: ["通用兼容 · 流式输入（推荐）", "光标跟踪 · 逐字更新"])
        inputPopup.selectItem(at: defaults.integer(forKey: "inputMode"))
        accessibilityButton = button("授权辅助功能", #selector(requestAccessibility))
        let use = card("使用", [label("⌃ Control + ⌥ Option + 空格", size: 18), inputPopup,
            label("点击文本框，按一次开始，再按一次结束。句尾在浮窗中预览，已确认文字持续写入；滚动可继续，点击、打字或切换应用后停止。浮窗 × 可停止并关闭。", color: .secondaryLabelColor),
            row([button("打开练习本", #selector(showPractice)), button("授权麦克风", #selector(requestMic)), accessibilityButton])])
        memoryLabel = label("尚未加载模型 · 预算约 5 GB", size: 12, color: .secondaryLabelColor)
        statusLabel = label("就绪。首次使用请完成麦克风和辅助功能授权。", size: 12, color: .secondaryLabelColor)
        connectionButton = button("保存设置", #selector(saveSettings)); connectionButton.bezelStyle = .rounded
        let contents = stack([title, intro, recognition, use, memoryLabel, statusLabel,
            row([connectionButton, button("释放模型内存", #selector(releaseModel))])], spacing: 15)
        let container = NSView(); settingsWindow.contentView = container; container.addSubview(contents)
        contents.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([contents.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 28),
            contents.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -28),
            contents.topAnchor.constraint(equalTo: container.topAnchor, constant: 24)])
        recognition.widthAnchor.constraint(equalTo: contents.widthAnchor).isActive = true
        use.widthAnchor.constraint(equalTo: contents.widthAnchor).isActive = true
        updateProviderVisibility()
    }
    func setupHUD() {
        hud = DictationHUD(defaults: defaults, target: self,
                           closeAction: #selector(closeHUD), finishAction: #selector(stop))
        hudTitle = hud.titleField; hudText = hud.textField; hudLevel = hud.meter
    }
    func showHUD() {
        guard hud != nil else { return }
        hudGeneration = UUID(); hud.present()
    }
    func hideHUDAfter(_ seconds: TimeInterval) {
        let token = hudGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.hudGeneration == token, self.phase == .idle else { return }
            self.hud.orderOut(nil)
        }
    }
    @objc func showPractice() {
        if practiceWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "声流 · 练习本"; window.isReleasedWhenClosed = false; window.center()
            let view = NSView(); window.contentView = view
            let help = label("在下面点击，按 ⌃⌥空格开始说话。再按一次结束。", size: 14)
            practiceStatus = label("这里的文字不会自动保存；需要时可复制。", size: 12, color: .secondaryLabelColor)
            let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 650, height: 320))
            text.isRichText = false; text.font = .systemFont(ofSize: 19); text.isAutomaticQuoteSubstitutionEnabled = false
            text.isAutomaticDashSubstitutionEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
            text.textContainerInset = NSSize(width: 14, height: 14); text.isVerticallyResizable = true; text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
            scroll.documentView = text
            for element in [help, practiceStatus!, scroll] { view.addSubview(element); element.translatesAutoresizingMaskIntoConstraints = false }
            NSLayoutConstraint.activate([help.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22), help.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
                scroll.topAnchor.constraint(equalTo: help.bottomAnchor, constant: 18), scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
                scroll.bottomAnchor.constraint(equalTo: practiceStatus!.topAnchor, constant: -14), practiceStatus!.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22), practiceStatus!.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22), practiceStatus!.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18)])
            practiceWindow = window; practiceText = text
        }
        practiceWindow?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); practiceWindow?.makeFirstResponder(practiceText)
    }
    func runDemo() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, let text = self.practiceText else { return }
            do {
                text.string = ""; let writer = TextWriter(); try writer.begin(local: text)
                self.setStatus("界面演示 · 未录音，也没有调用识别模型")
                self.hudTitle.stringValue = "界面演示 · 未录音"; self.showHUD()
                let samples = ["我想测试", "我想测试一下 API", "我想测试一下 API 的 streaming", "我想测试一下 API 的 streaming input，中英混合也能输入。"]
                for (index, sample) in samples.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.7) { [weak self] in
                        try? writer.update(sample); self?.hud.setPreview(sample)
                    }
                }
            } catch { self.showError(error.localizedDescription) }
        }
    }
    static func readTestWAV(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        guard data.count > 44, String(data: data[0..<4], encoding: .ascii) == "RIFF",
              String(data: data[8..<12], encoding: .ascii) == "WAVE" else { throw VoiceError.message("测试文件不是 WAV。") }
        func number(_ offset: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | Int(data[offset + $1]) << ($1 * 8) }
        }
        var offset = 12; var validFormat = false
        while offset + 8 <= data.count {
            let name = String(data: data[offset..<offset+4], encoding: .ascii)
            let length = number(offset + 4, 4); let start = offset + 8
            guard length <= data.count - start else { break }
            if name == "fmt ", length >= 16 {
                validFormat = number(start, 2) == 1 && number(start+2, 2) == 1 && number(start+4, 4) == 16000 && number(start+14, 2) == 16
            }
            if name == "data", validFormat { return data.subdata(in: start..<start+length) }
            offset = start + length + length % 2
        }
        throw VoiceError.message("测试文件需为 16 kHz、16-bit、单声道 PCM WAV。")
    }
}

@main
struct Launcher {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
