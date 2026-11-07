import Foundation
import SwiftArchive

/// The metadata endpoint is served by vite-plugin-minip, separately from built app packages.
struct DevelopmentProject: Decodable {
    let version: Int
    let app: AppInfo
    let snapshot: Snapshot?

    struct Snapshot: Decodable {
        let sha256: String
    }

    struct ConfigurationChanged: LocalizedError {
        var errorDescription: String? {
            String(localized: "The app ID or API version changed. Close this development session and scan its QR code again.")
        }
    }

    static func serverURL(from address: String) throws -> URL {
        guard var components = URLComponents(string: address),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else {
            throw ErrorMsg(errorDescription: String(localized: "Invalid development server address."))
        }
        if !components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath += "/"
        }
        guard let url = components.url else {
            throw ErrorMsg(errorDescription: String(localized: "Invalid development server address."))
        }
        return url
    }

    static func load(from serverURL: URL) async throws -> InstalledProject {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let manifest = try await readManifest(from: serverURL, session: session)
        try Task.checkCancellation()
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("minip-dev-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            if manifest.app.effectiveAPIVersion >= 2 {
                let package = try await preparePackage(manifest, serverURL: serverURL, session: session)
                defer { package.discard() }
                try Task.checkCancellation()
                try package.install(at: rootURL)
            }
            return InstalledProject(appInfo: manifest.app, rootURL: rootURL, developmentServerURL: serverURL, developmentSnapshotSHA256: manifest.snapshot?.sha256)
        } catch {
            try? FileManager.default.removeItem(at: rootURL)
            throw error
        }
    }

    static func prepareUpdate(for project: InstalledProject, previousSHA256: String?) async throws -> DevelopmentPackage? {
        guard let serverURL = project.developmentServerURL else { return nil }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let manifest = try await readManifest(from: serverURL, session: session, expectedApp: project.appInfo)
        guard manifest.app.effectiveAPIVersion >= 2, manifest.snapshot?.sha256 != previousSHA256 else { return nil }
        return try await preparePackage(manifest, serverURL: serverURL, session: session)
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }

    private static func readManifest(from serverURL: URL, session: URLSession, expectedApp: AppInfo? = nil) async throws -> DevelopmentProject {
        let manifestURL = serverURL.appendingPathComponent("__minip__/app.json")
        let request = URLRequest(url: manifestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw ErrorMsg(errorDescription: String(localized: "Could not read the development app configuration. Check that Minip and vite-plugin-minip are up to date."))
        }
        let manifest: DevelopmentProject
        do {
            manifest = try JSONDecoder().decode(DevelopmentProject.self, from: data)
        } catch {
            throw ErrorMsg(errorDescription: String(localized: "Could not read the development app configuration. Check that Minip and vite-plugin-minip are up to date."))
        }
        let app = manifest.app
        if let expectedApp, app.appId != expectedApp.appId || app.effectiveAPIVersion != expectedApp.effectiveAPIVersion {
            throw ConfigurationChanged()
        }
        try app.validateRuntimeRequirements()
        guard manifest.version == 1,
              !app.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !app.homepage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ErrorMsg(errorDescription: String(localized: "Could not read the development app configuration. Check that Minip and vite-plugin-minip are up to date."))
        }
        if app.effectiveAPIVersion >= 2 {
            guard let hash = manifest.snapshot?.sha256, hash.count == 64,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw MinipError(.notSupported, "Update vite-plugin-minip to provide package files for API version 2 development sessions")
            }
        }
        return manifest
    }

    private static func preparePackage(_ manifest: DevelopmentProject, serverURL: URL, session: URLSession) async throws -> DevelopmentPackage {
        guard let snapshot = manifest.snapshot else { throw MinipError(.invalidState, "The development package is missing") }
        let archiveURL = serverURL.appendingPathComponent("__minip__/snapshots/\(snapshot.sha256).zip")
        let request = URLRequest(url: archiveURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        let (download, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: download) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw MinipError(.ioError, "Could not download the development package. Keep the Vite server running.")
        }
        guard try DevelopmentPackage.digest(of: download) == snapshot.sha256 else {
            throw MinipError(.ioError, "The development package checksum did not match. Try reconnecting.")
        }
        let archive = try ArchiveReader(url: download, format: .zip)
        var names = Set<String>()
        for entry in archive.entries {
            guard entry.kind == .file || entry.kind == .directory else {
                throw MinipError(.invalidArgument, "Development packages must contain regular files and directories")
            }
            let name = try DevelopmentPackage.relativePath(entry.path, isDirectory: entry.kind == .directory)
            guard names.insert(name).inserted else { throw MinipError(.invalidArgument, "The development package contains duplicate paths") }
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("minip-dev-stage-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try await archive.extract(to: staging)
            try Task.checkCancellation()
            let appData = try Data(contentsOf: staging.appendingPathComponent("app.json"))
            let app = try JSONDecoder().decode(AppInfo.self, from: appData)
            try app.validateRuntimeRequirements()
            guard app == manifest.app else { throw MinipError(.ioError, "The development package does not match its configuration. Try reconnecting.") }
            return DevelopmentPackage(rootURL: staging, sha256: snapshot.sha256)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }
}
