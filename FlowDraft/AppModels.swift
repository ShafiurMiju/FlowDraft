//
//  AppModels.swift
//  FlowDraft
//
//  Central configuration, the audio-chunk value type, status + error enums,
//  and the @MainActor view model that the UI observes.
//

import Foundation
import AVFoundation
import SwiftUI

// MARK: - Configuration

/// Immutable, process-wide configuration. Tune chunk length and models here.
enum AppConfig {

    // --- Capture target ---------------------------------------------------

    /// Bundle identifier of the macOS Zoom client. Used as the default capture
    /// selection so the app behaves as before out of the box.
    static let zoomBundleID = "us.zoom.xos"

    /// Our own bundle id — never captured (we'd just translate our own output).
    static let ownBundleID = "com.flowdraft.app"

    /// Safety cap for **auto-track** mode: capturing one ScreenCaptureKit stream
    /// per running app is cheap while silent (the RMS gate suppresses idle apps),
    /// but we still bound the number of live streams to protect CPU. Apps beyond
    /// this many are dropped (and logged). User-selected apps are never capped.
    static let maxAutoSources = 6

    // --- Chunking ---------------------------------------------------------

    /// Length of each audio slice sent to Groq.
    ///
    /// 2.5 s balances latency against transcription context. NOTE: Groq bills a
    /// **10-second minimum** per `/audio/transcriptions` request, so very short
    /// chunks cost more per minute of real audio. Raise this (e.g. 5–8 s) to cut
    /// cost at the price of a little extra latency.
    static let chunkDuration: TimeInterval = 2.5

    /// Canonical Whisper input rate. Whisper downsamples to 16 kHz mono server-side
    /// anyway, so converting client-side shrinks the upload and lowers latency.
    static let targetSampleRate: Double = 16_000
    static let targetChannels: AVAudioChannelCount = 1

    /// Source capture format requested from ScreenCaptureKit.
    static let captureSampleRate: Int = 48_000
    static let captureChannelCount: Int = 2

    /// Chunks whose normalized RMS energy is below this (0...1) are treated as
    /// silence and never sent to the API. Prevents Whisper "thank you"/"you"
    /// hallucinations on silence and saves quota.
    static let silenceRMSThreshold: Float = 0.0045

    // --- Groq -------------------------------------------------------------

    static let groqBaseURL = URL(string: "https://api.groq.com/openai/v1")!

    /// Fastest current transcription model (~216x real-time). `whisper-large-v3`
    /// is slightly more accurate but slower; `distil-whisper*` is decommissioned.
    static let transcriptionModel = "whisper-large-v3-turbo"

    /// Translation model. `llama-3.3-70b-versatile` produces clearer, more natural
    /// Bangla (and sensibly keeps technical terms like ".NET"/"compile" in English)
    /// than the faster `llama-3.1-8b-instant` — a better fit for understandable
    /// subtitles. NOTE: avoid reasoning models (e.g. qwen3) here: they emit
    /// `<think>…</think>` that would corrupt the subtitle text.
    static let translationModel = "llama-3.3-70b-versatile"

    /// Spoken language of the meeting (improves Whisper accuracy/latency).
    static let sourceLanguage = "en"

    /// Max simultaneous transcribe+translate round-trips. Decouples per-chunk
    /// network latency from the capture cadence so a slow/retried request can't
    /// stall newer audio and make subtitles fall permanently behind.
    static let maxConcurrentRequests = 3

    /// The translator system prompt. Optimizes for an *understandable* subtitle:
    /// convey meaning in natural conversational Bangla rather than a literal
    /// word-for-word rendering, and keep well-known technical terms in English.
    static let translatorSystemPrompt = """
    You are an expert interpreter creating Bangla (Bengali) subtitles from spoken English.
    Convey the speaker's MEANING in clear, natural, easy-to-understand conversational Bangla — \
    NOT a literal word-for-word translation. Rephrase so a Bangla speaker instantly understands.
    Keep widely-known technical terms, product names, and code in English (e.g. .NET, compile, \
    function, variable, console, app, API), since the audience is technical.
    If the input is a sentence fragment, translate it naturally as a fragment.
    Output ONLY the Bangla subtitle text — no explanations, notes, quotes, romanization, or English gloss.
    """
}

