import Darwin
import Foundation
import OSLog

let logger = Logger(subsystem: "minip.tests", category: "filesystem")

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw TestFailure(description: message) }
}

private func expectError(_ code: MinipError.Code, _ operation: () throws -> Void) throws {
    do {
        try operation()
    } catch {
        let result = MinipError.wrapping(error)
        try expect(result.code == code, "Expected \(code.rawValue), received \(result.code.rawValue): \(result.message)")
        return
    }
    throw TestFailure(description: "Expected \(code.rawValue), but the operation succeeded")
}

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("minip-fs-test-\(UUID().uuidString)", isDirectory: true)
    var app: URL { root.appendingPathComponent("package", isDirectory: true) }
    var data: URL { root.appendingPathComponent("data", isDirectory: true) }
    var temporary: URL { root.appendingPathComponent("sessions", isDirectory: true) }

    init() throws {
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("{\"apiVersion\":2}".utf8).write(to: app.appendingPathComponent("app.json"))
        try Data("seed".utf8).write(to: app.appendingPathComponent("seed.txt"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func filesystem(_ version: Int = 2) throws -> FileSystemManager {
        try FileSystemManager(apiVersion: version, appDirectory: app, dataDirectory: data, temporaryDirectory: temporary)
    }
}

@main
private enum FileSystemTests {
    static func main() throws {
        let tests: [(String, () throws -> Void)] = [
            ("API versions are explicit and unsupported levels fail", {
                try expect(MinipAPIVersion.validate(nil) == 1, "Undeclared apps must remain on API 1")
                try expect(MinipAPIVersion.validate(2) == 2, "API 2 must be supported")
                try expectError(.invalidArgument) { _ = try MinipAPIVersion.validate(0) }
                try expectError(.invalidArgument) { _ = try MinipAPIVersion.validate(-1) }
                try expectError(.notSupported) { _ = try MinipAPIVersion.validate(3) }
                let fixture = try Fixture()
                try expectError(.notSupported) { _ = try fixture.filesystem(3) }
                try expect(!FileManager.default.fileExists(atPath: fixture.temporary.path), "Unsupported versions must not create sessions")
            }),
            ("API 1 retains leading slashes and names that become mount points", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem(1)
                try fs.writeFile(path: "/note.txt", data: Data("legacy".utf8))
                try expect(fs.readFile(path: "note.txt") == Data("legacy".utf8), "Leading slash changed legacy resolution")
                for name in ["app", "data", "tmp"] {
                    try fs.mkdir(path: "/" + name, recursive: false)
                    try fs.writeFile(path: "/\(name)/note.txt", data: Data(name.utf8))
                }
                try expect(Set(fs.readdir(path: "/")) == ["note.txt", "app", "data", "tmp"], "Legacy root must list user files")
                try expect(fs.readFile(path: "/app/note.txt") == Data("app".utf8), "Legacy /app must remain a data subdirectory")
                try expect(fs.readFile(path: "../data/note.txt") == Data("legacy".utf8), "Legacy normalization changed")
                try expectError(.permissionDenied) { _ = try fs.readFile(path: "../package/seed.txt") }
            }),
            ("API 2 mounts the existing data without copying or renaming it", {
                let fixture = try Fixture()
                let legacy = try fixture.filesystem(1)
                try legacy.writeFile(path: "/saved.txt", data: Data("persisted".utf8))
                let fs = try fixture.filesystem()
                try expect(fs.readdir(path: "/") == ["app", "data", "tmp"], "Virtual root must enumerate all mounts")
                try expect(fs.stat(path: "/").mode & S_IFMT == S_IFDIR, "Virtual root must be a directory")
                try expect(fs.stat(path: "/").mode & 0o222 == 0, "Virtual root must report read-only permissions")
                try expect(fs.readFile(path: "/data/saved.txt") == Data("persisted".utf8), "Existing data was not mounted")
                try expect(fs.readFile(path: "saved.txt") == Data("persisted".utf8), "Relative paths must use /data")
                try expect(fs.readFile(path: "/app/seed.txt") == Data("seed".utf8), "Package files must be readable")
                try expectError(.notFound) { _ = try fs.readFile(path: "/saved.txt") }
                try expectError(.notFound) { _ = try fs.readFile(path: "/etc/passwd") }
                try expectError(.invalidArgument) { _ = try fs.readFile(path: "/data/a\0b") }
            }),
            ("Ordinary paths normalize without interpreting URL characters", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let filename = "文件 #1?%20.txt"
                try fs.writeFile(path: "./\(filename)", data: Data("literal".utf8))
                try expect(fs.readFile(path: "/tmp/../data//\(filename)") == Data("literal".utf8), "Path normalization changed a filename")
                try expect(fs.readdir(path: "/../../") == ["app", "data", "tmp"], "Traversal above virtual root must stay at root")
                try expect(fs.readFile(path: "../app/seed.txt") == Data("seed".utf8), "Relative paths must resolve from /data")
            }),
            ("Package writes are denied through every path-based operation", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                try fs.writeFile(path: "source.txt", data: Data("source".utf8))
                let operations: [() throws -> Void] = [
                    { try fs.writeFile(path: "/app/seed.txt", data: Data()) },
                    { try fs.appendFile(path: "/app/seed.txt", data: Data()) },
                    { try fs.truncate(path: "/app/seed.txt", length: 0) },
                    { try fs.mkdir(path: "/app/new", recursive: true) },
                    { try fs.unlink(path: "/app/seed.txt") },
                    { try fs.rm(path: "/app") },
                    { try fs.rmdir(path: "/app", recursive: true) },
                    { try fs.rename(oldPath: "/app/seed.txt", newPath: "/data/moved.txt") },
                    { try fs.rename(oldPath: "source.txt", newPath: "/app/moved.txt") },
                    { try fs.copyFile(src: "source.txt", dest: "/app/copied.txt") },
                    { try fs.cp(src: "/data", dest: "/app/copied", recursive: true) },
                    { _ = try fs.access(path: "/app/seed.txt", mode: 2) },
                    { _ = try fs.access(path: "/app", mode: 3) },
                    { _ = try fs.resolvedURL(for: "/app/seed.db", writing: true) },
                ]
                for operation in operations { try expectError(.permissionDenied, operation) }
                for flags: Int32 in [1, 2, 64, 512, 1024, 2 | 64 | 512] {
                    try expectError(.permissionDenied) { _ = try fs.open(path: "/app/seed.txt", flags: flags) }
                }
                try expect(fs.readFile(path: "/app/seed.txt") == Data("seed".utf8), "A rejected write changed package contents")
                try expect(fs.stat(path: "/app/seed.txt").mode & 0o222 == 0, "Package metadata must report read-only permissions")
            }),
            ("Mount roots cannot be deleted or renamed", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                for mount in ["/", "/app", "/data", "/tmp", "/data/child/.."] {
                    try expectError(.permissionDenied) { try fs.rm(path: mount) }
                    try expectError(.permissionDenied) { try fs.unlink(path: mount) }
                    try expectError(.permissionDenied) { try fs.rmdir(path: mount, recursive: true) }
                    try expectError(.permissionDenied) { try fs.rename(oldPath: mount, newPath: "/data/moved") }
                }
                try fs.mkdir(path: "/data/empty", recursive: false)
                try fs.rmdir(path: "/data/empty", recursive: false)
                try expect(fs.readdir(path: "/data").isEmpty, "Ordinary directories must still be removable")
            }),
            ("File descriptors preserve mount permissions and ownership", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let root = try fs.open(path: "/", flags: 0)
                try expect(fs.fstat(fd: root).mode & S_IFMT == S_IFDIR, "Root descriptor must refer to a directory")
                try fs.close(fd: root)
                let package = try fs.open(path: "/app/seed.txt", flags: 0)
                try expect(fs.read(fd: package, length: 4, position: 0) == Data("seed".utf8), "Package descriptor read failed")
                try expectError(.permissionDenied) { _ = try fs.write(fd: package, data: Data("x".utf8), position: 0) }
                try expectError(.permissionDenied) { try fs.ftruncate(fd: package, length: 0) }
                try expect(fs.fstat(fd: package).mode & 0o222 == 0, "Descriptor metadata must report read-only permissions")
                try fs.close(fd: package)
                try expectError(.invalidState) { _ = try fs.read(fd: package, length: 1, position: nil) }
                let writable = try fs.open(path: "/tmp/writable.txt", flags: 2 | 64)
                try expect(fs.write(fd: writable, data: Data("abcdef".utf8), position: 0) == 6, "Writable descriptor failed")
                try fs.ftruncate(fd: writable, length: 3)
                try expect(fs.read(fd: writable, length: 3, position: 0) == Data("abc".utf8), "Writable descriptor truncation failed")
                try fs.close(fd: writable)
            }),
            ("Cross-mount copy works and recursive copies cannot recurse into themselves", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                try fs.copyFile(src: "/app/seed.txt", dest: "/data/seed.txt")
                try fs.cp(src: "/app", dest: "/tmp/package", recursive: true)
                try expect(fs.readFile(path: "/tmp/package/seed.txt") == Data("seed".utf8), "Recursive package copy failed")
                try fs.rename(oldPath: "/data/seed.txt", newPath: "/tmp/moved.txt")
                try expect(fs.readFile(path: "/tmp/moved.txt") == Data("seed".utf8), "Writable mounts must support moving files")
                try expectError(.invalidArgument) { try fs.cp(src: "/tmp/package", dest: "/tmp/package/nested", recursive: true) }
                try expectError(.invalidArgument) { try fs.copyFile(src: "/tmp/package", dest: "/tmp/package/nested") }
                try expectError(.invalidArgument) { try fs.cp(src: "/", dest: "/data/root", recursive: true) }
            }),
            ("Symlinks cannot bypass mount boundaries or package read-only access", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let fm = FileManager.default
                try fm.createSymbolicLink(atPath: fixture.data.appendingPathComponent("package").path, withDestinationPath: fixture.app.path)
                try expectError(.permissionDenied) { _ = try fs.readFile(path: "/data/package/seed.txt") }
                try expectError(.permissionDenied) { try fs.writeFile(path: "/data/package/seed.txt", data: Data()) }
                try expectError(.permissionDenied) { try fs.mkdir(path: "/data/package/new/nested", recursive: true) }
                try expectError(.permissionDenied) { _ = try fs.resolvedURL(for: "/data/package/new.db", writing: true) }
                try expect(fs.stat(path: "/data/package").mode & S_IFMT == S_IFLNK, "It must still be possible to inspect a symlink itself")
                try fs.unlink(path: "/data/package")
                try expect(fs.readFile(path: "/app/seed.txt") == Data("seed".utf8), "Unlinking a link must not change its target")
                try fs.writeFile(path: "/data/target.txt", data: Data("inside".utf8))
                try fm.createSymbolicLink(atPath: fixture.data.appendingPathComponent("inside.txt").path, withDestinationPath: "target.txt")
                try expect(fs.readFile(path: "/data/inside.txt") == Data("inside".utf8), "In-mount symlinks should remain usable")
            }),
            ("Dangling symlinks cannot create files outside a writable mount", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let outside = fixture.root.appendingPathComponent("outside", isDirectory: true)
                try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: fixture.data.appendingPathComponent("dangling").path, withDestinationPath: outside.appendingPathComponent("new.txt").path)
                try expectError(.permissionDenied) { try fs.writeFile(path: "/data/dangling", data: Data("escaped".utf8)) }
                try expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("new.txt").path), "A dangling link escaped the mount")
                try fs.rm(path: "/data/dangling")
            }),
            ("Temporary files and descriptors are scoped to the running app session", {
                let fixture = try Fixture()
                var fs: FileSystemManager? = try fixture.filesystem()
                try fs!.writeFile(path: "/tmp/export.txt", data: Data("temporary".utf8))
                try fs!.writeFile(path: "persist.txt", data: Data("persistent".utf8))
                let temporary = try fs!.resolvedURL(for: "/tmp/export.txt")
                let descriptor = try fs!.open(path: "/tmp/export.txt", flags: 0)
                let other = try fixture.filesystem()
                try expectError(.notFound) { _ = try other.readFile(path: "/tmp/export.txt") }
                fs = nil
                try expect(!FileManager.default.fileExists(atPath: temporary.path), "Closing a session must remove its temporary files")
                var info = Darwin.stat()
                try expect(Darwin.fstat(descriptor, &info) == -1 && errno == EBADF, "Closing a session must close its descriptors")
                try expect(other.readFile(path: "persist.txt") == Data("persistent".utf8), "Session cleanup must retain data")
            }),
            ("SQLite uses writable mounts and can start from a copied package database", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let databases = SQLiteDBManager.shared
                defer { databases.clear() }
                let seed = try databases.openDB(path: fixture.app.appendingPathComponent("seed.db").path).dbKey
                _ = try databases.execute(dbKey: seed, sql: "CREATE TABLE notes (text TEXT)", parameters: [])
                _ = try databases.execute(dbKey: seed, sql: "INSERT INTO notes VALUES (?)", parameters: [.string("seed")])
                try databases.closeDB(dbKey: seed)
                try expectError(.permissionDenied) { _ = try fs.resolvedURL(for: "/app/seed.db", writing: true) }
                try fs.copyFile(src: "/app/seed.db", dest: "/data/main.db")
                let database = try databases.openDB(path: fs.resolvedURL(for: "main.db", writing: true).path).dbKey
                _ = try databases.execute(dbKey: database, sql: "INSERT INTO notes VALUES (?)", parameters: [.string("user")])
                let rows = try databases.execute(dbKey: database, sql: "SELECT text FROM notes", parameters: []).2
                try expect(rows?.count == 2, "Copied SQLite databases must be writable")
            }),
            ("Development packages validate names before extraction", {
                try expect(DevelopmentPackage.relativePath("assets/文件 #1?%20.txt", isDirectory: false) == "assets/文件 #1?%20.txt", "Valid package paths must remain literal")
                try expect(DevelopmentPackage.relativePath("assets/", isDirectory: true) == "assets", "Directory entries may have a trailing slash")
                for path in ["", "/file", "../file", "a/../file", "./file", "a//file", "a\\file", "a\0file", "file/"] {
                    try expectError(.invalidArgument) { _ = try DevelopmentPackage.relativePath(path, isDirectory: false) }
                }
            }),
            ("Development download digests match SHA-256", {
                let fixture = try Fixture()
                let file = fixture.root.appendingPathComponent("download.zip")
                try Data("abc".utf8).write(to: file)
                try expect(DevelopmentPackage.digest(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "Download digest must be SHA-256 of the exact bytes")
            }),
            ("Publishing a complete development package preserves data, temporary files and open descriptors", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                try fs.writeFile(path: "saved.txt", data: Data("saved".utf8))
                try fs.writeFile(path: "/tmp/in-progress.txt", data: Data("temporary".utf8))
                let descriptor = try fs.open(path: "/app/seed.txt", flags: 0)
                defer { try? fs.close(fd: descriptor) }
                let staging = fixture.root.appendingPathComponent("next-package", isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try Data("updated".utf8).write(to: staging.appendingPathComponent("seed.txt"))
                let package = DevelopmentPackage(rootURL: staging, sha256: "test")
                try package.install(at: fixture.app)
                package.discard()
                try expect(fs.readFile(path: "/app/seed.txt") == Data("updated".utf8), "New path reads must see the complete replacement")
                try expect(fs.read(fd: descriptor, length: 4, position: 0) == Data("seed".utf8), "An open descriptor must retain its original file")
                try expect(fs.readFile(path: "/data/saved.txt") == Data("saved".utf8), "Package refresh must preserve durable data")
                try expect(fs.readFile(path: "/tmp/in-progress.txt") == Data("temporary".utf8), "Package refresh must preserve the session's temporary files")
                try expect(!fs.readdir(path: "/app").contains("app.json"), "Files removed from the new package must not linger")
            }),
            ("A failed development package publication restores the previous root", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let package = DevelopmentPackage(rootURL: fixture.root.appendingPathComponent("missing-stage"), sha256: "test")
                try expectError(.notFound) { try package.install(at: fixture.app) }
                try expect(fs.readFile(path: "/app/seed.txt") == Data("seed".utf8), "Failed publication must restore the last complete package")
            }),
            ("Development pages and /app change together only after a package is published", {
                let fixture = try Fixture()
                let fs = try fixture.filesystem()
                let app = AppInfo(name: "fixture", appId: "fixture", apiVersion: 2, homepage: "index.html")
                let project = InstalledProject(appInfo: app, rootURL: fixture.app, developmentServerURL: URL(string: "http://localhost:5173/mobile/")!)
                try Data("old page".utf8).write(to: fixture.app.appendingPathComponent("index.html"))
                guard let pageURL = project.pageURL(for: "/index.html?tab=2#content") else { throw TestFailure(description: "Missing page URL") }
                try expect(pageURL.isFileURL, "API 2 must not load Vite's live page or HMR client")
                try expect(pageURL.path == fixture.app.appendingPathComponent("index.html").path, "The page must come from the mounted package")
                try expect(pageURL.query == "tab=2" && pageURL.fragment == "content", "Local navigation must preserve URL parameters")
                let staging = fixture.root.appendingPathComponent("next-package", isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try Data("new page".utf8).write(to: staging.appendingPathComponent("index.html"))
                try Data("new seed".utf8).write(to: staging.appendingPathComponent("seed.txt"))
                let package = DevelopmentPackage(rootURL: staging, sha256: "next")
                let localPage = URL(fileURLWithPath: pageURL.path)
                try expect(Data(contentsOf: localPage) == Data("old page".utf8), "A staged update must not replace the running page")
                try expect(fs.readFile(path: "/app/seed.txt") == Data("seed".utf8), "A staged update must not replace native resources")
                try package.install(at: fixture.app)
                try expect(Data(contentsOf: localPage) == Data("new page".utf8), "Reload must execute the newly published page")
                try expect(Data(contentsOf: localPage) == fs.readFile(path: "/app/index.html"), "Page code and native /app must read the same package")
                try expect(fs.readFile(path: "/app/seed.txt") == Data("new seed".utf8), "New code must see its new resources immediately")
            }),
            ("WebKit profile IDs stay stable across updates and differ across apps", {
                var app = AppInfo(name: "one", appId: "fixture", homepage: "index.html")
                let identifier = app.websiteDataStoreIdentifier
                // Changing this mapping would strand existing persistent website data.
                try expect(identifier.uuidString == "F16D05EC-6B29-848D-AC61-ADB1E9263F78", "The persistent WebKit profile changed")
                app.name = "renamed"
                app.version = "2.0.0"
                app.webServerEnabled = true
                try expect(app.websiteDataStoreIdentifier == identifier, "An update must keep the app's WebKit profile")
                app.appId = "other"
                try expect(app.websiteDataStoreIdentifier != identifier, "Two app IDs shared a profile")
                app.appId = "café"
                let composed = app.websiteDataStoreIdentifier
                app.appId = "cafe\u{301}"
                try expect(app.websiteDataStoreIdentifier == composed, "Equivalent app IDs must resolve to the same profile")
            }),
            ("A project requiring HTTP cannot fall back to file URLs", {
                let fixture = try Fixture()
                let info = AppInfo(name: "fixture", appId: "fixture", apiVersion: 2, homepage: "index.html", webServerEnabled: true)
                for devURL: URL? in [nil, URL(string: "http://localhost:5173/")] {
                    let project = InstalledProject(appInfo: info, rootURL: fixture.app, developmentServerURL: devURL)
                    try expect(project.pageURL(for: "index.html") == nil, "Missing server address must prevent local navigation")
                    try expect(project.pageURL(for: "index.html", localServerAddress: "") == nil, "An empty address must fail")
                    let address = "http://127.0.0.1:60008"
                    try expect(project.pageURL(for: "file:///index.html", localServerAddress: address) == nil, "File URLs must not bypass the server")
                    try expect(project.pageURL(for: "/index.html?a=1#b", localServerAddress: address)?.absoluteString == address + "/index.html?a=1#b", "Missing URL components")
                }
            }),
            ("Page routing preserves legacy Vite sessions and package HTTP settings", {
                let fixture = try Fixture()
                for version: Int? in [nil, 1, 2] {
                    let app = AppInfo(name: "fixture", appId: "fixture", apiVersion: version, homepage: "index.html", webServerEnabled: true)
                    let project = InstalledProject(appInfo: app, rootURL: fixture.app, developmentServerURL: URL(string: "http://localhost:5173/mobile/")!)
                    let url = project.pageURL(for: "/index.html?tab=2", localServerAddress: "http://127.0.0.1:60008")
                    if version == 2 {
                        try expect(project.usesLocalWebServer, "API 2 development must honor the package's HTTP setting")
                        try expect(url?.absoluteString == "http://127.0.0.1:60008/index.html?tab=2", "Package HTTP pages must avoid the live Vite server")
                    } else {
                        try expect(!project.usesLocalWebServer, "Legacy development must continue using Vite")
                        try expect(url?.absoluteString == "http://localhost:5173/mobile/index.html?tab=2", "Legacy pages must keep Vite's base URL")
                    }
                    try expect(project.pageURL(for: "https://example.com/other")?.absoluteString == "https://example.com/other", "Explicit remote navigation must keep its URL")
                }
            }),
        ]

        var failures = 0
        for (name, operation) in tests {
            do {
                try operation()
                print("PASS \(name)")
            } catch {
                failures += 1
                FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
            }
        }
        if failures != 0 { exit(1) }
        print("Passed \(tests.count) native regression tests")
    }
}
