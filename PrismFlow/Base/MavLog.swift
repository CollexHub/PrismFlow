import Foundation
import OSLog

/// Internal logging. Message text is public. System privacy settings apply to error details that may include paths or host data.
final class MavLog {
    private static let logger = Logger(subsystem: "io.github.collexhub.PrismFlow", category: "PrismFlow")

    private init() {}

    static func debug(_ source: Any.Type, _ message: @autoclosure () -> String) {
        write(.debug, source, message)
    }

    static func info(_ source: Any.Type, _ message: @autoclosure () -> String) {
        write(.info, source, message)
    }

    static func error(_ source: Any.Type, _ message: @autoclosure () -> String, error: (any Error)? = nil) {
        write(.error, source, message, error: error)
    }

    private static func write(
        _ level: OSLogType,
        _ source: Any.Type,
        _ message: () -> String,
        error: (any Error)? = nil
    ) {
        guard logger.isEnabled(type: level) else { return }
        let entry = "[PrismFlow][\(String(describing: source))] \(message())"
        if let error {
            logger.log(level: level, "\(entry, privacy: .public) (\(error.localizedDescription, privacy: .private))")
        } else {
            logger.log(level: level, "\(entry, privacy: .public)")
        }
    }
}
