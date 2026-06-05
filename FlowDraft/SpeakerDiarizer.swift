//
//  SpeakerDiarizer.swift
//  FlowDraft
//
//  Real-time speaker diarization via Deepgram's streaming WebSocket. Groq Whisper
//  cannot tell speakers apart, so when "Identify speakers" is on we route the
//  captured 16 kHz mono PCM to Deepgram (which transcribes AND clusters by voice,
//  returning per-word `speaker` indices), assemble per-speaker segments, and hand
//  the English text off to Groq for Bangla translation. Each speaker becomes an
//  `AudioSource` ("Speaker 1", "Speaker 2", …) so the rest of the app labels and
//  groups it exactly like an app source.
//
//  Requires a Deepgram API key (free tier) in the environment as `DEEPGRAM_API_KEY`
//  or in `~/.flowdraft/config` (a `DEEPGRAM_API_KEY=...` line). Diarization quality
//  depends on the provider; overlapping speech and very similar voices are hard.
//

import Foundation

/// A finalized run of words attributed to one speaker.
struct DiarizedSegment: Sendable {
    let speaker: Int       // Deepgram's 0-based speaker index
    let text: String       // English text for this speaker run
}

actor SpeakerDiarizer {

    enum DiarizerError: LocalizedError {
        case missingKey
        var errorDescription: String? {
            switch self {
            case .missingKey:
                return "Speaker ID needs a Deepgram key. Add DEEPGRAM_API_KEY=... to ~/.flowdraft/config, then Start again."
            }
        }
    }

    private let apiKey: String
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var continuation: AsyncStream<DiarizedSegment>.Continuation?
    private var receiveTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?

    init() throws {
        guard let key = Self.resolveKey(), !key.isEmpty else { throw DiarizerError.missingKey }
        self.apiKey = key
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        self.session = URLSession(configuration: cfg)
    }

    // MARK: Lifecycle

    /// Open the streaming connection and return a stream of finalized per-speaker
    /// segments. Audio is fed in via `send(pcm:)`.
    func start() -> AsyncStream<DiarizedSegment> {
        let (stream, cont) = AsyncStream<DiarizedSegment>.makeStream(of: DiarizedSegment.self)
        continuation = cont

        var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        comps.queryItems = [
            .init(name: "model", value: "nova-2"),
            .init(name: "diarize", value: "true"),
            .init(name: "punctuate", value: "true"),
            .init(name: "smart_format", value: "true"),
            .init(name: "language", value: AppConfig.sourceLanguage),
            .init(name: "encoding", value: "linear16"),
            .init(name: "sample_rate", value: String(Int(AppConfig.targetSampleRate))),
            .init(name: "channels", value: "1"),
            .init(name: "interim_results", value: "false")
        ]
        var request = URLRequest(url: comps.url!)
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")

        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()

        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        keepAliveTask = Task { [weak self] in await self?.keepAliveLoop() }
        return stream
    }

    /// Send one block of 16 kHz mono linear-16 PCM (no WAV header).
    func send(pcm: Data) {
        task?.send(.data(pcm)) { _ in }   // fire-and-forget; errors surface on the receive loop
    }

    /// Flush and close. Deepgram returns any buffered final results, then ends.
    func finish() {
        keepAliveTask?.cancel(); keepAliveTask = nil
        receiveTask?.cancel(); receiveTask = nil
        if let task {
            task.send(.string("{\"type\":\"CloseStream\"}")) { _ in }
            task.cancel(with: .goingAway, reason: nil)
        }
        task = nil
        continuation?.finish()
        continuation = nil
    }

    // MARK: Connection loops

    private func receiveLoop() async {
        guard let task else { return }
        while !Task.isCancelled {
            do {
                switch try await task.receive() {
                case .string(let text): handle(text)
                case .data(let data): if let text = String(data: data, encoding: .utf8) { handle(text) }
                @unknown default: break
                }
            } catch {
                break   // socket closed / errored — end the stream
            }
        }
        continuation?.finish()
    }

    /// Deepgram closes idle connections (~10 s). We gate silence, so during quiet
    /// spells no audio is sent — keepalives hold the socket open.
    private func keepAliveLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if Task.isCancelled { break }
            task?.send(.string("{\"type\":\"KeepAlive\"}")) { _ in }
        }
    }

    // MARK: Result parsing

    /// Parse a Deepgram "Results" message, group its words into consecutive
    /// same-speaker runs, and yield each run as a segment.
    private func handle(_ json: String) {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let channel = obj["channel"] as? [String: Any],
              let alternatives = channel["alternatives"] as? [[String: Any]],
              let words = alternatives.first?["words"] as? [[String: Any]], !words.isEmpty
        else { return }

        var runs: [(speaker: Int, tokens: [String])] = []
        for word in words {
            let speaker = (word["speaker"] as? NSNumber)?.intValue ?? 0
            let token = (word["punctuated_word"] as? String) ?? (word["word"] as? String) ?? ""
            guard !token.isEmpty else { continue }
            if !runs.isEmpty, runs[runs.count - 1].speaker == speaker {
                runs[runs.count - 1].tokens.append(token)
            } else {
                runs.append((speaker, [token]))
            }
        }

        for run in runs {
            let text = run.tokens.joined(separator: " ")
            continuation?.yield(DiarizedSegment(speaker: run.speaker, text: text))
        }
    }

    // MARK: Key resolution (mirrors GroqTranslationManager)

    private static func resolveKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["DEEPGRAM_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".flowdraft/config")
        guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let eq = line.firstIndex(of: "="),
               line[..<eq].trimmingCharacters(in: .whitespaces) == "DEEPGRAM_API_KEY" {
                return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}
