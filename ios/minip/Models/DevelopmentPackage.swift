import CryptoKit
import Foundation

/// A complete package staged off the active filesystem before a development reload.
struct DevelopmentPackage {
    let rootURL: URL
    let sha256: String

    static func digest(of file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        while let bytes = try input.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func relativePath(_ path: String, isDirectory: Bool) throws -> String {
        let name = isDirectory && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw MinipError(.invalidArgument, "The development package contains an invalid file path")
        }
        return name
    }

    /// Run on the main actor when replacing a running project's root, so native
    /// filesystem calls cannot observe the two directory moves in between.
    func install(at destination: URL) throws {
        let fm = FileManager.default
        let previous = destination.deletingLastPathComponent().appendingPathComponent("minip-dev-previous-\(UUID().uuidString)", isDirectory: true)
        let existed = fm.fileExists(atPath: destination.path)
        if existed { try fm.moveItem(at: destination, to: previous) }
        do {
            try fm.moveItem(at: rootURL, to: destination)
        } catch {
            if existed { try? fm.moveItem(at: previous, to: destination) }
            throw error
        }
        if existed { try? fm.removeItem(at: previous) }
    }

    func discard() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}
