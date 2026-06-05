//
//  TranscriptStore.swift
//  FlowDraft
//
//  Session-based transcript storage, persisted to local disk so past sessions
//  survive relaunches. A *session* spans one continuous translating run (from the
//  user pressing Start to Stop/Quit) and survives internal restarts like changing
//  the audio source or translator. Each session is one JSON file in
//  ~/.flowdraft/transcripts/, written as lines arrive (atomic, off the main actor).
//

import Foundation

/// One translated line as stored on disk.
struct StoredLine: Codable, Identifiable, Sendable {
    let id: UInt64
    let sourceBundleID: String
    let sourceName: String
    let english: String
    let bangla: String
    let at: Date

    var isSystem: Bool { sourceBundleID == AudioSource.system.bundleID }
}

/// One translating session and its lines.
struct TranscriptSession: Codable, Identifiable, Sendable {
    let id: String          // sortable timestamp id, also the filename stem
    let startedAt: Date
    var endedAt: Date?
    var lines: [StoredLine]

    var isLive: Bool { endedAt == nil }
}

@MainActor
@Observable
final class TranscriptStore {

    /// All sessions, newest first. The live session (if any) is at index 0.
    private(set) var sessions: [TranscriptSession] = []
    /// Index of the in-progress session, if translating.
    private var liveIndex: Int?

    private let directory: URL

    init() {
        directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".flowdraft/transcripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        loadAll()
    }

    var currentSessionID: String? { liveIndex.map { sessions[$0].id } }

    // MARK: Session lifecycle

    /// Start a new live session (call when the user starts translating).
    func beginSession() {
        let now = Date()
        let session = TranscriptSession(id: Self.makeID(now), startedAt: now, endedAt: nil, lines: [])
        sessions.insert(session, at: 0)
        liveIndex = 0
        persist(session)
    }

    /// Append a translated line to the live session (no-op if none).
    func append(source: AudioSource, id: UInt64, english: String, bangla: String) {
        guard let i = liveIndex else { return }
        sessions[i].lines.append(StoredLine(
            id: id, sourceBundleID: source.bundleID, sourceName: source.name,
            english: english, bangla: bangla, at: Date()))
        persist(sessions[i])
    }

    /// Finalize the live session (call on Stop/Quit).
    func endSession() {
        guard let i = liveIndex else { return }
        sessions[i].endedAt = Date()
        let finished = sessions[i]
        liveIndex = nil
        // Drop empty sessions (started but nothing was said) instead of saving clutter.
        if finished.lines.isEmpty {
            sessions.remove(at: i)
            try? FileManager.default.removeItem(at: fileURL(finished.id))
        } else {
            persist(finished)
        }
    }

    /// Delete a stored session (file + memory).
    func delete(_ session: TranscriptSession) {
        if liveIndex != nil, sessions[liveIndex!].id == session.id { liveIndex = nil }
        sessions.removeAll { $0.id == session.id }
        if let live = sessions.firstIndex(where: { $0.isLive }) { liveIndex = live } else { liveIndex = nil }
        try? FileManager.default.removeItem(at: fileURL(session.id))
    }

    // MARK: Persistence

    private func fileURL(_ id: String) -> URL { directory.appendingPathComponent("\(id).json") }

    private func persist(_ session: TranscriptSession) {
        let url = fileURL(session.id)
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(session) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func loadAll() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) else { return }
        let decoder = JSONDecoder()
        var loaded: [TranscriptSession] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               var session = try? decoder.decode(TranscriptSession.self, from: data) {
                // Anything loaded from disk is a past session, never live.
                if session.endedAt == nil { session.endedAt = session.lines.last?.at ?? session.startedAt }
                loaded.append(session)
            }
        }
        sessions = loaded.sorted { $0.startedAt > $1.startedAt }
        liveIndex = nil
    }

    /// Sortable, filename-safe id: `2026-06-05T16-55-00-AB12`.
    private static func makeID(_ date: Date) -> String {
        let stamp = idFormatter.string(from: date)
        return "\(stamp)-\(UUID().uuidString.prefix(4))"
    }

    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f
    }()
}
