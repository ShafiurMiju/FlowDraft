//
//  CaptureCoordinator.swift
//  FlowDraft
//
//  Fans out capture across multiple apps and fans their audio back into one
//  stream. macOS pre-mixes any multi-app capture, erasing per-app attribution —
//  so to know *which app* a line came from we run one `AudioCaptureEngine` per
//  app (each filtered to a single application) and merge their tagged chunk
//  streams here. Each chunk already carries its `AudioSource`.
//
//  Concurrency model
//  -----------------
//  • `CaptureCoordinator` is an **actor**: start()/stop() critical sections never
//    interleave.
//  • The fan-in runs in a detached task that only touches the (Sendable)
//    sub-streams and the combined continuation — never the actor's state — so it
//    can drain freely without serializing on the actor.
//

import Foundation
import ScreenCaptureKit

actor CaptureCoordinator {

    private let onError: (@Sendable (CaptureError) -> Void)?

    private var engines: [AudioCaptureEngine] = []
    private var fanInTask: Task<Void, Never>?

    init(onError: (@Sendable (CaptureError) -> Void)? = nil) {
        self.onError = onError
    }

    // MARK: Lifecycle

    /// Resolve the selection to a concrete set of running apps, start one engine
    /// per app, and return a single merged stream of source-tagged chunks.
    /// Throws `CaptureError` on permission failure or when nothing is capturable.
    func start(selection: CaptureSelection) async throws -> AsyncStream<AudioChunk> {
        await stop()   // always start from a clean slate

        // Resolving shareable content also triggers / verifies the Screen
        // Recording TCC grant, and throws if the user has denied it.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw CaptureError.screenRecordingDenied
        }

        // Resolve the selection to concrete capture targets.
        let targets: [CaptureTarget]
        if selection.isSystemWide {
            targets = [.systemWide]
        } else {
            let sources = Self.resolveSources(selection: selection, from: content.applications)
            guard !sources.isEmpty else { throw CaptureError.noAudioSources }
            targets = sources.map { .app($0) }
        }

        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(
            of: AudioChunk.self,
            bufferingPolicy: .bufferingNewest(16)   // freshest chunks across all sources survive backpressure
        )

        // Start each engine. One app failing to start (e.g. it just quit) must
        // not sink the others — we log and keep going.
        var started: [AudioCaptureEngine] = []
        var subStreams: [AsyncStream<AudioChunk>] = []
        for target in targets {
            let engine = AudioCaptureEngine(target: target, onError: onError)
            do {
                subStreams.append(try await engine.start())
                started.append(engine)
            } catch {
                NSLog("FlowDraft: capture failed for \(target.source.name): \(error.localizedDescription)")
            }
        }

        guard !started.isEmpty else {
            continuation.finish()
            throw CaptureError.noAudioSources
        }
        engines = started

        // Fan-in: one child task per sub-stream forwards into the combined
        // continuation; when every sub-stream ends (all engines stopped), finish.
        fanInTask = Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: Void.self) { group in
                for sub in subStreams {
                    group.addTask {
                        for await chunk in sub { continuation.yield(chunk) }
                    }
                }
                await group.waitForAll()
            }
            continuation.finish()
        }

        return stream
    }

    /// Stop every engine and the fan-in. Stopping the engines finishes their
    /// sub-streams, which ends the fan-in's child tasks and finishes the merged
    /// stream — so consumers see a clean end.
    func stop() async {
        fanInTask?.cancel()
        fanInTask = nil

        let current = engines
        engines = []
        for engine in current { await engine.stop() }
    }

    // MARK: Discovery

    /// All currently capturable apps (running, with a bundle id, excluding
    /// ourselves), de-duplicated and sorted by name — used to build the menu.
    static func availableSources() async -> [AudioSource] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return []
        }
        return usableSources(from: content.applications)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Map a selection onto the running apps. `.auto` takes everything (capped by
    /// `maxAutoSources`); `.apps` takes the intersection with the chosen set.
    static func resolveSources(selection: CaptureSelection, from apps: [SCRunningApplication]) -> [AudioSource] {
        let usable = usableSources(from: apps)
        switch selection {
        case .systemWide:
            return []   // handled before this is called (one whole-display engine)
        case .auto:
            if usable.count > AppConfig.maxAutoSources {
                let dropped = usable.count - AppConfig.maxAutoSources
                NSLog("FlowDraft: auto-track capping at \(AppConfig.maxAutoSources) apps; \(dropped) not captured.")
                return Array(usable.prefix(AppConfig.maxAutoSources))
            }
            return usable
        case .apps(let ids):
            return usable.filter { ids.contains($0.bundleID) }
        }
    }

    /// Top-level capturable apps: running apps with a usable bundle id, excluding
    /// FlowDraft itself and **helper / child sub-bundles** (e.g.
    /// `com.google.Chrome.helper.renderer`). Helpers are intentionally dropped here
    /// because each parent app's engine already captures them via prefix matching —
    /// so the menu shows "Google Chrome", not three "…Helper" rows, and audio stays
    /// attributed to the parent.
    private static func usableSources(from apps: [SCRunningApplication]) -> [AudioSource] {
        var seen = Set<String>()
        var candidates: [(id: String, name: String)] = []
        for app in apps {
            let bundleID = app.bundleIdentifier
            guard !bundleID.isEmpty, bundleID != AppConfig.ownBundleID else { continue }
            guard seen.insert(bundleID).inserted else { continue }
            let name = app.applicationName.isEmpty ? bundleID : app.applicationName
            candidates.append((bundleID, name))
        }

        let allIDs = Set(candidates.map(\.id))
        func isChild(_ id: String) -> Bool {
            // A strict sub-bundle of another present app, or a generic helper bundle.
            allIDs.contains { $0 != id && id.hasPrefix($0 + ".") } || id.lowercased().contains(".helper")
        }
        return candidates
            .filter { !isChild($0.id) }
            .map { AudioSource(bundleID: $0.id, name: $0.name) }
    }
}
