//
//  FlowDraftApp.swift
//  FlowDraft
//
//  App entry point + AppDelegate that wires the overlay, the capture engine, and
//  the Groq pipeline together, and exposes a menu-bar control (Start / Stop / Quit).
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
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var viewModel = TranslationViewModel()
    private var overlay: OverlayWindowController?
    private var engine: AudioCaptureEngine?
    private var manager: GroqTranslationManager?
    private var pipelineTask: Task<Void, Never>?
    /// Bumped on every start()/stop(). A finished pipeline task only clears its own
    /// reference if this still matches the generation it was started with, so a
    /// stale completion can't nil out a newer task (TOCTOU on restart).
    private var pipelineGeneration: UInt64 = 0
    private var statusItem: NSStatusItem?

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        let overlay = OverlayWindowController(viewModel: viewModel)
        overlay.show()
        self.overlay = overlay

        setupStatusItem()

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
        let engine = self.engine
        self.engine = nil
        // Fire-and-forget teardown; the process is exiting anyway.
        Task { await engine?.stop() }
    }

    // MARK: Menu bar

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "🌊"

        let menu = NSMenu()
        // No key equivalents: an LSUIElement / non-activating app has no app menu,
        // so these would never fire as global shortcuts and would mislead. The
        // items remain clickable from the status-bar menu.
        let startItem = NSMenuItem(title: "Start Translating", action: #selector(menuStart), keyEquivalent: "")
        let stopItem  = NSMenuItem(title: "Stop",              action: #selector(menuStop),  keyEquivalent: "")
        let quitItem  = NSMenuItem(title: "Quit FlowDraft",    action: #selector(menuQuit),  keyEquivalent: "")
        for entry in [startItem, stopItem] { entry.target = self }
        quitItem.target = self

        menu.addItem(startItem)
        menu.addItem(stopItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func menuStart() { start() }
    @objc private func menuStop()  { stop() }
    @objc private func menuQuit() {
        // Tear capture down BEFORE terminating so the SCStream / capture indicator
        // is released cleanly (applicationWillTerminate's detached task may not run).
        pipelineGeneration &+= 1
        pipelineTask?.cancel()
        pipelineTask = nil
        let engine = self.engine
        self.engine = nil
        self.manager = nil
        Task {
            await engine?.stop()
            await MainActor.run { NSApp.terminate(nil) }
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
            manager = try GroqTranslationManager(viewModel: viewModel)
        } catch {
            viewModel.status = .error(error.localizedDescription)
            return
        }

        let engine = AudioCaptureEngine(onError: { [weak self] captureError in
            Task { @MainActor in self?.handleEngineError(captureError) }
        })
        self.manager = manager
        self.engine = engine
        viewModel.status = .waitingForZoom

        pipelineGeneration &+= 1
        let myGeneration = pipelineGeneration

        pipelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                let chunks = try await engine.start()
                // Only show "Live" if a stop()/restart didn't race this start —
                // otherwise we'd clobber the .stopped status and the UI would stick on "Live".
                await MainActor.run {
                    if self.pipelineGeneration == myGeneration { self.viewModel.status = .capturing }
                }
                await manager.run(chunks: chunks)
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

        let engine = self.engine
        self.engine = nil
        self.manager = nil
        viewModel.status = .stopped

        Task { await engine?.stop() }
    }

    private func handleEngineError(_ error: CaptureError) {
        viewModel.status = .error(error.localizedDescription)
        stop()
    }
}
