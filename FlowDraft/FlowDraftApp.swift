//
//  FlowDraftApp.swift
//  FlowDraft
//
//  App entry point + AppDelegate that wires the overlay, the capture coordinator,
//  and the Groq pipeline together, and exposes a menu-bar control (Start / Stop /
//  Quit) plus an Audio Source picker (auto-track all audio, or specific apps).
//

import SwiftUI
import AppKit
import CoreGraphics

@main
struct FlowDraftApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // FlowDraft is a menu-bar / overlay utility, so there is no primary
        // window. (Settings opens only via ⌘, and stays empty here.)
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private let store = TranscriptStore()
    private lazy var viewModel = TranslationViewModel(store: store)
    private var overlay: OverlayWindowController?
    private var transcriptWindow: TranscriptWindowController?
    private var coordinator: CaptureCoordinator?
    private var manager: GroqTranslationManager?
    private var pipelineTask: Task<Void, Never>?
    /// Bumped on every start()/stop(). A finished pipeline task only clears its own
    /// reference if this still matches the generation it was started with, so a
    /// stale completion can't nil out a newer task (TOCTOU on restart).
    private var pipelineGeneration: UInt64 = 0
    private var statusItem: NSStatusItem?
    private var clickThroughItem: NSMenuItem?
    private var diarizeItem: NSMenuItem?
    private var overlayVisibilityItem: NSMenuItem?
    private var statusHeaderItem: NSMenuItem?
    private var startItem: NSMenuItem?
    private var stopItem: NSMenuItem?

    /// The Audio Source submenu and a cache of apps to populate it. Rebuilt when
    /// the menu opens (fresh app list) and whenever the selection changes.
    private let sourcesMenu = NSMenu(title: "Audio Source")
    private var availableSources: [AudioSource] = []
    private let translatorMenu = NSMenu(title: "Translator")

    private enum Keys {
        static let mode = "FlowDraft.mode"            // "system" | "auto" | "apps"
        static let selectedApps = "FlowDraft.selectedApps"
        static let clickThrough = "FlowDraft.clickThrough"   // overlay ignores mouse
        static let diarize = "FlowDraft.diarize"             // identify speakers
        static let translator = "FlowDraft.translator"       // "groq" | "google"
    }

    /// Which service translates English → Bangla. Defaults to Groq.
    private var translatorKind: TranslatorKind {
        get { TranslatorKind(rawValue: UserDefaults.standard.string(forKey: Keys.translator) ?? "groq") ?? .groq }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Keys.translator) }
    }

    /// When on, route audio through Deepgram for transcription + speaker
    /// diarization instead of Groq Whisper. Requires a Deepgram key.
    private var diarizeEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Keys.diarize) }
        set { UserDefaults.standard.set(newValue, forKey: Keys.diarize) }
    }

    /// Whether the overlay is click-through (ignores mouse/scroll). Default false
    /// so the live feed is scrollable.
    private var clickThrough: Bool {
        get { UserDefaults.standard.bool(forKey: Keys.clickThrough) }
        set { UserDefaults.standard.set(newValue, forKey: Keys.clickThrough) }
    }

    /// Persisted capture selection. Defaults to whole-system audio — the most
    /// reliable mode (captures anything you hear, including browsers).
    private var selection: CaptureSelection {
        get {
            let defaults = UserDefaults.standard
            switch defaults.string(forKey: Keys.mode) {
            case "auto":  return .auto
            case "apps":  return .apps(Set(defaults.stringArray(forKey: Keys.selectedApps) ?? [AppConfig.zoomBundleID]))
            default:      return .systemWide   // default + "system"
            }
        }
        set {
            let defaults = UserDefaults.standard
            switch newValue {
            case .systemWide:
                defaults.set("system", forKey: Keys.mode)
            case .auto:
                defaults.set("auto", forKey: Keys.mode)
            case .apps(let ids):
                defaults.set("apps", forKey: Keys.mode)
                defaults.set(Array(ids), forKey: Keys.selectedApps)
            }
        }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        let overlay = OverlayWindowController(viewModel: viewModel)
        overlay.setClickThrough(clickThrough)   // apply persisted preference
        overlay.show()
        self.overlay = overlay

        setupStatusItem()
        refreshAvailableSources()   // populate the source menu up front

        // Only auto-start if Screen Recording is already granted. On a fresh
        // install we request it (system prompt) and onboard instead of dead-ending
        // in an error — macOS requires a relaunch before the grant takes effect.
        if CGPreflightScreenCaptureAccess() {
            start()
        } else {
            CGRequestScreenCaptureAccess()
            viewModel.status = .error("Enable FlowDraft under Screen Recording in System Settings, then relaunch.")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        let coordinator = self.coordinator
        self.coordinator = nil
        // Fire-and-forget teardown; the process is exiting anyway.
        Task { await coordinator?.stop() }
    }

    // MARK: Menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "🌊"

        let menu = NSMenu()
        menu.delegate = self            // menuWillOpen refreshes app list + control state
        menu.autoenablesItems = false   // we control Start/Stop enabled state ourselves
        // No key equivalents: an LSUIElement / non-activating app has no app menu,
        // so these would never fire as global shortcuts and would mislead. The
        // items remain clickable from the status-bar menu.
        let statusHeader = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false   // non-clickable status line
        statusHeaderItem = statusHeader
        let start = NSMenuItem(title: "Start Translating", action: #selector(menuStart), keyEquivalent: "")
        let stop  = NSMenuItem(title: "Stop",              action: #selector(menuStop),  keyEquivalent: "")
        startItem = start
        stopItem = stop
        let startItem = start, stopItem = stop   // keep local names below readable
        let transcriptItem = NSMenuItem(title: "Show Transcript", action: #selector(menuShowTranscript), keyEquivalent: "")
        let clearItem = NSMenuItem(title: "Clear Transcript",  action: #selector(menuClearTranscript), keyEquivalent: "")
        clickThroughItem = NSMenuItem(title: "Overlay click-through", action: #selector(toggleClickThrough), keyEquivalent: "")
        clickThroughItem?.toolTip = "When on, the overlay ignores the mouse (can't scroll it) and lets clicks/scroll pass to what's underneath."
        diarizeItem = NSMenuItem(title: "Identify speakers", action: #selector(toggleDiarize), keyEquivalent: "")
        diarizeItem?.toolTip = "Label lines by speaker (Speaker 1/2/3…) using Deepgram. Needs DEEPGRAM_API_KEY in ~/.flowdraft/config."
        overlayVisibilityItem = NSMenuItem(title: "Hide Overlay", action: #selector(toggleOverlay), keyEquivalent: "")
        let resetOverlayItem = NSMenuItem(title: "Reset Overlay Size & Position", action: #selector(resetOverlay), keyEquivalent: "")
        resetOverlayItem.toolTip = "Drag the overlay by its top bar to move it, drag its edges to resize. This restores the default."
        let quitItem  = NSMenuItem(title: "Quit FlowDraft",    action: #selector(menuQuit),  keyEquivalent: "")
        for entry in [startItem, stopItem, transcriptItem, clearItem, clickThroughItem, diarizeItem, overlayVisibilityItem, resetOverlayItem].compactMap({ $0 }) { entry.target = self }
        quitItem.target = self

        let sourcesItem = NSMenuItem(title: "Audio Source", action: nil, keyEquivalent: "")
        sourcesItem.submenu = sourcesMenu

        let translatorItem = NSMenuItem(title: "Translator", action: nil, keyEquivalent: "")
        translatorItem.submenu = translatorMenu

        menu.addItem(statusHeader)
        menu.addItem(.separator())
        menu.addItem(startItem)
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(sourcesItem)
        menu.addItem(translatorItem)
        if let diarizeItem { menu.addItem(diarizeItem) }
        menu.addItem(transcriptItem)
        menu.addItem(clearItem)
        menu.addItem(.separator())
        if let clickThroughItem { menu.addItem(clickThroughItem) }
        if let overlayVisibilityItem { menu.addItem(overlayVisibilityItem) }
        menu.addItem(resetOverlayItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
        clickThroughItem?.state = clickThrough ? .on : .off
        diarizeItem?.state = diarizeEnabled ? .on : .off
        rebuildTranslatorMenu()
        rebuildSourcesMenu()
        refreshControlState()
    }

    /// Reflect the current run state in the menu: a status line, plus enabling
    /// Start when stopped and Stop when running.
    private func refreshControlState() {
        let running = pipelineTask != nil
        startItem?.isEnabled = !running
        stopItem?.isEnabled = running

        let dot: String
        switch viewModel.status {
        case .capturing:                          dot = "🟢"
        case .waitingForAudio, .requestingPermission: dot = "🟡"
        case .error:                              dot = "🔴"
        case .idle, .stopped:                     dot = "⚪️"
        }
        statusHeaderItem?.title = "\(dot)  \(viewModel.status.label)"
    }

    /// NSMenuDelegate: refresh the running-app list each time the menu opens so
    /// the Audio Source submenu reflects what's actually running right now.
    func menuWillOpen(_ menu: NSMenu) {
        refreshAvailableSources()
        overlayVisibilityItem?.title = (overlay?.isVisible ?? true) ? "Hide Overlay" : "Show Overlay"
        refreshControlState()
    }

    @objc private func toggleOverlay() {
        overlay?.toggleVisible()
        overlayVisibilityItem?.title = (overlay?.isVisible ?? true) ? "Hide Overlay" : "Show Overlay"
    }

    @objc private func resetOverlay() {
        overlay?.resetFrame()
        overlay?.show()
    }

    private func refreshAvailableSources() {
        Task { @MainActor in
            let sources = await CaptureCoordinator.availableSources()
            self.availableSources = sources
            self.rebuildSourcesMenu()
        }
    }

    /// Rebuild the Audio Source submenu from the current selection + app cache.
    private func rebuildSourcesMenu() {
        let menu = sourcesMenu
        menu.removeAllItems()
        let sel = selection

        let systemItem = NSMenuItem(title: "All system audio (mixed)", action: #selector(selectSystemWide), keyEquivalent: "")
        systemItem.target = self
        systemItem.state = sel.isSystemWide ? .on : .off
        systemItem.toolTip = "Capture everything you hear as one stream. Most reliable (works for browsers); lines are labeled “System Audio.”"
        menu.addItem(systemItem)

        let autoItem = NSMenuItem(title: "Auto-track all audio (per app)", action: #selector(toggleAuto), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = sel.isAuto ? .on : .off
        autoItem.toolTip = "One labeled stream per running app, up to \(AppConfig.maxAutoSources). Per-app audio is unreliable for browsers/Electron apps."
        menu.addItem(autoItem)
        menu.addItem(.separator())

        guard !availableSources.isEmpty else {
            let empty = NSMenuItem(title: "No apps detected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }

        let selectedIDs: Set<String> = { if case .apps(let ids) = sel { return ids }; return [] }()
        for source in availableSources {
            let item = NSMenuItem(title: source.name, action: #selector(toggleApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source.bundleID
            // Under auto-track the per-app checkmarks are off; clicking one drops
            // out of auto into an explicit selection of just that app.
            item.state = (!sel.isAuto && selectedIDs.contains(source.bundleID)) ? .on : .off
            menu.addItem(item)
        }
    }

    /// Build the Translator submenu (radio-style: Groq vs Google).
    private func rebuildTranslatorMenu() {
        translatorMenu.removeAllItems()
        let current = translatorKind
        let options: [(kind: TranslatorKind, title: String)] = [
            (.groq,   "Groq — natural, keeps tech terms in English"),
            (.google, "Google — literal, very reliable (needs key)")
        ]
        for option in options {
            let item = NSMenuItem(title: option.title, action: #selector(selectTranslator(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.kind.rawValue
            item.state = (option.kind == current) ? .on : .off
            translatorMenu.addItem(item)
        }
    }

    @objc private func selectTranslator(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = TranslatorKind(rawValue: raw), kind != translatorKind else { return }
        translatorKind = kind
        rebuildTranslatorMenu()
        if pipelineTask != nil { stop(); start() }   // apply immediately
    }

    @objc private func menuStart() { start() }
    @objc private func menuStop()  { stop(); store.endSession() }   // user stop finalizes the session

    @objc private func menuShowTranscript() {
        if transcriptWindow == nil {
            transcriptWindow = TranscriptWindowController(store: store)
        }
        transcriptWindow?.show()
    }

    @objc private func menuClearTranscript() {
        viewModel.clearTranscript()   // clears the live overlay; saved sessions are kept
    }

    @objc private func toggleClickThrough() {
        clickThrough.toggle()
        overlay?.setClickThrough(clickThrough)
        clickThroughItem?.state = clickThrough ? .on : .off
    }

    @objc private func toggleDiarize() {
        diarizeEnabled.toggle()
        diarizeItem?.state = diarizeEnabled ? .on : .off
        if pipelineTask != nil {   // apply immediately if running
            stop()
            start()
        }
    }
    @objc private func menuQuit() {
        store.endSession()   // finalize the live session before exit
        // Tear capture down BEFORE terminating so the SCStreams / capture indicator
        // are released cleanly (applicationWillTerminate's detached task may not run).
        pipelineGeneration &+= 1
        pipelineTask?.cancel()
        pipelineTask = nil
        let coordinator = self.coordinator
        self.coordinator = nil
        self.manager = nil
        Task {
            await coordinator?.stop()
            await MainActor.run { NSApp.terminate(nil) }
        }
    }

    @objc private func selectSystemWide() {
        selection = selection.isSystemWide ? .apps(storedExplicitApps()) : .systemWide
        applySelectionChange()
    }

    @objc private func toggleAuto() {
        selection = selection.isAuto ? .apps(storedExplicitApps()) : .auto
        applySelectionChange()
    }

    @objc private func toggleApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        var ids: Set<String>
        switch selection {
        case .systemWide, .auto: ids = []   // leaving system/auto starts a fresh explicit set
        case .apps(let chosen):  ids = chosen
        }
        if ids.contains(bundleID) { ids.remove(bundleID) } else { ids.insert(bundleID) }
        selection = .apps(ids)
        applySelectionChange()
    }

    /// The last explicitly-chosen app set (used when leaving auto-track),
    /// falling back to Zoom so we never land on an empty selection.
    private func storedExplicitApps() -> Set<String> {
        let ids = UserDefaults.standard.stringArray(forKey: Keys.selectedApps) ?? [AppConfig.zoomBundleID]
        return ids.isEmpty ? [AppConfig.zoomBundleID] : Set(ids)
    }

    /// Re-render the menu and, if currently capturing, restart so the new
    /// selection takes effect immediately.
    private func applySelectionChange() {
        rebuildSourcesMenu()
        if pipelineTask != nil {
            stop()
            start()
        }
    }

    // MARK: Control

    func start() {
        guard pipelineTask == nil else { return }

        // System audio capture via ScreenCaptureKit is gated by Screen Recording.
        guard CGPreflightScreenCaptureAccess() else {
            viewModel.status = .requestingPermission
            CGRequestScreenCaptureAccess()   // shows the system prompt (grant takes effect after relaunch)
            viewModel.status = .error("Enable FlowDraft under Screen Recording in System Settings, then relaunch.")
            return
        }

        let manager: GroqTranslationManager
        do {
            manager = try GroqTranslationManager(viewModel: viewModel, translatorKind: translatorKind)
        } catch {
            viewModel.status = .error(error.localizedDescription)
            return
        }

        let coordinator = CaptureCoordinator(onError: { [weak self] captureError in
            Task { @MainActor in self?.handleEngineError(captureError) }
        })
        self.manager = manager
        self.coordinator = coordinator
        viewModel.status = .waitingForAudio

        // Begin a transcript session on a fresh user Start (not on internal restarts
        // from changing source/translator/diarize, where a session is already live).
        if store.currentSessionID == nil {
            store.beginSession()
            viewModel.clearTranscript()   // overlay starts fresh for the new session
        }

        let sel = selection
        pipelineGeneration &+= 1
        let myGeneration = pipelineGeneration

        let diarize = diarizeEnabled
        pipelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Build the diarizer FIRST so a missing key errors before we start
                // capturing (and before flipping the UI to "Live").
                let diarizer: SpeakerDiarizer? = diarize ? try SpeakerDiarizer() : nil
                let chunks = try await coordinator.start(selection: sel)
                // Only show "Live" if a stop()/restart didn't race this start —
                // otherwise we'd clobber the .stopped status and the UI would stick on "Live".
                await MainActor.run {
                    if self.pipelineGeneration == myGeneration { self.viewModel.status = .capturing }
                }
                if let diarizer {
                    await self.runDiarized(chunks: chunks, diarizer: diarizer, manager: manager)
                } else {
                    await manager.run(chunks: chunks)
                }
            } catch let error as CaptureError {
                await MainActor.run { self.viewModel.status = .error(error.localizedDescription) }
            } catch is CancellationError {
                // stopped intentionally
            } catch {
                await MainActor.run { self.viewModel.status = .error(error.localizedDescription) }
            }
            // Only clear if no newer start()/stop() has happened since.
            await MainActor.run {
                if self.pipelineGeneration == myGeneration { self.pipelineTask = nil }
            }
        }
    }

    func stop() {
        pipelineGeneration &+= 1   // invalidate any in-flight task's self-clear
        pipelineTask?.cancel()
        pipelineTask = nil

        let coordinator = self.coordinator
        self.coordinator = nil
        self.manager = nil
        viewModel.status = .stopped

        Task { await coordinator?.stop() }
    }

    /// Diarized pipeline: feed captured PCM to Deepgram (transcribe + diarize),
    /// then translate + publish each finalized speaker segment via Groq. Each
    /// speaker becomes a "Speaker N" source so the overlay labels/groups it.
    private func runDiarized(chunks: AsyncStream<AudioChunk>,
                             diarizer: SpeakerDiarizer,
                             manager: GroqTranslationManager) async {
        let segments = await diarizer.start()
        await withTaskGroup(of: Void.self) { group in
            // Feed audio: strip the 44-byte WAV header → raw linear-16 PCM.
            group.addTask {
                for await chunk in chunks {
                    if Task.isCancelled { break }
                    if chunk.wav.count > 44 {
                        await diarizer.send(pcm: chunk.wav.subdata(in: 44 ..< chunk.wav.count))
                    }
                }
                await diarizer.finish()
            }
            // Translate + publish each speaker segment (concurrently).
            group.addTask {
                var id: UInt64 = 0
                await withTaskGroup(of: Void.self) { inner in
                    for await segment in segments {
                        if Task.isCancelled { break }
                        id &+= 1
                        let segID = id
                        let source = AudioSource(bundleID: "speaker-\(segment.speaker)",
                                                 name: "Speaker \(segment.speaker + 1)")
                        let english = segment.text
                        inner.addTask { await manager.translateAndPublish(source: source, id: segID, english: english) }
                    }
                    await inner.waitForAll()
                }
            }
            await group.waitForAll()
        }
    }

    private func handleEngineError(_ error: CaptureError) {
        viewModel.status = .error(error.localizedDescription)
        stop()
    }
}
