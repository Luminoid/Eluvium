import EluviumCore
import EluviumNet
import Foundation
import LumiKitUI

/// The one resolve → present funnel behind every screen that runs the
/// pipeline. Paste, the examples browser, the pushed record page, the
/// item browser's next-page chase, and the Catalogs seed lists had each
/// hand-rolled the same block — run, guard cancellation, switch, show
/// `FailureCopy` — and the copies had drifted (a lost URL prefix, an ad-hoc
/// no-match string). One funnel keeps the outcomes and their copy identical
/// everywhere; per-screen behavior (busy toggles, bookkeeping, ParseLog
/// verdicts) stays at the call sites.
@MainActor
enum ResolveFlow {
    /// What to resolve: a URL through recognition, a paste (the link plus
    /// the share text around it), or a pack-authored seed (browse, where
    /// recognition is skipped).
    enum Input: Sendable {
        case url(URL, example: ELVExample?)
        case paste(ELVPastedInput)
        case seed(ELVSource)

        /// The host `FailureCopy.unrecognized` names.
        var host: String? {
            switch self {
            case let .url(url, _): url.host
            case let .paste(input): input.url.host
            case let .seed(source): source.seed.flatMap(URL.init(string:))?.host
            }
        }

        @MainActor
        func preview() -> ELVRecord? {
            switch self {
            case let .url(url, _): ExampleStore.shared.preview(ELVPastedInput(url: url)).record
            case let .paste(input): ExampleStore.shared.preview(input).record
            case .seed: nil
            }
        }
    }

    typealias Resolver = @MainActor @Sendable (Input, @escaping ELVPipeline.ProgressHandler, ELVPipeline.UpdateHandler?) async -> ELVPipelineRun

    private enum Event: Sendable {
        case stage(ELVPipelineStage)
        case record(ELVRecord)
    }

    /// Runs one resolve. Stage progress goes to the loading view when
    /// provided, otherwise to `status`. Failures always land on `status`.
    /// Card screens receive the offline preview and progressive records in
    /// `onUpdate`. Navigation and playback callbacks only receive the final
    /// `onRecord`. A non-cancelled result reaches `completion` last.
    /// `messagePrefix` preserves the example URL on failure.
    ///
    /// A loading view announces the start once. Stage updates stay silent.
    ///
    /// Callers own the task, cancel it in `deinit` and clear their loading
    /// view when cancelling in place.
    static func run(
        _ input: Input,
        status: LMKStatusLabel,
        messagePrefix: String? = nil,
        showsStages: Bool = true,
        loadingView: LMKLoadingStateView? = nil,
        resolver: @escaping Resolver = Self.resolve,
        onUpdate: (@MainActor (ELVRecord) -> Void)? = nil,
        onRecord: @escaping @MainActor (ELVRecord) -> Void,
        completion: (@MainActor (ELVPipelineResult) -> Void)? = nil
    ) -> Task<Void, Never> {
        if let loadingView {
            if case let .seed(source) = input {
                loadingView.startLoading(message: "Fetching \(source.displayName)…")
            } else {
                loadingView.startLoading(message: loadingMessage(.recognize, host: input.host))
            }
        } else if showsStages {
            status.show(prefixed("Recognizing…", with: messagePrefix), status: .neutral)
        }
        let preview = onUpdate != nil && ExampleStore.shared.isReady ? input.preview() : nil
        if let preview { onUpdate?(preview) }
        return Task { [weak status, weak loadingView] in
            guard !Task.isCancelled else { return }
            var hasDetails = preview != nil
            if preview == nil, let onUpdate {
                // A first paste during launch must wait for the actual pack.
                await ExampleStore.shared.ready()
                guard !Task.isCancelled else { return }
                if let initial = input.preview() {
                    onUpdate(initial)
                    hasDetails = true
                }
            }

            // Consume callbacks in order before handling the final result.
            // Cancelling this request also cancels the structured child and
            // leaves no independently queued work to update a newer card.
            let (events, continuation) = AsyncStream<Event>.makeStream()
            let showsRecords = onUpdate != nil
            async let outcome = stream(input, resolver: resolver, stages: showsStages, records: showsRecords, into: continuation)
            for await event in events {
                guard !Task.isCancelled else { return }
                switch event {
                case let .stage(stage):
                    if let loadingView {
                        loadingView.updateMessage(loadingMessage(stage, host: input.host))
                    } else {
                        status?.show(prefixed("\(stage.rawValue.capitalized)…", with: messagePrefix), status: .neutral)
                    }
                case let .record(record):
                    onUpdate?(record)
                    hasDetails = true
                }
            }
            let run = await outcome
            guard !Task.isCancelled else { return }
            loadingView?.stopLoading()
            switch run.result {
            case let .record(record):
                onRecord(record)
                announce(record, trace: run.trace, input: input, status: status, messagePrefix: messagePrefix)
            case .unrecognized:
                status?.showOutcome(prefixed(FailureCopy.unrecognized(host: input.host), with: messagePrefix), status: .warning)
            case let .failed(failure, _):
                let message = FailureCopy.message(for: failure) + (hasDetails ? " Showing the available details." : "")
                status?.showOutcome(prefixed(message, with: messagePrefix), status: hasDetails ? .warning : .error)
            }
            completion?(run.result)
        }
    }

