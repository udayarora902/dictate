// Dictate: hold a hotkey, talk, release -> local faster-whisper transcribes and pastes into the focused app.
// This native process is what stays running (menu bar, hotkey, mic, paste). The model runs in transcriber.py,
// started on demand and stopped after an idle timeout so its memory goes back to the system.
// Build: ./setup.sh compiles this file with swiftc into Dictate.app and bundles a copy of transcriber.py next to it.
// Protocol: the app writes one JSON line per message to the model process's stdin (raw float32 samples follow each
// "audio" line) and reads JSON reply lines from its stdout. The message list is at the top of transcriber.py.

import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement

// The project folder, written into Info.plist by setup.sh: config.json and .venv are read from there.
let home = URL(fileURLWithPath: Bundle.main.object(forInfoDictionaryKey: "DictateHome") as! String)
let configURL = home.appendingPathComponent("config.json")
// Read by transcriber.py itself, so editing it never needs a message over the pipe.
let wordsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Dictate/words.txt")
// Written to words.txt the first time "Custom words…" is opened and the file doesn't exist yet.
let starterWords = """
    # Dictate custom words: one per line (names, brands, jargon). Lines starting with # are ignored.
    LaFetch
    GoKwik
    Supabase
    Antigravity
    Claude

    """
// One log for both processes: the model process's stderr is pointed here too. Emptied at launch once over 1 MB.
let logHandle: FileHandle = {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Dictate.log")
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 1_000_000 {
        try? Data().write(to: url)  // keep the log from growing forever
    }
    let h = try! FileHandle(forWritingTo: url)
    h.seekToEndOfFile()
    return h
}()
func log(_ s: String) { logHandle.write(("[dictate] " + s + "\n").data(using: .utf8)!) }

let protocolVersion = 3  // must match PROTOCOL in transcriber.py; setup.sh bundles both together
// Menu entries: (title shown, value saved in config.json and sent to the model process).
let models = ["tiny", "base", "small", "medium", "large-v3-turbo"]
let languages: [(String, String?)] = [("Auto-detect (English or Hindi)", nil), ("English (India)", "en-IN"),
                                      ("English (US)", "en"), ("Hindi", "hi")]
let hindiScripts = [("English letters (Hinglish)", "latin"), ("Devanagari (हिंदी)", "devanagari")]
let devices = [("CPU — least memory", "cpu"), ("GPU — fastest", "mps")]
let keepOptions: [(String, Double)] = [("1 minute", 1), ("5 minutes", 5), ("30 minutes", 30), ("Always", 0)]
// Device-dependent modifier flag bits, so left/right variants can be told apart.
let modifierMasks: [Int64: UInt64] = [59: 0x1, 62: 0x2000, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 63: 0x800000]
// Names shown in the menu; any other key appears as "Key <code>".
let keyNames: [Int64: String] = [59: "Left Control", 62: "Right Control", 56: "Left Shift", 60: "Right Shift",
    55: "Left Command", 54: "Right Command", 58: "Left Option", 61: "Right Option", 63: "Fn",
    122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
    101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15"]

/// Value type on purpose: the worker gets an immutable snapshot, so menu changes can't race with it.
struct Config {
    var hotkey: Int64 = 59          // Left Control
    var model = "small"
    var language: String? = "en"    // nil = auto-detect (English or Hindi)
    var hindi = "latin"             // how Hindi is written: "latin" (Hinglish) or "devanagari"
    var device = "cpu"              // "cpu" (int8, least RAM) or "mps" (Apple GPU, fastest)
    var submit = true               // press Return after pasting
    var live = false                // "Type while speaking": type each phrase as soon as it's transcribed
    var keepMinutes: Double = 5     // model process exits after this much idle time; 0 = always loaded

    /// Starts from the defaults above and overrides each field found in config.json. A missing or unreadable file
    /// just leaves the defaults; nothing is written until a setting is changed from the menu (see save()).
    init() {
        guard let data = try? Data(contentsOf: configURL),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        hotkey = (d["hotkey_keycode"] as? NSNumber)?.int64Value ?? hotkey
        model = ((d["model"] as? String) ?? model).replacingOccurrences(of: ".en", with: "")
        if d.keys.contains("language") { language = d["language"] as? String }
        if !languages.contains(where: { $0.1 == language }) { language = nil }  // a language no longer offered
        hindi = d["hindi_script"] as? String ?? hindi
        device = d["device"] as? String ?? device
        submit = d["submit"] as? Bool ?? submit
        live = d["live_typing"] as? Bool ?? live
        keepMinutes = (d["keep_loaded_minutes"] as? NSNumber)?.doubleValue ?? keepMinutes
    }

    /// Writes every field on each menu change. Write errors are ignored.
    func save() {
        let d: [String: Any] = ["hotkey_keycode": hotkey, "model": model, "language": language ?? NSNull(),
                                "hindi_script": hindi, "device": device, "submit": submit, "live_typing": live, "keep_loaded_minutes": keepMinutes]
        try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]).write(to: configURL)
    }

    /// English gets the more accurate English-only weights; anything else needs a multilingual model.
    var modelName: String {
        language == "en" && ["tiny", "base", "small", "medium"].contains(model) ? model + ".en" : model
    }
}

