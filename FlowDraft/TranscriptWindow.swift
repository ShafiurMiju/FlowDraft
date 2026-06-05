//
//  TranscriptWindow.swift
//  FlowDraft
//
//  A normal (focusable, resizable, scrollable) window showing transcripts grouped
//  BY SESSION, backed by the on-disk TranscriptStore. The left list holds every
//  saved session (newest first, the live one marked); the right pane shows the
//  selected session's lines — auto-scrolling while a session is live.
//

import AppKit
import SwiftUI

// MARK: - View

struct TranscriptView: View {

    var store: TranscriptStore
    @State private var selectedID: String?

    private let banglaFont = "Noto Sans Bengali"
    private let bottomAnchor = "session-bottom"

    var body: some View {
        HStack(spacing: 0) {
            sessionList
                .frame(width: 210)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 620, minHeight: 380)
        .onAppear { selectInitial() }
        .onChange(of: store.currentSessionID) { _, newID in
            if let newID { selectedID = newID }   // jump to a freshly started live session
        }
    }

    private func selectInitial() {
        if selectedID == nil || !store.sessions.contains(where: { $0.id == selectedID }) {
            selectedID = store.currentSessionID ?? store.sessions.first?.id
        }
    }

    // MARK: Sessions list

    private var sessionList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sessions").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(store.sessions.count)").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            List(selection: $selectedID) {
                ForEach(store.sessions) { session in
                    sessionRow(session).tag(session.id)
                        .contextMenu {
                            Button("Delete Session", role: .destructive) { store.delete(session) }
                        }
                }
                if store.sessions.isEmpty {
                    Text("No sessions yet").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func sessionRow(_ session: TranscriptSession) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if session.isLive {
                    Circle().fill(.green).frame(width: 7, height: 7)
                }
                Text(session.startedAt, format: .dateTime.month().day().hour().minute())
                    .font(.system(size: 12.5, weight: .medium))
            }
            Text("\(session.lines.count) line\(session.lines.count == 1 ? "" : "s")\(session.isLive ? " · live" : "")")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let session = store.sessions.first(where: { $0.id == selectedID }) {
            VStack(spacing: 0) {
                detailHeader(session)
                Divider()
                lines(session)
            }
        } else {
            VStack {
                Spacer()
                Text("Select a session, or press Start to begin a new one.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func detailHeader(_ session: TranscriptSession) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(session.startedAt, format: .dateTime.weekday().month().day().hour().minute())
                    .font(.system(size: 13, weight: .semibold))
                Text(session.isLive
                     ? "Live · \(session.lines.count) lines"
                     : "\(session.lines.count) lines")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                store.delete(session)
                selectInitial()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Delete this session")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    private func lines(_ session: TranscriptSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if session.lines.isEmpty {
                        Text("No lines yet.").font(.system(size: 12)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(paragraphs(session.lines)) { para in
                        paragraphView(para).id(para.id)
                    }
                    Color.clear.frame(height: 1).id(bottomAnchor)
                }
                .padding(16)
                .textSelection(.enabled)
            }
            .onChange(of: session.lines.count) {
                if session.isLive {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder
    private func paragraphView(_ para: Paragraph) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if !para.isSystem {
                    Text(para.sourceName)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.55)))
                }
                Text(para.at, format: .dateTime.hour().minute().second())
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Text(para.bangla)
                .font(.custom(banglaFont, size: 18).weight(.medium))
                .foregroundStyle(.primary)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
            if !para.english.isEmpty {
                Text(para.english)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Paragraph grouping (consecutive same-speaker lines → one paragraph)

    private struct Paragraph: Identifiable {
        let id: UInt64
        let sourceName: String
        let isSystem: Bool
        let at: Date
        let bangla: String
        let english: String
    }

    private func paragraphs(_ lines: [StoredLine]) -> [Paragraph] {
        var groups: [(src: String, name: String, sys: Bool, at: Date, id: UInt64, bn: [String], en: [String])] = []
        for line in lines {
            if var last = groups.last, last.src == line.sourceBundleID {
                last.bn.append(line.bangla)
                if !line.english.isEmpty { last.en.append(line.english) }
                groups[groups.count - 1] = last
            } else {
                groups.append((line.sourceBundleID, line.sourceName, line.isSystem, line.at, line.id,
                               [line.bangla], line.english.isEmpty ? [] : [line.english]))
            }
        }
        return groups.map {
            Paragraph(id: $0.id, sourceName: $0.name, isSystem: $0.sys, at: $0.at,
                      bangla: $0.bn.joined(separator: " "), english: $0.en.joined(separator: " "))
        }
    }
}

// MARK: - Window controller

@MainActor
final class TranscriptWindowController {

    private let window: NSWindow

    init(store: TranscriptStore) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "FlowDraft Transcript"
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("FlowDraftTranscript")
        window.contentView = NSHostingView(rootView: TranscriptView(store: store))
        window.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
        window.level = .normal
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
