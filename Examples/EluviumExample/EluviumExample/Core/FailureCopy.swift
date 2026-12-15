import EluviumCore
import EluviumNet
import Foundation

/// Human copy for each typed failure state, distinct. Raw Swift
/// errors never reach the UI; everything routes through here.
enum FailureCopy {
    static func message(for failure: ELVFetchFailure) -> String {
        switch failure {
        case .blocked(status: 429): "The site is limiting requests (HTTP 429). Try again later."
        case let .blocked(status): "The site blocked the request (HTTP \(status))."
        case let .httpError(status): "The server returned HTTP \(status)."
        case let .transport(code): "The connection failed before the server responded (network error \(code))."
        case .unauthenticated: "That resource needs you to be signed in."
        case .timeout: "The request timed out."
        case .offline: "You appear to be offline."
        case let .formatDrift(detail): "The page's format changed (\(detail))."
        case .invalidURL: "That URL is not valid."
        case let .egressBlocked(reason): "Blocked by egress policy: \(reason)."
        }
    }

    /// Copy for archive-import failures, matching the typed cases.
    static func message(for failure: ELVArchiveImporter.Failure) -> String {
        switch failure {
        case .unreadable: "That file could not be read as text."
        case let .unsupportedFormat(format): "The \(format) format is not supported for import."
        case let .formatMismatch(expected): "That file does not look like this source's export (expected columns: \(expected))."
        case .noRows: "No importable rows were found in that file."
        case let .tooLarge(limit): "That file is larger than the \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)) import limit."
        }
    }

    /// A URL can produce a useful record even when the provider refuses
    /// the detail page. Ignore declined steps and successful recoveries.
    static func partialResult(_ trace: ELVRunTrace) -> String? {
        for step in trace.steps.reversed() where !step.notes.contains("local place name") {
            switch step.outcome {
            case .produced where step.settled == false:
                return "The page did not finish loading. Showing the available details."
            case .produced where step.truncated:
                return "The page exceeded the size limit. Showing the available details."
            case .produced where (step.extracted ?? 0) > 0: return nil
            case let .failed(failure):
                let reason: String
                switch failure {
                case .blocked, .httpError, .timeout, .offline, .transport, .unauthenticated: reason = message(for: failure)
                case let .formatDrift(detail) where detail.contains("identity changed"):
                    reason = "The page identified a different place."
                case .egressBlocked: reason = "The page could not be opened safely."
                default: return nil
                }
                return "\(reason) Showing the available details."
            default: continue
            }
        }
        return nil
    }

    /// The shared no-match line for a resolve that found no source.
    static func unrecognized(host: String?) -> String {
        "No source matched \(host ?? "that host"), and no generic floor is installed."
    }
}
