//
//  GroqTranslationManager.swift
//  FlowDraft
//
//  Two-stage Groq pipeline per audio chunk:
//    1. POST /audio/transcriptions  (whisper-large-v3-turbo)  -> English text
//    2. POST /chat/completions      (llama-3.1-8b-instant)     -> Bangla text
//  then publishes the Bangla line to the MainActor view model, tagged with the
//  app the audio came from.
//
//  Backpressure / ordering
//  ------------------------
//  Chunks are processed with **bounded concurrency** (maxConcurrentRequests) so a
//  slow or retried round-trip can't stall newer audio. The only serialized point
//  is publishing, gated by a strict `>` sequence check **per source** so the
//  freshest subtitle for each app always wins and a late, stale completion can
//  never clobber a newer line. (Sequences are independent across sources, so the
//  guard is keyed by bundle id.)
//

import Foundation

actor GroqTranslationManager {

    /// Groq key — used for Whisper STT and (when selected) Groq translation.
    private let apiKey: String?
    /// Google Cloud Translation key — used only when the Google translator is selected.
    private let googleKey: String?
    /// Which service translates English → Bangla.
    private let translatorKind: TranslatorKind
    private let session: URLSession
    private weak var viewModel: TranslationViewModel?

    /// Highest sequence id already shown, **per source** (keyed by bundle id).
    /// Publishing is the one serialized step.
    private var lastPublishedSequence: [String: UInt64] = [:]

    init(viewModel: TranslationViewModel, translatorKind: TranslatorKind) throws {
        self.translatorKind = translatorKind
        self.apiKey = Self.resolveKey(named: "GROQ_API_KEY", barePrefix: "gsk_")
        self.googleKey = Self.resolveKey(named: "GOOGLE_TRANSLATE_API_KEY", barePrefix: nil)
        self.viewModel = viewModel

        // Fail fast if the selected translator's key is missing.
        switch translatorKind {
        case .groq:
            guard let key = apiKey, !key.isEmpty else { throw GroqError.missingAPIKey }
        case .google:
            guard let key = googleKey, !key.isEmpty else { throw GroqError.missingGoogleKey }
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.waitsForConnectivity = true
        self.session = URLSession(configuration: cfg)
    }

    // MARK: Pipeline

    /// Drain the chunk stream, processing up to `maxConcurrentRequests` chunks at
    /// once. Returns when the stream finishes (capture stopped) or the task is
    /// cancelled.
    func run(chunks: AsyncStream<AudioChunk>) async {
        await withTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for await chunk in chunks {
                if Task.isCancelled { break }
                while inFlight >= AppConfig.maxConcurrentRequests {
                    _ = await group.next()
                    inFlight -= 1
                }
                group.addTask { [weak self] in await self?.process(chunk) }
                inFlight += 1
            }
            await group.waitForAll()
        }
    }

    /// Translate already-transcribed English (e.g. from the diarizer) for a given
    /// source/speaker and publish it. Reuses the same translate→publish path as the
    /// Whisper pipeline, including the per-source newest-wins guard.
    func translateAndPublish(source: AudioSource, id: UInt64, english: String) async {
        let trimmed = english.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isMeaningful(trimmed) else { return }
        do {
            let bangla = try await translate(english: trimmed)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bangla.isEmpty else { return }
            await publish(source: source, id: id, english: trimmed, bangla: bangla)
        } catch let error as GroqError {
            await report(error)
        } catch is CancellationError {
            // shutting down
        } catch {
            await report(.transport(error.localizedDescription))
        }
    }

    private func process(_ chunk: AudioChunk) async {
        do {
            let english = try await transcribe(wav: chunk.wav)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard isMeaningful(english) else { return }

            let bangla = try await translate(english: english)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bangla.isEmpty else { return }   // never blank a good subtitle

            await publish(source: chunk.source, id: chunk.id, english: english, bangla: bangla)
        } catch let error as GroqError {
            await report(error)
        } catch is CancellationError {
            // Pipeline shutting down — ignore.
        } catch {
            await report(.transport(error.localizedDescription))
        }
    }

    /// Publish only if this chunk is newer than what's on screen **for its
    /// source**. The check and the sequence update happen with no intervening
    /// `await`, so they're atomic within the actor even though `process` runs
    /// concurrently.
    private func publish(source: AudioSource, id: UInt64, english: String, bangla: String) async {
        guard id > (lastPublishedSequence[source.bundleID] ?? 0) else { return }   // cheap per-source early-out
        lastPublishedSequence[source.bundleID] = id
        await MainActor.run { [weak viewModel] in
            viewModel?.update(source: source, id: id, english: english, bangla: bangla)   // authoritative guard lives here
        }
    }

    private func report(_ error: GroqError) async {
        NSLog("FlowDraft: \(error.localizedDescription)")
        await MainActor.run { [weak viewModel] in
            viewModel?.status = .error(error.localizedDescription)
        }
    }

    // MARK: Stage 1 — transcription (multipart/form-data)

    private func transcribe(wav: Data) async throws -> String {
        let url = AppConfig.groqBaseURL.appendingPathComponent("audio/transcriptions")
        let boundary = "FlowDraft-\(UUID().uuidString)"

        guard let apiKey else { throw GroqError.missingAPIKey }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.appendString("--\(boundary)\r\n")
            body.appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.appendString("\(value)\r\n")
        }
        field("model", AppConfig.transcriptionModel)
        field("language", AppConfig.sourceLanguage)
        field("response_format", "json")
        field("temperature", "0")

        body.appendString("--\(boundary)\r\n")
        body.appendString("Content-Disposition: form-data; name=\"file\"; filename=\"chunk.wav\"\r\n")
        body.appendString("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        body.appendString("\r\n")
        body.appendString("--\(boundary)--\r\n")

        let data = try await perform(request, body: body)
        do {
            return try JSONDecoder().decode(TranscriptionResponse.self, from: data).text
        } catch {
            throw Self.envelopeOrDecodeError(data)
        }
    }

    // MARK: Stage 2 — translation (Groq LLM or Google Cloud Translation)

    /// Route to the selected translator.
    private func translate(english: String) async throws -> String {
        switch translatorKind {
        case .groq:   return try await translateViaGroq(english: english)
        case .google: return try await translateViaGoogle(english: english)
        }
    }

    /// Google Cloud Translation v2 (REST). Faithful/literal; no style control, so
    /// it transliterates technical terms (API → এপিআই). Very reliable + fast.
    private func translateViaGoogle(english: String) async throws -> String {
        guard let googleKey else { throw GroqError.missingGoogleKey }
        var comps = URLComponents(string: "https://translation.googleapis.com/language/translate/v2")!
        comps.queryItems = [.init(name: "key", value: googleKey)]

        var request = URLRequest(url: comps.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload = GoogleTranslateRequest(q: [english], source: "en", target: "bn", format: "text")
        let body = try JSONEncoder().encode(payload)

        let data = try await perform(request, body: body)
        do {
            let text = try JSONDecoder().decode(GoogleTranslateResponse.self, from: data)
                .data.translations.first?.translatedText ?? ""
            return Self.htmlUnescaped(text)
        } catch {
            throw GroqError.decoding(Self.bodyString(data))
        }
    }

    /// Groq chat translation: natural, follows the system prompt (keeps tech terms
    /// in English, conversational tone).
    private func translateViaGroq(english: String) async throws -> String {
        guard let apiKey else { throw GroqError.missingAPIKey }
        let url = AppConfig.groqBaseURL.appendingPathComponent("chat/completions")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload = ChatRequest(
            model: AppConfig.translationModel,
            temperature: 0.3,
            messages: [
                .init(role: "system", content: AppConfig.translatorSystemPrompt),
                .init(role: "user", content: english)
            ]
        )
        let body = try JSONEncoder().encode(payload)

        let data = try await perform(request, body: body)
        do {
            return try JSONDecoder().decode(ChatResponse.self, from: data).choices.first?.message.content ?? ""
        } catch {
            throw Self.envelopeOrDecodeError(data)
        }
    }

    // MARK: Networking with retry

    private func perform(_ request: URLRequest, body: Data, maxAttempts: Int = 3) async throws -> Data {
        var attempt = 0
        while true {
            attempt += 1
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.upload(for: request, from: body)
                guard let http = response as? HTTPURLResponse else { throw GroqError.invalidResponse }

                switch http.statusCode {
                case 200...299:
                    return data
                case 401, 403:
                    throw GroqError.unauthorized
                case 429:
                    let wait = Self.retryAfter(from: http) ?? Self.backoff(attempt)
                    guard attempt < maxAttempts else { throw GroqError.rateLimited(retryAfter: wait) }
                    try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                case 500...599:
                    guard attempt < maxAttempts else {
                        throw GroqError.serverError(status: http.statusCode, body: Self.bodyString(data))
                    }
                    try await Task.sleep(nanoseconds: UInt64(Self.backoff(attempt) * 1_000_000_000))
                default:
                    throw GroqError.httpError(status: http.statusCode, body: Self.bodyString(data))
                }
            } catch let error as GroqError {
                throw error
            } catch let urlError as URLError {
                // Only retry clearly-transient, pre-response transport errors, so
                // we don't duplicate a request the server may already have processed.
                let transient: Set<URLError.Code> = [
                    .timedOut, .networkConnectionLost, .notConnectedToInternet,
                    .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed
                ]
                guard transient.contains(urlError.code), attempt < maxAttempts else {
                    throw GroqError.transport(urlError.localizedDescription)
                }
                try await Task.sleep(nanoseconds: UInt64(Self.backoff(attempt) * 1_000_000_000))
            }
        }
    }

    // MARK: Helpers

    /// Honor Groq's rate-limit headers: prefer `retry-after-ms` (sub-second),
    /// then `retry-after` seconds. Header lookups are case-insensitive on macOS.
    private static func retryAfter(from http: HTTPURLResponse) -> TimeInterval? {
        if let ms = http.value(forHTTPHeaderField: "retry-after-ms"), let v = Double(ms) { return v / 1000.0 }
        if let s = http.value(forHTTPHeaderField: "retry-after"), let v = Double(s) { return v }
        return nil
    }

    private static func backoff(_ attempt: Int) -> TimeInterval {
        let base = min(2.0, 0.25 * pow(2.0, Double(attempt - 1)))
        return base + Double.random(in: 0...0.2)   // jitter
    }

    private static func bodyString(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? "<non-utf8 body>"
    }

    /// If Groq returned a 200 with an OpenAI-style `{ "error": { "message" } }`
    /// envelope, surface that message; otherwise report a raw decode failure.
    private static func envelopeOrDecodeError(_ data: Data) -> GroqError {
        if let env = try? JSONDecoder().decode(GroqAPIErrorEnvelope.self, from: data) {
            return .httpError(status: 200, body: env.error.message)
        }
        return .decoding(bodyString(data))
    }

    /// Drop transcription artifacts. Whisper's silence hallucinations ("you",
    /// "thank you") are handled by the upstream RMS silence gate, so we only
    /// strip bracketed/parenthetical tags and pure punctuation here — real
    /// single-word utterances are preserved.
    private func isMeaningful(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let lower = text.lowercased()
        let artifacts: Set<String> = [
            "[silence]", "[ silence ]", "(silence)", "[music]", "[ music ]",
            "[blank_audio]", "[no audio]", "[inaudible]", "..."
        ]
        if artifacts.contains(lower) { return false }
        // Reject strings with no alphanumeric content (pure punctuation/brackets).
        return text.rangeOfCharacter(from: .alphanumerics) != nil
    }

    /// Resolve a named key from the environment, then `~/.flowdraft/config`
    /// (a `NAME=...` line, or — if `barePrefix` is given — a bare token starting
    /// with that prefix on its own line). Never hardcoded.
    private static func resolveKey(named name: String, barePrefix: String?) -> String? {
        if let env = ProcessInfo.processInfo.environment[name]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".flowdraft/config")
        guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let eq = line.firstIndex(of: "=") {
                if line[..<eq].trimmingCharacters(in: .whitespaces) == name {
                    return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                }
            } else if let barePrefix, line.hasPrefix(barePrefix) {
                return line   // bare key on its own line (validated prefix avoids junk tokens)
            }
        }
        return nil
    }

    /// Minimal HTML-entity unescape — Google v2 may escape `'`, `"`, `&` even with
    /// `format=text`.
    private static func htmlUnescaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

// MARK: - Wire types

private struct TranscriptionResponse: Decodable {
    let text: String
}

private struct GoogleTranslateRequest: Encodable {
    let q: [String]
    let source: String
    let target: String
    let format: String
}

private struct GoogleTranslateResponse: Decodable {
    struct DataField: Decodable { let translations: [Translation] }
    struct Translation: Decodable { let translatedText: String }
    let data: DataField
}

private struct ChatRequest: Encodable {
    struct Message: Encodable { let role: String; let content: String }
    let model: String
    let temperature: Double
    let messages: [Message]
}

private struct ChatResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable { let content: String }
        let message: Message
    }
    let choices: [Choice]
}

private struct GroqAPIErrorEnvelope: Decodable {
    struct APIError: Decodable { let message: String }
    let error: APIError
}

// MARK: - Data helper

private extension Data {
    mutating func appendString(_ string: String) {
        append(contentsOf: Array(string.utf8))
    }
}