// MARK: - Audio source

/// The application a chunk's audio was captured from. `bundleID` is the stable
/// identity (used for de-dup, selection, and per-source ordering); `name` is the
/// human label shown in the overlay and the menu.
struct AudioSource: Sendable, Identifiable, Hashable {
    let bundleID: String
    let name: String
    var id: String { bundleID }

    /// Sentinel source used when capturing the whole system (mixed) audio, where
    /// no single app can be attributed.
    static let system = AudioSource(bundleID: "__system__", name: "System Audio")

    /// The whole-system sentinel — no per-app label worth showing in the UI.
    var isSystem: Bool { bundleID == AudioSource.system.bundleID }
}

/// Which apps capture should listen to.
/// - `.systemWide` — the entire display's audio (everything you hear), one mixed
///   stream. Most reliable (works for browsers/Electron whose audio lives in
///   helper processes), at the cost of per-app attribution.
/// - `.auto`  — one stream per running app with audio (bounded by `maxAutoSources`).
/// - `.apps`  — an explicit, user-chosen set of bundle identifiers.
enum CaptureSelection: Sendable, Equatable {
    case systemWide
    case auto
    case apps(Set<String>)

    var isAuto: Bool { if case .auto = self { return true }; return false }
    var isSystemWide: Bool { if case .systemWide = self { return true }; return false }
}

/// Which service translates English → Bangla.
/// - `.groq`   — Llama on Groq: natural, follows style (keeps tech terms in English).
/// - `.google` — Google Cloud Translation v2: faithful/literal, very reliable
///   (transliterates technical terms). Needs `GOOGLE_TRANSLATE_API_KEY`.
enum TranslatorKind: String, Sendable, Equatable {
    case groq
    case google
}

// MARK: - Audio chunk

/// A finished, self-contained WAV file (16 kHz mono 16-bit) ready to upload.
struct AudioChunk: Sendable, Identifiable {
    /// Per-source strictly increasing sequence number. Used by the pipeline to
    /// keep the freshest subtitle on screen ("newest wins") **within a source**.
    /// Sequences are independent across sources, so newest-wins is per-source.
    let id: UInt64
    /// Complete WAV file bytes (RIFF header + PCM).
    let wav: Data
    /// When the chunk was finalized.
    let capturedAt: Date
    /// The app this audio came from.
    let source: AudioSource
}

// MARK: - Status

enum CaptureStatus: Equatable, Sendable {
    case idle
    case requestingPermission
    case waitingForAudio
    case capturing
    case stopped
    case error(String)
}

extension CaptureStatus {
    var label: String {
        switch self {
        case .idle:                 return "Idle"
        case .requestingPermission: return "Awaiting permission"
        case .waitingForAudio:      return "Looking for audio"
        case .capturing:            return "Live"
        case .stopped:              return "Stopped"
        case .error(let message):   return message
        }
    }

    var color: Color {
        switch self {
        case .capturing:            return .green
        case .waitingForAudio,
             .requestingPermission: return .yellow
        case .error:                return .red
        case .idle, .stopped:       return .gray
        }
    }
}

// MARK: - Errors

enum CaptureError: LocalizedError {
    case noAudioSources
    case noDisplay
    case screenRecordingDenied
    case streamSetupFailed(String)
    case streamStopped(String)

    var errorDescription: String? {
        switch self {
        case .noAudioSources:
            return "No capturable apps are running. Open the app you want to translate (or turn on Auto-track all audio), then press Start."
        case .noDisplay:
            return "No display available to capture."
        case .screenRecordingDenied:
            return "Screen Recording permission is required. Enable FlowDraft in System Settings ▸ Privacy & Security ▸ Screen Recording, then relaunch."
        case .streamSetupFailed(let why):
            return "Couldn’t start audio capture: \(why)"
        case .streamStopped(let why):
            return "Capture stopped: \(why)"
        }
    }
}

