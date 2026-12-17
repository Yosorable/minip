//
//  AppInfo.swift
//  minip
//
//  Created by LZY on 2025/2/1.
//

import CryptoKit
import Foundation

struct AppInfo: Hashable, Codable {
    var name: String // manifest/package name; only suggests the initial directory name
    var displayName: String? // optional user-facing project name
    var appId: String
    /// Host API behavior. Missing declarations retain version 1 semantics.
    var apiVersion: Int?
    var author: String?
    var website: String?
    var icon: String?
    var version: String? // x.x.x (0.0.1)
    var description: String?
    var homepage: String
    var title: String? // homepage title
    var tabs: [TabConfig]?
    var navigationBarStatus: String? // display, hidden(default)
    var colorScheme: String? // dark, light (default auto)
    var alwaysInSafeArea: Bool? // webview safearea layout
    var backgroundColor: String? // css name or hex
    var tintColor: String? // css name or hex
    var webServerEnabled: Bool? // web server
    var orientation: String? // landscape, portrait, all by default

    var files: [File]? // file list

    // MARK: For iOS

    var iOS_disableSwipeBackGesture: Bool?
    var iOS_disableTextInteraction: Bool?
    var iOS_scrollbar: ScrollbarConfig?

    var effectiveAPIVersion: Int { apiVersion ?? MinipAPIVersion.undeclared }

    /// Installed and development projects with the same app ID share a persistent WebKit profile.
    var websiteDataStoreIdentifier: UUID {
        let name = appId.precomposedStringWithCanonicalMapping
        var bytes = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        // UUIDv8 with the RFC 9562 variant. WebKit reserves the all-zero UUID.
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }

    func validateRuntimeRequirements() throws {
        _ = try MinipAPIVersion.validate(apiVersion)
        guard !appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              appId != ".", appId != "..",
              appId.rangeOfCharacter(from: .controlCharacters) == nil,
              !appId.contains("/"), !appId.contains("\\") else {
            throw MinipError.invalidArgument("appId")
        }
    }
}

/// Runtime representation of an installed project or a development session.
///
/// `AppInfo.name` belongs to the project manifest and must not be used to
/// locate the project after installation. `rootURL` is discovered while
/// scanning Documents and remains fixed for the lifetime of a running
/// project session. API 2 development sessions run their synchronized package;
/// legacy sessions load pages directly from `developmentServerURL`.
struct InstalledProject: Hashable {
    let appInfo: AppInfo
    let rootURL: URL
    let developmentServerURL: URL?
    let developmentSnapshotSHA256: String?

    init(appInfo: AppInfo, rootURL: URL, developmentServerURL: URL? = nil, developmentSnapshotSHA256: String? = nil) {
        self.appInfo = appInfo
        self.rootURL = rootURL.standardizedFileURL
        self.developmentServerURL = developmentServerURL
        self.developmentSnapshotSHA256 = developmentSnapshotSHA256
    }

    var appId: String {
        appInfo.appId
    }

    var title: String {
        if let displayName = appInfo.displayName, !displayName.isEmpty {
            return displayName
        }
        return developmentServerURL == nil ? rootURL.lastPathComponent : appInfo.name
    }

    var loadsPagesFromDevelopmentServer: Bool {
        // LEGACY_API_V1_COMPAT: Only metadata-only sessions run Vite's live pages.
        developmentServerURL != nil && appInfo.effectiveAPIVersion == 1
    }

    var usesLocalWebServer: Bool {
        !loadsPagesFromDevelopmentServer && appInfo.webServerEnabled == true
    }

    /// Page code and /app use the same published package throughout API 2 development.
    func pageURL(for path: String, localServerAddress: String? = nil) -> URL? {
        if loadsPagesFromDevelopmentServer { return developmentURL(for: path) }
        if let url = URL(string: path), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            return url
        }
        let relativePath = String(path.drop(while: { $0 == "/" }))
        if usesLocalWebServer {
            guard let localServerAddress, let baseURL = URL(string: localServerAddress + "/"),
                  let url = URL(string: relativePath, relativeTo: baseURL)?.absoluteURL,
                  url.scheme == "http", url.host == "127.0.0.1", url.port == baseURL.port else { return nil }
            return url
        }
        let baseURL = URL(fileURLWithPath: rootURL.path, isDirectory: true)
        return URL(string: relativePath, relativeTo: baseURL)?.absoluteURL
            ?? baseURL.appendingPathComponent(relativePath)
    }

    /// Native routes are relative to the project root, including routes starting with `/`.
    func developmentURL(for path: String) -> URL? {
        guard let developmentServerURL else { return nil }
        if let url = URL(string: path), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            return url
        }
        let relativePath = String(path.drop(while: { $0 == "/" }))
        guard let url = URL(string: relativePath, relativeTo: developmentServerURL)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    var launchURL: String {
        if let developmentServerURL {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let address = developmentServerURL.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "minip://dev/\(address)"
        }
        return "minip://open/\(appId)"
    }
}

extension AppInfo {
    struct TabConfig: Hashable, Codable {
        var path: String
        var title: String
        var systemImage: String
    }

    struct File: Hashable, Codable {
        var name: String
        var path: String
    }

    struct ScrollbarConfig: Hashable, Codable {
        var hide: Bool?
        var verticalInsets: EdgeInsets?
        var horizontalInsets: EdgeInsets?
        var disableBounces: Bool? // enable pull to refresh will disable this config
    }

    struct EdgeInsets: Hashable, Codable {
        var top: CGFloat?
        var left: CGFloat?
        var bottom: CGFloat?
        var right: CGFloat?
    }
}
