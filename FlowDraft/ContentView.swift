//
//  ContentView.swift
//  FlowDraft
//
//  The overlay subtitle UI: a sleek dark capsule with a small status row and a
//  LIVE, auto-scrolling transcript feed — translated lines accumulate, newest at
//  the bottom, and the view scrolls to the latest on its own (the panel is
//  click-through, so there's no manual scrolling). Each line is labeled with the
//  app it came from.
//

import SwiftUI

/// Carries the live feed's content-bottom Y (in the scroll view's coordinate
/// space) up to the view, used to detect whether the user is at the bottom.
private struct FeedBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ContentView: View {

    /// Observed view model. `@Observable` means SwiftUI tracks exactly the
    /// properties read in `body` and re-renders the hosting view on change.
    var viewModel: TranslationViewModel

    /// Preferred Bengali display font. `.custom` gracefully falls back to the
    /// system font (which already renders Bengali) if the font isn't installed.
    private let banglaFont = "Noto Sans Bengali"

    /// How many recent lines to render. The panel shows the tail; older lines
    /// remain in the full Transcript window.
    private let visibleHistory = 60

    private let bottomAnchor = "feed-bottom"
    private let feedSpace = "feed-space"

    /// True while the feed is scrolled to (near) the bottom. Auto-scroll on new
    /// lines only happens when this holds, so scrolling up to read back doesn't
    /// get yanked down by the next line.
    @State private var atBottom = true

    /// Window resize plumbing (supplied by the overlay controller). `currentSize`
    /// reads the panel's size at drag start; `applySize` sets it (top-left fixed).
    var currentSize: () -> CGSize = { .zero }
    var applySize: (CGSize) -> Void = { _ in }
    @State private var dragStartSize: CGSize?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            statusRow
            Divider().overlay(Color.white.opacity(0.10))
            transcriptFeed
        }
        .padding(.horizontal, 20)
        .padding(.top, 13)
        .padding(.bottom, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(capsule)
        .overlay(alignment: .bottomTrailing) { resizeGrip }
        .padding(12)
    }

    /// Draggable resize handle in the bottom-right corner.
    private var resizeGrip: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white.opacity(0.4))
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .help("Drag to resize")
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let start = dragStartSize ?? currentSize()
                        if dragStartSize == nil { dragStartSize = start }
                        applySize(CGSize(width: start.width + value.translation.width,
                                         height: start.height + value.translation.height))
                    }
                    .onEnded { _ in dragStartSize = nil }
            )
            .padding(.trailing, 16)
            .padding(.bottom, 14)
    }

    // MARK: Live feed

    private var transcriptFeed: some View {
        let entries = Array(viewModel.history.suffix(visibleHistory))
        let latestID = viewModel.history.last?.id
        let paragraphs = Self.paragraphs(from: entries, latestID: latestID)
        return GeometryReader { outer in
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if paragraphs.isEmpty {
                            Text("শোনা হচ্ছে…")   // "Listening…"
                                .font(.custom(banglaFont, size: 25).weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(paragraphs) { paragraph in
                            paragraphView(paragraph).id(paragraph.id)
                        }
                        Color.clear.frame(height: 1).id(bottomAnchor)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Report the content's bottom relative to the scroll view so we
                    // can tell whether the user is parked at the bottom.
                    .background(GeometryReader { inner in
                        Color.clear.preference(
                            key: FeedBottomKey.self,
                            value: inner.frame(in: .named(feedSpace)).maxY)
                    })
                }
                .coordinateSpace(name: feedSpace)
                .onPreferenceChange(FeedBottomKey.self) { contentMaxY in
                    atBottom = contentMaxY <= outer.size.height + 28
                }
                .onChange(of: viewModel.lastUpdate) {
                    guard atBottom else { return }   // don't fight a user reading back
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func paragraphView(_ paragraph: Paragraph) -> some View {
        // The paragraph containing the newest line is shown brightest; earlier
        // paragraphs are dimmed so attention stays on the live text.
        VStack(alignment: .leading, spacing: 5) {
            if !paragraph.source.isSystem {
                sourceChip(paragraph.source.name, prominent: paragraph.containsLatest)
            }
            Text(paragraph.text)
                .font(.custom(banglaFont, size: 18).weight(paragraph.containsLatest ? .medium : .regular))
                .foregroundStyle(.white.opacity(paragraph.containsLatest ? 1.0 : 0.58))
                .lineSpacing(5)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.5), radius: 1.5, y: 1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A run of consecutive same-source lines joined into one flowing paragraph.
    fileprivate struct Paragraph: Identifiable {
        let id: UInt64               // id of the last line in the run (stable anchor)
        let source: AudioSource
        let text: String
        let containsLatest: Bool
    }

    /// Group consecutive entries from the same source into flowing paragraphs; a
    /// new paragraph starts only when the source changes.
    fileprivate static func paragraphs(from entries: [TranscriptEntry], latestID: UInt64?) -> [Paragraph] {
        var groups: [(source: AudioSource, lastID: UInt64, parts: [String], hasLatest: Bool)] = []
        for entry in entries {
            let isLatest = entry.id == latestID
            if var last = groups.last, last.source.bundleID == entry.source.bundleID {
                last.parts.append(entry.bangla)
                last.lastID = entry.id
                last.hasLatest = last.hasLatest || isLatest
                groups[groups.count - 1] = last
            } else {
                groups.append((entry.source, entry.id, [entry.bangla], isLatest))
            }
        }
        return groups.map {
            Paragraph(id: $0.lastID, source: $0.source,
                      text: $0.parts.joined(separator: " "), containsLatest: $0.hasLatest)
        }
    }

    /// A small rounded pill showing the source app's name.
    private func sourceChip(_ name: String, prominent: Bool) -> some View {
        Text(name)
            .font(.system(size: prominent ? 10.5 : 9.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(prominent ? 0.9 : 0.55))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(prominent ? 0.16 : 0.08))
            )
            .fixedSize()
    }

    private var statusRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(viewModel.status.color)
                .frame(width: 8, height: 8)
                .shadow(color: viewModel.status.color.opacity(0.8), radius: 3)
            Text(viewModel.status.label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("FlowDraft")
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.35))
                .tracking(0.5)
        }
    }

    private var capsule: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return shape
            .fill(.ultraThinMaterial)
            .overlay(shape.fill(Color.black.opacity(0.5)))
            .overlay(shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 1))
            .compositingGroup()
            .shadow(color: .black.opacity(0.45), radius: 20, y: 9)
    }
}

#Preview {
    let vm = TranslationViewModel(store: TranscriptStore())
    vm.status = .capturing
    vm.update(source: AudioSource(bundleID: "us.zoom.xos", name: "Zoom"), id: 1,
              english: "Right, so our console app prints hello world.",
              bangla: "ঠিক আছে, তাহলে আমাদের কনসোল অ্যাপটি হ্যালো ওয়ার্ল্ড প্রিন্ট করে।")
    vm.update(source: AudioSource(bundleID: "us.zoom.xos", name: "Zoom"), id: 2,
              english: "Today we will talk about variables and functions.",
              bangla: "আজ আমরা ভেরিয়েবল এবং ফাংশন নিয়ে আলোচনা করব।")
    return ContentView(viewModel: vm)
        .frame(width: 760, height: 300)
        .background(.black)
}
