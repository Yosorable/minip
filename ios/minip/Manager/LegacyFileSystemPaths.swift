import Foundation

// LEGACY_FS_COMPAT: API version 1 treats every path, including a leading slash,
// as relative to appdata. Keep this adapter separate from the filesystem operations.
// Remove it when retiring API version 1; undeclared projects must then be rejected.
enum LegacyFileSystemPaths {
    static func virtualPath(_ path: String, dataDirectory: URL) throws -> String {
        let root = dataDirectory.standardizedFileURL
        let url = root.appending(path: path).standardizedFileURL
        guard url.path == root.path || url.path.hasPrefix(root.path + "/") else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        }
        let relative = String(url.path.dropFirst(root.path.count))
        return "/data" + relative
    }
}
