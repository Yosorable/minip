//
//  FileSystemManager.swift
//  minip
//
//  Created by ByteDance on 2025/7/17.
//

import Darwin
import Foundation

class FileSystemManager {
    struct FileStats: Codable {
        let dev: UInt32
        let mode: mode_t
        let nlink: UInt16
        let uid: uid_t
        let gid: gid_t
        let rdev: UInt32
        let blksize: Int
        let ino: ino_t
        let size: off_t
        let blocks: blkcnt_t
        let atimeMs: Double
        let mtimeMs: Double
        let ctimeMs: Double
        let birthtimeMs: Double
    }

    static var temporaryRootURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("minip-fs", isDirectory: true)
    }

    private struct ResolvedPath {
        let url: URL
        let virtualPath: String
        let readOnly: Bool
    }

    let apiVersion: Int
    private let dataDirURL: URL
    private let appDirURL: URL
    private let sessionURL: URL?
    private var openedFDs: [Int32: Bool] = [:]

    init(apiVersion: Int, appDirectory: URL, dataDirectory: URL, temporaryDirectory: URL = FileSystemManager.temporaryRootURL) throws {
        self.apiVersion = try MinipAPIVersion.validate(apiVersion)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        dataDirURL = try Self.canonicalURL(dataDirectory.standardizedFileURL)
        appDirURL = try Self.canonicalURL(appDirectory.standardizedFileURL)

        if apiVersion >= 2 {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: appDirURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
            }
            guard !Self.contains(appDirURL, dataDirURL), !Self.contains(dataDirURL, appDirURL) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL), userInfo: [NSLocalizedDescriptionKey: "The package and data directories must be separate"])
            }

            let session = temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).standardizedFileURL
            do {
                // This private directory backs stat/open on the virtual root. The
                // app and data entries are mount points, not copies of their files.
                for name in ["app", "data", "tmp"] {
                    try fileManager.createDirectory(at: session.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true)
                }
            } catch {
                try? fileManager.removeItem(at: session)
                throw error
            }
            sessionURL = try Self.canonicalURL(session)
        } else {
            sessionURL = nil
        }
    }

    /// Called once when the host starts, before opening any mini-app filesystem.
    static func removeAbandonedSessions() {
        try? FileManager.default.removeItem(at: temporaryRootURL)
    }

    deinit {
        logger.info("[FileSystemManager] deinit, clearing all opened fds")
        for fd in openedFDs.keys {
            let res = Darwin.close(fd)
            if res != 0 {
                logger.error("[FileSystemManager] close fd error, code: \(errno), info: \(String(cString: strerror(errno)))")
            }
        }
        if let sessionURL { try? FileManager.default.removeItem(at: sessionURL) }
    }

    private func resolve(_ path: String, writing: Bool = false, removingEntry: Bool = false, followFinalSymlink: Bool = true) throws -> ResolvedPath {
        if path.utf8.contains(0) {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }

        let virtualPath: String
        if apiVersion == 1 {
            // LEGACY_FS_COMPAT: Only input path interpretation differs. Operations
            // below use the same mount resolution and filesystem implementation.
            virtualPath = try LegacyFileSystemPaths.virtualPath(path, dataDirectory: dataDirURL)
        } else {
            var components: [Substring] = path.hasPrefix("/") ? [] : ["data"]
            for component in path.split(separator: "/") {
                switch component {
                case ".": continue
                case "..": if !components.isEmpty { components.removeLast() }
                default: components.append(component)
                }
            }
            virtualPath = "/" + components.joined(separator: "/")
        }

        let components = virtualPath.split(separator: "/")
        let root: URL
        let readOnly: Bool
        switch components.first {
        case nil:
            guard let sessionURL else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
            root = sessionURL
            readOnly = true
        case "app":
            root = appDirURL
            readOnly = true
        case "data":
            root = dataDirURL
            readOnly = false
        case "tmp":
            guard let sessionURL else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
            root = sessionURL.appendingPathComponent("tmp", isDirectory: true)
            readOnly = false
        default:
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        }

        if writing && readOnly { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)) }
        if removingEntry && apiVersion >= 2 && components.count <= 1 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM), userInfo: [NSLocalizedDescriptionKey: "Mount points cannot be removed or renamed"])
        }

        let relative = components.dropFirst().joined(separator: "/")
        let url = relative.isEmpty ? root : root.appending(path: relative)
        let inspected = followFinalSymlink || url.path == root.path ? url : url.deletingLastPathComponent()
        guard Self.contains(root, try Self.canonicalURL(inspected)) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSLocalizedDescriptionKey: "Path is outside its mounted directory"])
        }
        return ResolvedPath(url: url, virtualPath: virtualPath, readOnly: readOnly)
    }

    private static func contains(_ parent: URL, _ child: URL) -> Bool {
        child.path == parent.path || child.path.hasPrefix(parent.path + "/")
    }

    /// Foundation leaves some paths unresolved when a symlink's target, or a
    /// descendant of it, does not exist. Resolve each link before permitting a
    /// create/write operation, including links in not-yet-created directories.
    private static func canonicalURL(_ url: URL) throws -> URL {
        var pending = url.path.split(separator: "/").map(String.init)
        var components: [String] = []
        var index = 0
        var links = 0
        while index < pending.count {
            let component = pending[index]
            index += 1
            if component == "." { continue }
            if component == ".." {
                if !components.isEmpty { components.removeLast() }
                continue
            }
            let path = "/" + (components + [component]).joined(separator: "/")
            var info = Darwin.stat()
            if lstat(path, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFLNK {
                    links += 1
                    guard links <= 40 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ELOOP)) }
                    let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
                    if target.hasPrefix("/") { components.removeAll() }
                    pending = target.split(separator: "/").map(String.init) + pending[index...]
                    index = 0
                    continue
                }
            } else if errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            components.append(component)
        }
        return URL(fileURLWithPath: "/" + components.joined(separator: "/"))
    }

    /// Native consumers such as SQLite must declare their write intent too.
    func resolvedURL(for path: String, writing: Bool = false) throws -> URL {
        try resolve(path, writing: writing).url
    }

    func access(path: String, mode: Int = 0) throws -> Bool {
        let modes: [Int32] = [F_OK, R_OK, W_OK, R_OK | W_OK, X_OK]
        guard modes.indices.contains(mode) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)) }
        let path = try resolve(path, writing: modes[mode] & W_OK != 0).url.path
        guard Darwin.access(path, modes[mode]) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return true
    }

    func mkdir(path: String, recursive: Bool) throws {
        let path = try resolve(path, writing: true).url.path
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: path) {
            throw NSError(domain: "FileSystemManager", code: Int(EEXIST), userInfo: [NSLocalizedDescriptionKey: "File already exists"])
        }
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: recursive, attributes: nil)
    }

    func readdir(path: String) throws -> [String] {
        let resolved = try resolve(path)
        if resolved.virtualPath == "/" { return ["app", "data", "tmp"] }
        let path = resolved.url.path
        let fileManager = FileManager.default
        return try fileManager.contentsOfDirectory(atPath: path)
    }

    func rmdir(path: String, recursive: Bool) throws {
        let path = try resolve(path, writing: true, removingEntry: true, followFinalSymlink: false).url.path
        let fileManager = FileManager.default
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw NSError(domain: "FileSystemManager", code: Int(ENOTDIR), userInfo: [NSLocalizedDescriptionKey: "Not a directory"])
        }

        if recursive {
            try fileManager.removeItem(atPath: path)
        } else {
            let contents = try fileManager.contentsOfDirectory(atPath: path)
            if !contents.isEmpty {
                throw NSError(domain: "FileSystemManager", code: Int(ENOTEMPTY), userInfo: [NSLocalizedDescriptionKey: "Directory is not empty"])
            }
            try fileManager.removeItem(atPath: path)
        }
    }

    func readFile(path: String) throws -> Data {
        let path = try resolve(path).url.path
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    func writeFile(path: String, data: Data) throws {
        try data.write(to: resolve(path, writing: true).url)
    }

    func appendFile(path: String, data: Data) throws {
        let fileManager = FileManager.default
        let url = try resolve(path, writing: true).url
        let path = url.path

        if fileManager.fileExists(atPath: path) {
            let fileHandle = try FileHandle(forWritingTo: url)
            defer { fileHandle.closeFile() }
            try fileHandle.seekToEnd()
            try fileHandle.write(contentsOf: data)
        } else {
            try data.write(to: url)
        }
    }

    func copyFile(src: String, dest: String) throws {
        let source = try resolve(src)
        let destination = try resolve(dest, writing: true)
        try validateCopy(source: source, destination: destination)
        let fileManager = FileManager.default
        try fileManager.copyItem(at: source.url, to: destination.url)
    }

    func unlink(path: String) throws {
        let path = try resolve(path, writing: true, removingEntry: true, followFinalSymlink: false).url.path
        let fileManager = FileManager.default
        try fileManager.removeItem(atPath: path)
    }

    func rename(oldPath: String, newPath: String) throws {
        let oldPath = try resolve(oldPath, writing: true, removingEntry: true, followFinalSymlink: false).url.path
        let newPath = try resolve(newPath, writing: true, removingEntry: true, followFinalSymlink: false).url.path
        let fileManager = FileManager.default
        try fileManager.moveItem(atPath: oldPath, toPath: newPath)
    }

    func stat(path: String) throws -> FileStats {
        let resolved = try resolve(path, followFinalSymlink: false)
        let path = resolved.url.path

        var statInfo = Darwin.stat()
        if lstat(path, &statInfo) != 0 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }

        return statInfoToFileStat(statInfo: statInfo, readOnly: resolved.readOnly)
    }

    func truncate(path: String, length: off_t) throws {
        let path = try resolve(path, writing: true).url.path
        let fd = Darwin.open(path, O_WRONLY)
        if fd == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
        defer { Darwin.close(fd) }
        if Darwin.ftruncate(fd, length) == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
    }

    func rm(path: String) throws {
        let path = try resolve(path, writing: true, removingEntry: true, followFinalSymlink: false).url.path
        let fileManager = FileManager.default
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

        try fileManager.removeItem(atPath: path)
    }

    private func validateCopy(source: ResolvedPath, destination: ResolvedPath) throws {
        let sourceURL = try Self.canonicalURL(source.url)
        let destinationURL = try Self.canonicalURL(destination.url)
        guard source.virtualPath != "/", !Self.contains(sourceURL, destinationURL) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL), userInfo: [NSLocalizedDescriptionKey: "Cannot copy a path into itself"])
        }
    }

    func cp(src: String, dest: String, recursive: Bool) throws {
        let fileManager = FileManager.default
        let source = try resolve(src)
        let destination = try resolve(dest, writing: true)
        try validateCopy(source: source, destination: destination)
        let srcURL = source.url
        let destURL = destination.url

        let attributes = try fileManager.attributesOfItem(atPath: srcURL.path)
        if let type = attributes[.type] as? FileAttributeType {
            if type == .typeDirectory {
                guard recursive else {
                    throw NSError(domain: "FileSystemManager", code: Int(EISDIR), userInfo: [NSLocalizedDescriptionKey: "Cannot copy directory without recursive flag"])
                }

                try fileManager.createDirectory(atPath: destURL.path, withIntermediateDirectories: true, attributes: nil)

                let contents = try fileManager.contentsOfDirectory(atPath: srcURL.path)
                for item in contents {
                    try cp(src: src + "/" + item, dest: dest + "/" + item, recursive: recursive)
                }
            } else {
                try fileManager.copyItem(atPath: srcURL.path, toPath: destURL.path)
            }
        }
    }

    // MARK: file descriptor operations

    func open(path: String, flags: Int32, mode: mode_t = 0o644) throws -> Int32 {
        let writes = flags & (1 | 2 | 64 | 512 | 1024) != 0
        let resolved = try resolve(path, writing: writes)
        let fd = Darwin.open(resolved.url.path, convertOpenFlags(from: flags), mode)
        if fd == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
        openedFDs[fd] = resolved.readOnly
        return fd
    }

    func close(fd: Int32) throws {
        guard openedFDs[fd] != nil else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)) }
        let result = Darwin.close(fd)
        if result != 0 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
        openedFDs.removeValue(forKey: fd)
    }

    func fstat(fd: Int32) throws -> FileStats {
        guard let readOnly = openedFDs[fd] else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)) }
        var statInfo = Darwin.stat()
        if Darwin.fstat(fd, &statInfo) != 0 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }

        return statInfoToFileStat(statInfo: statInfo, readOnly: readOnly)
    }

    func ftruncate(fd: Int32, length: off_t) throws {
        guard let readOnly = openedFDs[fd] else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)) }
        guard !readOnly else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)) }
        if Darwin.ftruncate(fd, length) != 0 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
    }

    func read(fd: Int32, length: Int, position: Int?) throws -> Data {
        guard openedFDs[fd] != nil else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)) }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, length))
        defer { buffer.deallocate() }

        if let pos = position, lseek(fd, off_t(pos), SEEK_SET) == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }

        let bytesRead = Darwin.read(fd, buffer, length)
        if bytesRead == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }

        return Data(bytes: buffer, count: bytesRead)
    }

    func write(fd: Int32, data: Data, position: Int?) throws -> Int {
        guard let readOnly = openedFDs[fd] else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF)) }
        guard !readOnly else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)) }
        if let pos = position, lseek(fd, off_t(pos), SEEK_SET) == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }

        let bytesWritten = data.withUnsafeBytes { buffer in
            Darwin.write(fd, buffer.baseAddress, buffer.count)
        }

        if bytesWritten == -1 {
            throw NSError(domain: "FileSystemManager", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }

        return bytesWritten
    }

    private func convertOpenFlags(from linuxFlags: Int32) -> Int32 {
        var darwinFlags: Int32 = 0

        // O_RDONLY is zero on both platforms.
        if linuxFlags & 1 != 0 { // O_WRONLY
            darwinFlags |= O_WRONLY
        }
        if linuxFlags & 2 != 0 { // O_RDWR
            darwinFlags |= O_RDWR
        }

        // Linux → Darwin
        if linuxFlags & 64 != 0 { // O_CREAT
            darwinFlags |= O_CREAT // Darwin: 512
        }
        if linuxFlags & 128 != 0 { // O_EXCL
            darwinFlags |= O_EXCL // Darwin: 2048
        }
        if linuxFlags & 512 != 0 { // O_TRUNC
            darwinFlags |= O_TRUNC // Darwin: 1024
        }
        if linuxFlags & 1024 != 0 { // O_APPEND
            darwinFlags |= O_APPEND // Darwin: 8
        }

        return darwinFlags
    }
}