    // MARK: - Helpers

    /// Speak the final outcome once, even when a blocked request also left
    /// some of the example's expected fields empty.
    private static func announce(_ record: ELVRecord, trace: ELVRunTrace, input: Input, status: LMKStatusLabel?, messagePrefix: String?) {
        var warnings = [String]()
        if case let .url(_, example?) = input {
            let unmet = example.unmetExpectations(for: record)
            if !unmet.isEmpty { warnings.append("Expectations unmet: \(unmet.joined(separator: "; ")).") }
        }
        if let warning = FailureCopy.partialResult(trace) { warnings.append(warning) }
        if !warnings.isEmpty {
            let preceding = status?.status == .warning ? status?.message : messagePrefix
            status?.showOutcome(prefixed(warnings.joined(separator: "\n"), with: preceding), status: .warning)
        } else if status?.status != .warning {
            LMKStatusLabel.announce(record.displayTitle.map { "Loaded \($0)." } ?? "Loaded the \(record.kind) record.")
        }
    }

    private static func loadingMessage(_ stage: ELVPipelineStage, host: String?) -> String {
        switch stage {
        case .recognize, .fetch:
            if let host, !host.isEmpty { return "Loading from \(host)…" }
            return "Loading record…"
        case .extract: return "Reading details…"
        case .assemble: return "Preparing record…"
        }
    }

    private static func stream(_ input: Input, resolver: Resolver, stages: Bool, records: Bool, into continuation: AsyncStream<Event>.Continuation) async -> ELVPipelineRun {
        defer { continuation.finish() }
        let progress: ELVPipeline.ProgressHandler = { stage in
            if stages { continuation.yield(.stage(stage)) }
        }
        let update: ELVPipeline.UpdateHandler = { record in
            continuation.yield(.record(record))
        }
        return await resolver(input, progress, records ? update : nil)
    }

    static func resolve(_ input: Input, progress: @escaping ELVPipeline.ProgressHandler, onUpdate: ELVPipeline.UpdateHandler?) async -> ELVPipelineRun {
        switch input {
        case let .url(url, example):
            await ExampleStore.shared.resolve(url: url, example: example, progress: progress, onUpdate: onUpdate)
        case let .paste(input):
            await ExampleStore.shared.resolve(input: input, progress: progress, onUpdate: onUpdate)
        case let .seed(source):
            await ExampleStore.shared.resolveSeed(sourceId: source.id)
        }
    }

    private static func prefixed(_ message: String, with prefix: String?) -> String {
        guard let prefix else { return message }
        return "\(prefix)\n\(message)"
    }
}
