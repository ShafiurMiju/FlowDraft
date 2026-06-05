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

    /// Bundle identifier of the macOS Zoom client.
    static let zoomBundleID = "us.zoom.xos"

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

    /// Fast, low-latency chat model. Replaces the **decommissioned**
    /// `llama3-8b-8192` (shut down 2025-08-30). Swap to `llama-3.3-70b-versatile`
    /// for higher translation quality at the cost of latency.
    static let translationModel = "llama-3.1-8b-instant"

    /// Spoken language of the meeting (improves Whisper accuracy/latency).
    static let sourceLanguage = "en"

    /// Max simultaneous transcribe+translate round-trips. Decouples per-chunk
    /// network latency from the capture cadence so a slow/retried request can't
    /// stall newer audio and make subtitles fall permanently behind.
    static let maxConcurrentRequests = 3

    /// The exact translator system prompt — used verbatim, do not soften.
    static let translatorSystemPrompt = "You are a professional real-time subtitle translator for an app named FlowDraft. Translate the following conversational English text into natural, accurate, and fluid Bangla (Bengali). Output ONLY the final Bangla translation. Do not include any explanations, greetings, quotes, or conversational filler."
}

// MARK: - Audio chunk

/// A finished, self-contained WAV file (16 kHz mono 16-bit) ready to upload.
struct AudioChunk: Sendable, Identifiable {
    /// Strictly increasing sequence number. Used by the pipeline to keep the
    /// freshest subtitle on screen ("newest wins").
    let id: UInt64
    /// Complete WAV file bytes (RIFF header + PCM).
    let wav: Data
    /// When the chunk was finalized.
    let capturedAt: Date
}

// MARK: - Status

enum CaptureStatus: Equatable, Sendable {
    case idle
    case requestingPermission
    case waitingForZoom
    case capturing
    case stopped
    case error(String)
}

extension CaptureStatus {
    var label: String {
        switch self {
        case .idle:                 return "Idle"
        case .requestingPermission: return "Awaiting permission"
        case .waitingForZoom:       return "Looking for Zoom"
        case .capturing:            return "Live"
        case .stopped:              return "Stopped"
        case .error(let message):   return message
        }
    }

    var color: Color {
        switch self {
        case .capturing:            return .green
        case .waitingForZoom,
             .requestingPermission: return .yellow
        case .error:                return .red
        case .idle, .stopped:       return .gray
        }
    }
}

// MARK: - Errors

enum CaptureError: LocalizedError {
    case zoomNotRunning
    case noDisplay
    case screenRecordingDenied
    case streamSetupFailed(String)
    case streamStopped(String)

    var errorDescription: String? {
        switch self {
        case .zoomNotRunning:
            return "Zoom isn’t running. Start your meeting, then press Start."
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

// MARK: - View model

/// The single source of truth the overlay observes. MainActor-isolated; the
/// translation pipeline hops here to publish results.
@MainActor
@Observable
final class TranslationViewModel {
    var status: CaptureStatus = .idle
    var englishText: String = ""
    var banglaText: String = ""
    var lastUpdate: Date = .distantPast

    /// Highest chunk id shown so far. The authoritative newest-wins guard lives
    /// here, on the main actor that owns the displayed text, so a late, stale
    /// completion can never overwrite a newer subtitle regardless of how the
    /// pipeline's tasks interleave.
    private(set) var lastShownID: UInt64 = 0

    func update(id: UInt64, english: String, bangla: String) {
        guard id > lastShownID else { return }
        lastShownID = id
        englishText = english
        banglaText = bangla
        lastUpdate = Date()
    }

    func clearTranscript() {
        englishText = ""
        banglaText = ""
    }
}