/// idle -> recording (hotkey down) -> transcribing (hotkey up) -> idle. Read and written on the work queue.
enum State { case idle, recording, transcribing }

/// The whole app: menu, global keyboard hook, microphone, model process and pasting. The main thread owns the
/// menu and the event tap; `work` runs start/stop/cancel; pipeQueue, readQueue and typeQueue are described below.
final class App: NSObject, NSApplicationDelegate {
    var cfg = Config()  // main thread only
    let work = DispatchQueue(label: "dictate.work")  // serializes audio + model work
    var statusItem: NSStatusItem!
    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let hotkeyItem = NSMenuItem(title: "", action: #selector(captureHotkey), keyEquivalent: "")
    let submitItem = NSMenuItem(title: "Submit (press Return) on release", action: #selector(toggleSubmit), keyEquivalent: "")
    let liveItem = NSMenuItem(title: "Type while speaking", action: #selector(toggleLive), keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
    let wordsItem = NSMenuItem(title: "Custom words…", action: #selector(openWords), keyEquivalent: "")
    var submenus: [String: NSMenu] = [:]

    // main thread
    var tap: CFMachPort?
    var keyDown = false
    var capturing = false
    var permissionTimer: Timer?
    // work queue
    var state = State.idle
    // One engine, kept prepared but not running between presses: starting it is ~170 ms instead of ~240 ms
    // (or ~2.5 s on the first press after launch) for a new one, and the mic indicator stays off while idle.
    var engine: AVAudioEngine?
    var engineObserver: NSObjectProtocol?
    var rate = 48000.0  // the current engine's input rate
    // The model process and its pipes; nil while it isn't running.
    var proc: Process?
    var procIn: FileHandle?
    var procOut: FileHandle?
    var outBuf = Data()  // bytes read from the model process but not consumed yet
    // Audio is streamed to the model process in 0.5 s blocks while you talk, so it can transcribe finished
    // phrases before you let go. Every write to the process goes through pipeQueue, in order, so a slow
    // process never blocks the audio thread or the work queue.
    let pipeQueue = DispatchQueue(label: "dictate.pipe")
    let blockLock = NSLock()  // guards block, sent and target (audio thread and work queue)
    var block: [Float] = []
    var sent = 0
    var target: FileHandle?  // where the tap streams audio; nil when not recording
    // Pending idle exit of the model process, cancelled when a new dictation starts.
    var unloadItem: DispatchWorkItem?
    // Numbers each dictation, so late partials from an earlier one are never typed.
    var dictationID = 0
    // Live typing: during a live dictation readQueue reads the model's replies (only it touches outBuf then),
    // and every keystroke goes out on typeQueue, in order. The state below belongs to typeQueue.
    let readQueue = DispatchQueue(label: "dictate.read")
    var handoff: String?  // readQueue: the first reply that wasn't a partial, for stop()
    let typeQueue = DispatchQueue(label: "dictate.type")
    var liveID = 0        // the dictation partials are typed for; 0 = none
    var liveApp: pid_t?   // the app that was frontmost at the start; nil once the focus moved
    var typed = false     // something was typed already, so the next chunk starts with a space
    var untyped: [String] = []  // partials that arrived after the focus moved; pasted on release

    /// Asks for Microphone and Accessibility. Without Accessibility the event tap can't be created, so it retries every
    /// second and the menu shows ⚠️ until it works. With "Always" keep-in-memory, the model is loaded right away.
    func applicationDidFinishLaunching(_ n: Notification) {
        signal(SIGPIPE, SIG_IGN)  // a dead model process must not kill us
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        refreshMenu()
        AVCaptureDevice.requestAccess(for: .audio) { ok in if ok { self.work.async { _ = self.prepareEngine() } } }
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        if !installTap() {
            log("waiting for Accessibility permission")
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
                if self?.installTap() == true { t.invalidate(); self?.showState(.idle) }
            }
        }
        showState(.idle)
        let s = cfg
        if s.keepMinutes == 0 { work.async { self.load(s) } }
    }

    // MARK: menu
    /// Built once at launch; refreshMenu() updates the checkmarks and titles afterwards.
    func buildMenu() {
        let menu = NSMenu()
        menu.addItem(statusLine)
        menu.addItem(.separator())
        for item in [hotkeyItem, submitItem, liveItem] { item.target = self; menu.addItem(item) }
        addSubmenu(menu, "Language", languages.map { ($0.0, $0.1 as Any) }, #selector(chooseLanguage))
        wordsItem.target = self
        menu.addItem(wordsItem)
        addSubmenu(menu, "Write Hindi in", hindiScripts.map { ($0.0, $0.1 as Any) }, #selector(chooseHindi))
        addSubmenu(menu, "Model", models.map { ($0, $0 as Any) }, #selector(chooseModel))
        addSubmenu(menu, "Processor", devices.map { ($0.0, $0.1 as Any) }, #selector(chooseDevice))
        addSubmenu(menu, "Keep model in memory", keepOptions.map { ($0.0, $0.1 as Any) }, #selector(chooseKeep))
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    /// Each option keeps its value in representedObject; submenus are kept by title so refreshMenu() can find them.
    func addSubmenu(_ menu: NSMenu, _ title: String, _ options: [(String, Any)], _ action: Selector) {
        let sub = NSMenu()
        for (name, value) in options {
            let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = value
            sub.addItem(item)
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = sub
        menu.addItem(parent)
        submenus[title] = sub
    }

    /// Syncs the checkmarks and the hotkey title with cfg.
    func refreshMenu() {
        hotkeyItem.title = "Hotkey: \(keyNames[cfg.hotkey] ?? "Key \(cfg.hotkey)") (click to change)"
        submitItem.state = cfg.submit ? .on : .off
        liveItem.state = cfg.live ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let current: [String: (Any?) -> Bool] = [
            "Language": { ($0 as? String) == self.cfg.language }, "Model": { ($0 as? String) == self.cfg.model },
            "Write Hindi in": { ($0 as? String) == self.cfg.hindi },
            "Processor": { ($0 as? String) == self.cfg.device }, "Keep model in memory": { ($0 as? Double) == self.cfg.keepMinutes }]
        for (title, isOn) in current {
            for item in submenus[title]!.items { item.state = isOn(item.representedObject) ? .on : .off }
        }
    }

    /// Saves and refreshes the menu; `reload` asks an already running, idle model process to load the new model/device.
    func changed(reload: Bool) {
        cfg.save()
        refreshMenu()
        let s = cfg
        // While dictating, the next "begin" carries the new settings instead.
        if reload { work.async { if self.proc != nil && self.state == .idle { self.load(s) } } }
    }

    // Menu actions (main thread). Model, processor, and a language change that swaps weights trigger a reload.
    @objc func captureHotkey() { capturing = true; showState(state) }
    @objc func toggleSubmit() { cfg.submit.toggle(); changed(reload: false) }
    @objc func toggleLive() { cfg.live.toggle(); changed(reload: false) }
    @objc func chooseModel(_ i: NSMenuItem) { cfg.model = i.representedObject as! String; changed(reload: true) }
    @objc func chooseDevice(_ i: NSMenuItem) { cfg.device = i.representedObject as! String; changed(reload: true) }
    @objc func chooseHindi(_ i: NSMenuItem) { cfg.hindi = i.representedObject as! String; changed(reload: false) }
    @objc func chooseLanguage(_ i: NSMenuItem) {
        let before = cfg.modelName
        cfg.language = i.representedObject as? String
        changed(reload: cfg.modelName != before)  // switching between English-only and multilingual weights
    }
    @objc func chooseKeep(_ i: NSMenuItem) {
        cfg.keepMinutes = i.representedObject as! Double
        changed(reload: false)
        let s = cfg
        work.async { s.keepMinutes == 0 ? self.load(s) : self.scheduleUnload(s) }
    }
    /// Creates words.txt with the starter terms if it's missing, then opens it with the default app for .txt files.
    @objc func openWords() {
        if !FileManager.default.fileExists(atPath: wordsURL.path) {
            do {
                try FileManager.default.createDirectory(at: wordsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try starterWords.write(to: wordsURL, atomically: true, encoding: .utf8)
            } catch { log("can't create words.txt: \(error)"); return }
        }
        NSWorkspace.shared.open(wordsURL)
    }
    /// "Start at login" uses SMAppService (macOS 13+), which registers this app bundle itself as a login item.
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { log("login item: \(error)") }
        refreshMenu()
    }

    /// Menu bar icon and status line. Hotkey capture and missing Accessibility take priority over the dictation state.
    func showState(_ s: State) {
        DispatchQueue.main.async {
            let (icon, text): (String, String)
            if self.capturing { (icon, text) = ("⌨️", "Press the new hotkey…") }
            else if self.tap == nil { (icon, text) = ("⚠️", "Grant Accessibility permission, then wait") }
            else {
                switch s {
                case .idle: (icon, text) = ("🎙", "Ready — hold hotkey to talk")
                case .recording: (icon, text) = ("🔴", "Listening…")
                case .transcribing: (icon, text) = ("✍️", "Transcribing…")
                }
            }
            self.statusItem.button?.title = icon
            self.statusLine.title = text
        }
    }

    // MARK: keyboard
    /// Global event tap on keys, modifier changes and mouse clicks. Returns false until Accessibility is granted.
    func installTap() -> Bool {
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            .reduce(0) { $0 | (1 << $1.rawValue) }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask), callback: { _, type, event, _ in
                                            app.handle(type, event)
                                        }, userInfo: nil) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        log("keyboard hook active")
        return true
    }

    /// Event tap callback, on the main thread. Hotkey down -> start, hotkey up -> stop. Any other key or a mouse click
    /// while the hotkey is held cancels, so shortcuts like Ctrl+C still work. Returning nil swallows the event.
    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        // macOS disables a tap that is too slow or interrupted by user input; turn it back on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        }
        // Our own typing and paste: without this, a chunk typed while the hotkey is held would count as a shortcut.
        if event.getIntegerValueField(.eventSourceUserData) == syntheticTag { return pass }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            // Hotkey held for a click (e.g. Ctrl-click = right click): don't dictate.
            if keyDown { keyDown = false; let s = cfg; work.async { self.cancel(s) } }
            return pass
        }
        let keycode = event.getIntegerValueField(.keyboardEventKeycode)
        let isModifier: Bool, down: Bool
        // Modifiers arrive only as flagsChanged; the device-dependent bit says whether this key went down or up.
        if type == .flagsChanged {
            guard let mask = modifierMasks[keycode] else { return pass }
            isModifier = true
            down = event.flags.rawValue & mask != 0
        } else {
            isModifier = false
            down = type == .keyDown
            // Key repeat of a held non-modifier hotkey (e.g. an F-key) is swallowed so it doesn't reach the app.
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return keycode == cfg.hotkey && !capturing ? nil : pass
            }
        }

        // "Hotkey (click to change)" was clicked: the next key pressed becomes the hotkey.
        if capturing {
            guard down else { return pass }
            capturing = false
            cfg.hotkey = keycode
            cfg.save()
            refreshMenu()
            showState(.idle)
            return isModifier ? pass : nil
        }
        if keycode != cfg.hotkey {
            // Hotkey used as part of a shortcut (e.g. Ctrl+C): don't dictate.
            if down && keyDown { keyDown = false; let s = cfg; work.async { self.cancel(s) } }
            return pass
        }
        let s = cfg
        if down && !keyDown { keyDown = true; work.async { self.start(s) } }
        else if !down && keyDown { keyDown = false; work.async { self.stop(s) } }
        return isModifier ? pass : nil  // swallow non-modifier hotkeys like F5
    }

    // MARK: audio (work queue)
    func setState(_ s: State) { state = s; showState(s) }

    /// The prepared engine, built (tap installed, prepare()d, not started) if there's none or the input rate changed.
    func prepareEngine() -> AVAudioEngine? {
        if let e = engine, e.inputNode.outputFormat(forBus: 0).sampleRate == rate { return e }
        discardEngine()
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { log("no microphone available"); return nil }
        rate = format.sampleRate
        let blockSize = Int(rate / 2)
        let maxSamples = Int(rate * 600)  // 10 min cap so a stuck key can't run forever
        // Runs on the audio thread: collects samples (first channel only) and hands each full 0.5 s block to the pipe.
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buf, _ in
            guard let self, let ch = buf.floatChannelData else { return }
            self.blockLock.lock()
            guard let h = self.target else { self.blockLock.unlock(); return }  // a late buffer after closeMic()
            if self.sent + self.block.count < maxSamples {
                self.block.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
            }
            // Take the full block under the lock, but queue the write after unlocking.
            var full: [Float]? = nil
            if self.block.count >= blockSize {
                full = self.block
                self.block.removeAll(keepingCapacity: true)
                self.sent += full!.count
            }
            self.blockLock.unlock()
            if let full { self.writeAudio(h, full) }
        }
        e.prepare()
        // Input device changed (AirPods connected, etc.): the engine stops itself and its format is stale.
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e,
                                                                queue: nil) { [weak self] _ in
            self?.work.async {
                guard let self, self.engine === e else { return }
                log("audio device changed; rebuilding the mic engine")
                self.discardEngine()  // a recording in progress just ends here; release still transcribes it
            }
        }
        engine = e
        return e
    }

    /// Drop the engine; the next press builds a new one.
    func discardEngine() {
        guard let e = engine else { return }
        if let o = engineObserver { NotificationCenter.default.removeObserver(o) }
        engineObserver = nil
        e.inputNode.removeTap(onBus: 0)
        e.stop()
        engine = nil
    }

    /// Hotkey down: start the model process if needed, send "begin", then start the mic. In live mode it also
    /// starts the partial reader and remembers the frontmost app, where the phrases will be typed.
    func start(_ s: Config) {
        guard state == .idle else { return }
        unloadItem?.cancel()
        guard let engine = prepareEngine() else { return }
        startProcess()  // the model loads while you talk; audio waits in the process until it's ready
        guard let h = procIn else { return }
        // Point the audio tap at this process's stdin and reset the block buffer.
        blockLock.lock(); block = []; block.reserveCapacity(Int(rate / 2) + 4096); sent = 0; target = h; blockLock.unlock()
        write(h, ["type": "begin", "protocol": protocolVersion, "model": s.modelName, "device": s.device, "language": s.language ?? NSNull(),
                  "hindi_script": s.hindi, "rate": rate, "live": s.live])
        dictationID += 1
        if s.live {
            let id = dictationID, pid = frontApp()
            typeQueue.async { self.liveID = id; self.liveApp = pid; self.typed = false; self.untyped = [] }
            readQueue.async { self.readPartials(id) }  // ends at the reply to "end" or "cancel"
        }
        // If the mic can't start, cancel the dictation that "begin" opened in the model process.
        do { try engine.start() } catch {
            log("mic failed: \(error)")
            blockLock.lock(); target = nil; blockLock.unlock()
            discardEngine()  // maybe the device went away; build a fresh one next time
            write(h, ["type": "cancel"])
            return
        }
        setState(.recording)
    }

    /// Stops the mic, sends the last partial block, and returns how many samples were sent in total.
    func closeMic() -> Int {
        engine?.stop()  // not reset: it stays prepared for the next press, and the mic indicator goes off
        blockLock.lock()
        target = nil
        let rest = block
        block = []
        sent += rest.count
        let total = sent
        blockLock.unlock()
        if !rest.isEmpty, let h = procIn { writeAudio(h, rest) }
        return total
    }

    /// Hotkey combined with another key or a click: tell the model process to drop this dictation.
    func cancel(_ s: Config) {
        guard state == .recording else { return }
        _ = closeMic()
        if let h = procIn { write(h, ["type": "cancel"]) }
        typeQueue.async { self.liveID = 0 }  // text typed so far stays; late partials are dropped
        setState(.idle)
        scheduleUnload(s)
    }

    /// Hotkey up: send the last audio and "end", wait for {"pending"} then {"text"}, and paste or type the result.
    /// Runs on the work queue and blocks it until the reply arrives or the watchdog fires.
    func stop(_ s: Config) {
        guard state == .recording else { return }
        let total = closeMic()
        guard let h = procIn, let p = proc else { setState(.idle); return }
        // Less than 0.3 s of audio is treated as an accidental tap, not a dictation.
        guard Double(total) >= rate * 0.3 else {
            write(h, ["type": "cancel"])
            setState(.idle)
            scheduleUnload(s)
            return
        }
        setState(.transcribing)
        write(h, ["type": "end"])
        let started = Date()
        // Watchdog: a hung model process must not freeze the app; killing it makes readLine() return nil.
        // Most phrases were transcribed while you talked, so the deadline follows the work that's left.
        var watchdog: DispatchWorkItem?
        // (Re)starts the deadline, replacing the previous one.
        func arm(_ seconds: Double) {
            watchdog?.cancel()
            let w = DispatchWorkItem { if p.isRunning { log("transcriber timed out"); p.terminate() } }
            watchdog = w
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: w)
        }
        defer { watchdog?.cancel() }
        /// The next reply, which must contain `key`; anything else (an {"error"}, EOF, garbage) is a failure.
        func expect(_ key: String) throws -> Any {
            guard let line = early ?? readLine() else { throw NSError(domain: "model process exited", code: 1) }
            let reply = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            guard let value = reply?[key] else {
                throw NSError(domain: "unexpected reply from model process: \(line.prefix(200))", code: 2)
            }
            early = nil
            return value
        }
        // A reply the live reader already took off the pipe; expect() uses it before reading more.
        var early: String?
        do {
            arm(30)  // until it says how much audio is left
            readQueue.sync { early = self.handoff; self.handoff = nil }  // a live reader stops at the first non-partial
            guard let pending = try expect("pending") as? Double else { throw NSError(domain: "bad pending reply", code: 2) }
            arm(20 + pending)
            guard let text = try expect("text") as? String else { throw NSError(domain: "bad text reply", code: 2) }
            log(String(format: "%.1fs audio -> %.2fs: %@", Double(total) / rate, Date().timeIntervalSince(started), text))
            // Live mode: earlier phrases were already typed as partials, so `text` holds only the rest.
            if s.live { typeQueue.sync { finishLive(text, submit: s.submit) } }
            else if !text.isEmpty { paste(text, submit: s.submit) }
        } catch {
            log("transcription failed: \(error)")
            // The next press starts a fresh model process.
            unload()
        }
        setState(.idle)
        scheduleUnload(s)
    }

    // MARK: model process (work queue)
    /// Queue one JSON message (plus optional raw samples) for the model process. Never blocks the caller.
    func write(_ h: FileHandle, _ msg: [String: Any], _ samples: [Float]? = nil) {
        pipeQueue.async {
            // A dead process makes this throw (SIGPIPE is ignored); stop() then sees EOF and recovers.
            guard var data = try? JSONSerialization.data(withJSONObject: msg) else { return }
            data.append(10)
            if let samples { samples.withUnsafeBufferPointer { data.append(Data(buffer: $0)) } }
            try? h.write(contentsOf: data)
        }
    }

    func writeAudio(_ h: FileHandle, _ samples: [Float]) {
        write(h, ["type": "audio", "samples": samples.count], samples)
    }

    /// Start the model process if it isn't running; doesn't wait for it.
    func startProcess() {
        if proc?.isRunning == true { return }
        readQueue.sync { handoff = nil }  // a reader of the old (dead) process has seen EOF and finished
        let p = Process()
        p.executableURL = home.appendingPathComponent(".venv/bin/python")
        // The copy bundled by setup.sh, so editing the project's transcriber.py never changes the running app.
        guard let script = Bundle.main.path(forResource: "transcriber", ofType: "py") else {
            log("transcriber.py missing from the app bundle; re-run ./setup.sh"); return
        }
        p.arguments = [script]
        var env = ProcessInfo.processInfo.environment
        env["MallocLargeCache"] = "0"       // return freed model-loading buffers to the OS (~400 MB less)
        env["MallocSpaceEfficient"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        // The transcriber's prints and Python errors go straight into Dictate.log.
        p.standardError = logHandle
        do { try p.run() } catch { log("can't start transcriber: \(error)"); return }
        proc = p
        procIn = inPipe.fileHandleForWriting
        procOut = outPipe.fileHandleForReading
        outBuf = Data()
    }

    /// Start the model process if needed and ask it to (re)load the model; doesn't wait for it.
    func load(_ s: Config) {
        startProcess()
        if let h = procIn { write(h, ["type": "load", "protocol": protocolVersion, "model": s.modelName, "device": s.device]) }
    }

    /// Blocking read of one reply line from the model process; nil once it has exited (EOF). During a live
    /// dictation only readQueue calls this.
    func readLine() -> String? {
        while true {
            if let i = outBuf.firstIndex(of: 10) {
                let line = String(decoding: outBuf[outBuf.startIndex..<i], as: UTF8.self)
                outBuf = Data(outBuf[(i + 1)...])
                return line
            }
            guard let out = procOut else { return nil }
            let chunk = out.availableData  // blocks; empty on EOF
            if chunk.isEmpty { return nil }
            outBuf.append(chunk)
        }
    }

    /// Stops the model process and frees its memory: closing stdin makes it exit by itself; it is terminated if
    /// it's still running after 3 s.
    func unload() {
        guard let p = proc else { return }
        proc = nil
        let h = procIn
        pipeQueue.async { try? h?.close() }  // after any queued writes; EOF -> transcriber exits cleanly
        for _ in 0..<30 where p.isRunning { usleep(100_000) }
        if p.isRunning { p.terminate() }  // also unblocks a write stuck on a hung process
        readQueue.sync {}  // a live reader gets EOF and stops before outBuf is reset
        procIn = nil
        procOut = nil
        outBuf = Data()
        log("model unloaded")
    }

    // MARK: live typing
    /// readQueue: types each {"partial"} as it arrives and keeps the first other reply (or EOF) for stop().
    func readPartials(_ id: Int) {
        while let line = readLine() {
            let reply = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            if let text = reply?["partial"] as? String { typeQueue.async { self.typePartial(id, text) }; continue }
            // {"cancelled"} just ends the reader; any other reply (pending, error) is handed to stop().
            if reply?["cancelled"] == nil { handoff = line }
            return
        }
    }

    /// typeQueue: type a phrase into the app that had focus at the start, or hold it back once the focus moved.
    func typePartial(_ id: Int, _ text: String) {
        guard id == liveID else { return }  // cancelled, or an older dictation
        if let pid = liveApp, frontApp() == pid {
            typeText((typed ? " " : "") + text)
            typed = true
        } else {
            if liveApp != nil { log("focus changed; the rest is pasted on release") }
            liveApp = nil
            untyped.append(text)
        }
    }

    /// typeQueue: on release, type the last phrase, or paste everything not typed yet if the focus moved.
    /// Return (submit) only ever follows the very last text.
    func finishLive(_ text: String, submit: Bool) {
        liveID = 0
        if let pid = liveApp, frontApp() == pid {
            if !text.isEmpty { typeText((typed ? " " : "") + text); typed = true }
            if submit && typed { usleep(50_000); press(36) }  // Return
        } else {
            let rest = (untyped + [text]).filter { !$0.isEmpty }.joined(separator: " ")
            if !rest.isEmpty { paste(rest, submit: submit) }
        }
    }

    /// After keepMinutes of idle time, stop the model process. Nothing is scheduled for "Always" (0).
    func scheduleUnload(_ s: Config) {
        unloadItem?.cancel()
        guard s.keepMinutes > 0, proc != nil else { return }
        let item = DispatchWorkItem { [weak self] in
            if self?.state == .idle { self?.unload() }
        }
        unloadItem = item
        work.asyncAfter(deadline: .now() + s.keepMinutes * 60, execute: item)
    }
}

// MARK: typing
let syntheticTag: Int64 = 0x44494354  // "DICT" in .eventSourceUserData marks our own keystrokes for handle()

/// Every synthetic event carries the tag, so our own event tap lets it through untouched.
func post(_ e: CGEvent) {
    e.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
    e.post(tap: .cghidEventTap)
}

/// Press and release one key by virtual keycode (36 = Return, 9 = V).
func press(_ key: CGKeyCode, _ flags: CGEventFlags = []) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
        e.flags = flags
        post(e)
    }
}

/// Types text as unicode key events, at most 20 UTF-16 units each (whole characters, so nothing is split), never
/// via the clipboard. Flags are explicitly empty, so the held hotkey (Control) can't turn a chunk into a shortcut.
func typeText(_ text: String) {
    var chunks = [""]
    for c in text {
        if chunks[chunks.count - 1].utf16.count + c.utf16.count > 20 { chunks.append("") }
        chunks[chunks.count - 1].append(c)
    }
    for chunk in chunks where !chunk.isEmpty {
        let units = Array(chunk.utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(e)
        }
    }
}

/// pid of the frontmost app; live typing uses it to notice a focus change.
func frontApp() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

// The clipboard we still owe the user: what was on it before our paste, and the changeCount our paste left.
let restoreLock = NSLock()
var pendingRestore: (count: Int, items: [NSPasteboardItem])?

/// Paste via the clipboard (fast, unicode-safe), then restore everything that was on it (images, files, rich text).
/// The restore happens later, off the work queue, so the next dictation can start right away.
func paste(_ text: String, submit: Bool) {
    let pb = NSPasteboard.general
    restoreLock.lock()
    // Pasting again before the last restore ran: the clipboard still holds our text, so keep the older original.
    let saved: [NSPasteboardItem]
    if let p = pendingRestore, p.count == pb.changeCount { saved = p.items } else {
        saved = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
    }
    pb.clearContents()
    pb.setString(text, forType: .string)
    let ours = pb.changeCount
    pendingRestore = (ours, saved)
    restoreLock.unlock()
    // Short pauses so the target app sees the new clipboard before Cmd+V, and the paste before Return.
    usleep(50_000)
    press(9, .maskCommand)  // Cmd+V
    if submit {
        usleep(150_000)
        press(36)  // Return
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
        restoreLock.lock()
        defer { restoreLock.unlock() }
        // Only if nothing (a copy by the user, or a newer paste of ours) has written the clipboard since.
        guard let p = pendingRestore, p.count == ours, pb.changeCount == ours else { return }
        pendingRestore = nil
        pb.clearContents()
        if !p.items.isEmpty { pb.writeObjects(p.items) }
    }
}

// Menu bar only, no Dock icon (setup.sh also sets LSUIElement). `app` is a global so the C tap callback can reach it.
let app = App()
NSApplication.shared.delegate = app
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
