//
//  ELVLogFormat.swift
//  EluviumCore
//
//  Formatting shared by the package's log lines, so every target renders
//  durations and URLs the same way.
//

import Foundation

package extension ELVLog {
    /// Send private values only in Debug builds. A log handler receives
    /// raw details, so OSLog's private formatting alone is insufficient.
    static func diagnostic(
        _ level: ELVLogLevel, _ category: Category, _ message: @autoclosure () -> String,
        private detail: @autoclosure () -> String? = nil, error: (any Error)? = nil,
        file: String = #fileID, line: Int = #line
    ) {
        #if DEBUG
            log(level, category, message(), private: detail(), error: error, file: file, line: line)
        #else
            guard isLogging(level) else { return }
            let summary = error.map { " [\(describe($0).summary)]" } ?? ""
            log(level, category, message() + summary, file: file, line: line)
        #endif
    }
}

package enum ELVLogFormat {
    /// The only part of a URL public log text may carry. Share tokens live
    /// in paths and query strings (a Komoot `share_token`, a Swarm `?s=`, a
    /// shared-list path), so the full URL always goes in `private:`.
    ///
    /// An app link names its scheme instead (`flighty:`): its "host" is a
    /// path word (`flight` in `flighty://flight/UA1`) or absent
    /// (`comgooglemaps://?q=…`).
    package static func host(_ url: URL?) -> String {
        url.flatMap(traceHost) ?? "-"
    }

    /// The host a run trace records: `host(_:)` without the placeholder,
    /// nil for a web URL with no host.
    package static func traceHost(_ url: URL) -> String? {
        if let scheme = url.scheme?.lowercased(), scheme != "http", scheme != "https" {
            return "\(scheme):"
        }
        return url.host
    }

    /// Whole milliseconds, for `in 42ms` suffixes.
    package static func milliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        let total = Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
        return total.isFinite ? Int(min(max(total, 0), 1e12).rounded()) : 0
    }
}
