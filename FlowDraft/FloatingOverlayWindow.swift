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
                   styleMask: [.borderless, .nonactivatingPanel, .resizable],
                   backing: .buffered,
                   defer: false)

        isFloatingPanel = true
        level = .floating                      // always-on-top
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false

        // Interactive by default so the transcript feed can be scrolled, the panel
        // dragged (by its background / status row), and resized (by its edges).
        // Toggle click-through from the menu to let clicks pass through instead.
        ignoresMouseEvents = false
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 380, height: 130)
        maxSize = NSSize(width: 1600, height: 1100)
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
    private static let autosaveName = "FlowDraftOverlay"
    private let defaultSize = NSSize(width: 760, height: 300)
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    init(viewModel: TranslationViewModel) {
        let rect = NSRect(origin: .zero, size: defaultSize)
        panel = FloatingPanel(contentRect: rect)

        let panelRef = panel
        let host = NSHostingView(rootView: ContentView(
            viewModel: viewModel,
            currentSize: { [weak panelRef] in panelRef?.frame.size ?? .zero },
            applySize: { [weak panelRef] newSize in
                guard let panelRef else { return }
                // Clamp to the panel's min/max, then resize keeping the TOP-LEFT
                // corner fixed (the window grows toward the bottom-right grip).
                let minS = panelRef.minSize, maxS = panelRef.maxSize
                let w = min(max(newSize.width, minS.width), maxS.width)
                let h = min(max(newSize.height, minS.height), maxS.height)
                var f = panelRef.frame
                f.origin.y -= (h - f.height)
                f.size = NSSize(width: w, height: h)
                panelRef.setFrame(f, display: true)
            }))
        host.frame = rect
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        // Restore the user's last position/size; if none saved, place at default.
        // After this, moves/resizes are persisted automatically under the name.
        let restored = panel.setFrameUsingName(Self.autosaveName)
        panel.setFrameAutosaveName(Self.autosaveName)
        if !restored { reposition() }

        // On display changes, only rescue the window if it ended up off-screen —
        // otherwise respect wherever the user placed it.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clampOntoScreen() }
        }
    }

    func show() { panel.orderFrontRegardless() }
    func hide() { panel.orderOut(nil) }

    var isVisible: Bool { panel.isVisible }

    /// Hide if shown, show if hidden. Used by the menu's Hide/Show Overlay item.
    func toggleVisible() {
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    /// Restore the default size and position (the menu's reset item).
    func resetFrame() {
        panel.setContentSize(defaultSize)
        reposition()
    }

    /// When `true`, the overlay ignores all mouse events (clicks AND scroll) and
    /// lets them pass to whatever is underneath — so it also can't be dragged or
    /// resized. When `false`, it's interactive (scroll / move / resize).
    func setClickThrough(_ on: Bool) { panel.ignoresMouseEvents = on }

    private func reposition() {
        // Prefer the display the user is actually working on (the one under the
        // pointer) rather than always NSScreen.main, which on multi-monitor setups
        // may not be where the meeting is shown.
        guard let screen = screenUnderMouse() ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let frame = panel.frame
        let x = visible.midX - frame.width / 2
        let y = visible.minY + 90               // sit above the toolbar
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// If the window is entirely off every screen (e.g. a monitor was unplugged),
    /// bring it back to the default spot. Otherwise leave the user's placement.
    private func clampOntoScreen() {
        if NSScreen.screens.contains(where: { $0.frame.intersects(panel.frame) }) { return }
        reposition()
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