extension FileSystemManager {
    private func statInfoToFileStat(statInfo: Darwin.stat, readOnly: Bool = false) -> FileStats {
        let atimeMs = Double(statInfo.st_atimespec.tv_sec) * 1000 + Double(statInfo.st_atimespec.tv_nsec) / 1000000
        let mtimeMs = Double(statInfo.st_mtimespec.tv_sec) * 1000 + Double(statInfo.st_mtimespec.tv_nsec) / 1000000
        let ctimeMs = Double(statInfo.st_ctimespec.tv_sec) * 1000 + Double(statInfo.st_ctimespec.tv_nsec) / 1000000
        let birthtimeMs = Double(statInfo.st_birthtimespec.tv_sec) * 1000 + Double(statInfo.st_birthtimespec.tv_nsec) / 1000000

        return FileStats(
            dev: UInt32(statInfo.st_dev),
            mode: readOnly ? statInfo.st_mode & ~mode_t(0o222) : statInfo.st_mode,
            nlink: statInfo.st_nlink,
            uid: statInfo.st_uid,
            gid: statInfo.st_gid,
            rdev: UInt32(statInfo.st_rdev),
            blksize: Int(statInfo.st_blksize),
            ino: statInfo.st_ino,
            size: statInfo.st_size,
            blocks: statInfo.st_blocks,
            atimeMs: atimeMs,
            mtimeMs: mtimeMs,
            ctimeMs: ctimeMs,
            birthtimeMs: birthtimeMs
        )
    }
}
