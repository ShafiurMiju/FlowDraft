//
//  FloatingOverlayWindow.swift
//  FlowDraft
//
//  A borderless, transparent, click-through, always-on-top NSPanel that hosts the
//  SwiftUI subtitle view. It never steals focus and never blocks the Zoom controls
//  beneath it.
//

import AppKit
import SwiftUI

/// Borderless translucent panel pinned above normal windows. `ignoresMouseEvents`
/// makes it fully click-through so native Zoom buttons under it stay usable.
final class FloatingPanel: NSPanel {

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)

        isFloatingPanel = true
        level = .floating                      // always-on-top
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false

        // Interactive by default so the transcript feed can be scrolled. Toggle to
        // click-through from the menu when you'd rather it not block what's beneath.
        ignoresMouseEvents = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    // Never become key/main — the overlay must not take focus from Zoom.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns the panel, hosts `ContentView`, and keeps it centered near the bottom of
/// the active screen (re-centering when the display configuration changes).
@MainActor
final class OverlayWindowController {

    let panel: FloatingPanel
    private let size = NSSize(width: 760, height: 300)
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    init(viewModel: TranslationViewModel) {
        let rect = NSRect(origin: .zero, size: size)
        panel = FloatingPanel(contentRect: rect)

        let host = NSHostingView(rootView: ContentView(viewModel: viewModel))
        host.frame = rect
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        reposition()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
    }

    func show() { panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }

    /// When `true`, the overlay ignores all mouse events (clicks AND scroll) and
    /// lets them pass to whatever is underneath. When `false`, the transcript feed
    /// is scrollable but the panel intercepts mouse events within its bounds.
    func setClickThrough(_ on: Bool) { panel.ignoresMouseEvents = on }

    private func reposition() {
        // Prefer the display the user is actually working on (the one under the
        // pointer) rather than always NSScreen.main, which on multi-monitor setups
        // may not be where Zoom is shown.
        guard let screen = screenUnderMouse() ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let x = visible.midX - size.width / 2
        let y = visible.minY + 90               // sit above the Zoom toolbar
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }
}
