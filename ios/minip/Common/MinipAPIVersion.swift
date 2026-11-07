import Foundation

/// The host API behavior selected by app.json, independent of SDK and transport versions.
enum MinipAPIVersion {
    static let minimumSupported = 1
    static let current = 2

    // LEGACY_API_V1_COMPAT: Missing declarations always mean version 1, even after
    // support for it is retired. Never silently opt an existing app into new behavior.
    static let undeclared = 1

    static func validate(_ declared: Int?) throws -> Int {
        let version = declared ?? undeclared
        guard version > 0 else { throw MinipError.invalidArgument("apiVersion") }
        guard (minimumSupported...current).contains(version) else {
            throw MinipError(.notSupported, "This project requires API version \(version). This Minip build supports versions \(minimumSupported)...\(current).", details: [
                "apiVersion": .signed(Int64(version)),
                "minimumApiVersion": .signed(Int64(minimumSupported)),
                "maximumApiVersion": .signed(Int64(current)),
            ])
        }
        return version
    }
}
