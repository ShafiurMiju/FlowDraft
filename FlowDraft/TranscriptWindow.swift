//
//  TranscriptWindow.swift
//  FlowDraft
//
//  A normal (focusable, resizable, scrollable) window showing the FULL running
//  transcript — every translated line, oldest → newest — that you can read back,
//  select, and copy. Distinct from the click-through overlay capsule, which only
//  shows the latest line per source.
//

import AppKit
import SwiftUI

// MARK: - View

struct TranscriptView: View {

    var viewModel: TranslationViewModel
    private let banglaFont = "Noto Sans Bengali"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if viewModel.history.isEmpty {
                        Text("No transcript yet. Start translating and spoken audio will appear here.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                    }
                    ForEach(viewModel.history) { entry in
                        row(entry).id(entry.id)
                    }
                    // Anchor we can always scroll to.
                    Color.clear.frame(height: 1).id(bottomAnchor)
                }
                .padding(18)
                .textSelection(.enabled)
            }
            .onChange(of: viewModel.history.count) {
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(bottomAnchor, anchor: .bottom)
                }
            }
            .onAppear { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
        }
        .frame(minWidth: 420, minHeight: 320)
    }

    private let bottomAnchor = "transcript-bottom"

    @ViewBuilder
    private func row(_ entry: TranscriptEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                if !entry.source.isSystem {
                    Text(entry.source.name)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.55)))
                }
                Text(entry.at, format: .dateTime.hour().minute().second())
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(entry.bangla)
                .font(.custom(banglaFont, size: 17).weight(.medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(entry.english)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Window controller

/// Owns a single reusable transcript window. Because FlowDraft is an
/// `LSUIElement` (accessory) app, we briefly activate so the window can take
/// focus for scrolling/selection, then it behaves like any normal window.
@MainActor
final class TranscriptWindowController {

    private let window: NSWindow

    init(viewModel: TranslationViewModel) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "FlowDraft Transcript"
        window.isReleasedWhenClosed = false           // we reuse this instance
        window.center()
        window.setFrameAutosaveName("FlowDraftTranscript")
        window.contentView = NSHostingView(rootView: TranscriptView(viewModel: viewModel))
        window.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
        window.level = .normal
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