enum GroqError: LocalizedError {
    case missingAPIKey
    case missingGoogleKey
    case invalidResponse
    case unauthorized
    case rateLimited(retryAfter: TimeInterval)
    case serverError(status: Int, body: String)
    case httpError(status: Int, body: String)
    case decoding(String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "No Groq API key. Set GROQ_API_KEY or create ~/.flowdraft/config."
        case .missingGoogleKey:
            return "Google translator selected but no key. Add GOOGLE_TRANSLATE_API_KEY=... to ~/.flowdraft/config, then Start again."
        case .invalidResponse:
            return "Malformed network response from Groq."
        case .unauthorized:
            return "Groq rejected the API key (401/403). Check GROQ_API_KEY."
        case .rateLimited(let after):
            return "Rate limited by Groq (429). Retry after \(String(format: "%.1f", after))s."
        case .serverError(let status, _):
            return "Groq server error (\(status))."
        case .httpError(let status, let body):
            return "Groq HTTP \(status): \(body.prefix(160))"
        case .decoding(let detail):
            return "Couldn’t decode Groq response: \(detail.prefix(160))"
        case .transport(let detail):
            return "Network error: \(detail)"
        }
    }
}

// MARK: - Transcript line

/// The latest translated line for one source. One line is kept per source so the
/// overlay can show, e.g., a Zoom line and a Chrome line side by side and label
/// each with the app it came from.
struct TranscriptLine: Identifiable, Sendable {
    let source: AudioSource
    var english: String
    var bangla: String
    var updatedAt: Date
    /// Highest per-source chunk id shown — the newest-wins guard for this source.
    var sequence: UInt64
    var id: String { source.bundleID }
}

/// One immutable line in the full running transcript (append-only history),
/// distinct from `TranscriptLine` which is the latest-per-source live view.
struct TranscriptEntry: Identifiable, Sendable {
    let id: UInt64           // monotonic across all sources, in arrival order
    let source: AudioSource
    let english: String
    let bangla: String
    let at: Date
}

// MARK: - View model

/// The single source of truth the overlay observes. MainActor-isolated; the
/// translation pipeline hops here to publish results.
@MainActor
@Observable
final class TranslationViewModel {
    var status: CaptureStatus = .idle
    var lastUpdate: Date = .distantPast

    /// Persistent, session-based transcript store. Each published line is also
    /// appended to the live session here (which writes it to disk).
    let store: TranscriptStore

    init(store: TranscriptStore) {
        self.store = store
    }

    /// Latest line per source, keyed by bundle id. The authoritative
    /// newest-wins guard lives here (per source), on the main actor that owns the
    /// displayed text, so a late, stale completion can't clobber a newer line.
    private(set) var lines: [String: TranscriptLine] = [:]

    /// Lines most-recently-updated first — the order the overlay renders them.
    var orderedLines: [TranscriptLine] {
        lines.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The freshest line across all sources (the "primary" subtitle).
    var mostRecent: TranscriptLine? { orderedLines.first }

    /// Append-only full transcript, oldest → newest, shown in the Transcript window.
    private(set) var history: [TranscriptEntry] = []
    private var historyCounter: UInt64 = 0
    /// Keep memory bounded over very long sessions.
    private let historyLimit = 2000

    func update(source: AudioSource, id: UInt64, english: String, bangla: String) {
        if let existing = lines[source.bundleID], id <= existing.sequence { return }
        let now = Date()
        lines[source.bundleID] = TranscriptLine(
            source: source, english: english, bangla: bangla,
            updatedAt: now, sequence: id
        )
        lastUpdate = now

        historyCounter &+= 1
        history.append(TranscriptEntry(id: historyCounter, source: source, english: english, bangla: bangla, at: now))
        if history.count > historyLimit { history.removeFirst(history.count - historyLimit) }

        // Persist to the live session (session-wise, on disk).
        store.append(source: source, id: id, english: english, bangla: bangla)
    }

    func clearTranscript() {
        lines.removeAll()
        history.removeAll()
    }
}
