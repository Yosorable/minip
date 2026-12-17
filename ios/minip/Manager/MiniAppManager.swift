//
//  MiniAppManager.swift
//  minip
//
//  Created by LZY on 2023/9/26.
//

import FlyingFox
import FlyingSocks
import Foundation
import Kingfisher
import UIKit

class MiniAppManager {
    static let shared = MiniAppManager()
    let EmojiAppNames = ["🍇", "🍈", "🍉", "🍊", "🍋", "🍌", "🍍", "🥭", "🍎", "🍏", "🍐", "🍑", "🍒", "🍓", "🥝", "🍅", "🥥", "🥑", "🍆", "🥔", "🥕", "🌽", "🌶", "🥒", "🥬", "🥦", "🍄", "🥜", "🌰"]
    var openedProject: InstalledProject?
    var openedApp: AppInfo? {
        openedProject?.appInfo
    }
    var isClosingApp = false
    var webViewLogs = [String]()

    @MainActor private var httpServer: HTTPServer?
    @MainActor private var retryOnDisconnect = false
    @MainActor private(set) var serverAddress: String?
    var appMemoryStorage = [String: String]()

    private let fsLock = NSLock()
    private var fileSystemManager: FileSystemManager?
    private var developmentSyncTask: Task<Void, Never>?
    private(set) var developmentRequiresReconnect = false

    private init() {
        FileSystemManager.removeAbandonedSessions()
    }

    func appendWebViewLog(_ msg: String) {
        while self.webViewLogs.count >= 500 {
            self.webViewLogs.remove(at: 0)
        }
        self.webViewLogs.append(msg)
    }

    func getInstalledProjects() -> [InstalledProject] {
        let start = DispatchTime.now()
        defer {
            let end = DispatchTime.now()
            let nanoTime = end.uptimeNanoseconds - start.uptimeNanoseconds
            let timeInterval = Double(nanoTime) / 1_000_000
            logger.debug("[getInstalledProjects] cost \(timeInterval) ms")
        }
        var projects: [InstalledProject] = []
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            let fileURLs = try fileManager.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil)
            let decoder = JSONDecoder()
            for ele in fileURLs {
                let infoURL = ele.appendingPathComponent("app", conformingTo: .json)
                if ele.lastPathComponent != ".Trash", ele.lastPathComponent != ".data", ele.lastPathComponent != ".tmp", fileManager.fileExists(atPath: infoURL.path) {
                    do {
                        let data = try Data(contentsOf: infoURL, options: .mappedIfSafe)
                        let appInfo = try? decoder.decode(AppInfo.self, from: data)
                        if let appInfo {
                            projects.append(InstalledProject(appInfo: appInfo, rootURL: ele))
                        }
                    } catch {
                        logger.error("[getInstalledProjects] \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            logger.error("[getInstalledProjects] \(error.localizedDescription)")
        }

        var appIdSortListIndexMap = [String: Int]()
        let appIdSortList = Preferences.appSortList

        for i in 0 ..< appIdSortList.count {
            appIdSortListIndexMap[appIdSortList[i]] = i
        }

        projects.sort(by: { lhs, rhs in
            let lhsIndex = appIdSortListIndexMap[lhs.appId]
            let rhsIndex = appIdSortListIndexMap[rhs.appId]
            if let lhsIndex, let rhsIndex, lhsIndex != rhsIndex {
                return lhsIndex < rhsIndex
            } else if lhsIndex != nil, rhsIndex == nil {
                return false
            } else if lhsIndex == nil, rhsIndex != nil {
                return true
            }
            return lhs.rootURL.lastPathComponent.localizedStandardCompare(rhs.rootURL.lastPathComponent) == .orderedAscending
        })

        let newSortList = projects.map(\.appId)
        if newSortList != appIdSortList {
            Preferences.appSortList = newSortList
        }

        return projects
    }

    func getAppInfos() -> [AppInfo] {
        getInstalledProjects().map(\.appInfo)
    }

    func getFSManager() throws -> FileSystemManager? {
        self.fsLock.lock()
        defer { self.fsLock.unlock() }

        if self.fileSystemManager == nil, let project = openedProject {
            try project.appInfo.validateRuntimeRequirements()
            self.fileSystemManager = try FileSystemManager(
                apiVersion: project.appInfo.effectiveAPIVersion,
                appDirectory: project.rootURL,
                dataDirectory: Global.shared.projectDataFolderURL.appendingPathComponent(project.appId, isDirectory: true)
            )
        }

        return self.fileSystemManager
    }

    func clearOpenedApp() {
        developmentSyncTask?.cancel()
        developmentSyncTask = nil
        developmentRequiresReconnect = false
        let developmentRootURL = openedProject?.developmentServerURL == nil ? nil : openedProject?.rootURL
        self.openedProject = nil
        self.isClosingApp = false
        self.webViewLogs.removeAll()
        SQLiteDBManager.shared.clear()
        self.appMemoryStorage.removeAll()

        logger.debug("[Kingfisher] closed app, cleaning memory image cache")
        KingfisherManager.shared.cache.clearMemoryCache()

        self.fileSystemManager = nil
        if let developmentRootURL {
            try? FileManager.default.removeItem(at: developmentRootURL)
        }
    }
}

@MainActor
extension MiniAppManager {
    private var webServerRoot: URL? {
        guard !isClosingApp, let project = openedProject, project.usesLocalWebServer else { return nil }
        return project.rootURL
    }

    func setWebServerForeground(_ foreground: Bool) {
        // The old run() can report a disconnect on either side of the foreground callback.
        retryOnDisconnect = foreground
        guard foreground, webServerRoot != nil else { return }
        Task {
            guard await httpServer?.isListening != true else { return }
            guard retryOnDisconnect, webServerRoot != nil else { return }
            await restoreWebServer()
        }
    }

    private func prepareWebServer() async throws {
        let server = startWebServerIfNeeded()
        try await server.waitUntilListening()
        guard case .ip4(_, let port) = await server.listeningAddress, httpServer === server else {
            throw SocketError.disconnected
        }
        serverAddress = "http://127.0.0.1:\(port)"
    }

    private func restoreWebServer() async {
        do {
            try await prepareWebServer()
        } catch {
            logger.error("[http-server] Failed to resume: \(error.localizedDescription)")
        }
    }

    private func startWebServerIfNeeded() -> HTTPServer {
        // Keep ownership from startup until run() exits, including when isListening is still false.
        if let httpServer { return httpServer }
        let server = makeWebServer()
        httpServer = server
        Task {
            var disconnected = false
            do {
                try await server.run()
            } catch SocketError.disconnected {
                disconnected = true
            } catch {
                logger.error("[http-server] Server stopped: \(error.localizedDescription)")
            }
            httpServer = nil
            serverAddress = nil
            guard disconnected, retryOnDisconnect, webServerRoot != nil else { return }
            // Limit automatic retries to one per foreground session.
            retryOnDisconnect = false
            await restoreWebServer()
        }
        return server
    }

    private func makeWebServer() -> HTTPServer {
        var router = RoutedHTTPHandler()
        router.appendRoute("GET /*") { req in
            guard let root = await MiniAppManager.shared.webServerRoot else {
                return HTTPResponse(statusCode: .notFound)
            }
            do {
                // A package update can replace a file without changing its size or timestamp.
                var request = req
                request.headers[.ifModifiedSince] = nil
                request.headers[.ifNoneMatch] = nil
                return try await DirectoryHTTPHandler(root: root, cacheControl: [.noStore]).handleRequest(request)
            } catch {
                return HTTPResponse(statusCode: .notFound)
            }
        }
        router.appendRoute("POST /closeApp") { _ in
            DispatchQueue.main.async {
                (getTopViewController() as? MiniPageViewController)?.close()
            }
            return HTTPResponse(statusCode: .ok)
        }
        router.appendRoute("POST /ping") { req in
            var response = Data("pong".utf8)
            if let body = try? await req.bodyData {
                response.append(Data(" ".utf8))
                response.append(body)
            }
            return HTTPResponse(statusCode: .ok, body: response)
        }
        return HTTPServer(address: try! .inet(ip4: "127.0.0.1", port: 60008), logger: LoggerForFlyingFox(), handler: router)
    }
}

extension MiniAppManager {
    @MainActor
    private func createMiniAppRootViewController(project: InstalledProject) -> UIViewController {
        let appInfo = project.appInfo
        var vc: UIViewController
        var orientations: UIInterfaceOrientationMask?
        if let ori = appInfo.orientation {
            if ori == "landscape" {
                orientations = .landscape
            } else if ori == "portrait" {
                orientations = .portrait
            }
        }

        if let tabs = appInfo.tabs, tabs.count > 0 {
            let tabc = PannableTabBarController(orientations: orientations)

            var pages = [UINavigationController]()
            for (idx, ele) in tabs.enumerated() {
                let page = UINavigationController(rootViewController: MiniPageViewController(project: project, page: ele.path, title: ele.title, isRoot: true))
                page.tabBarItem = UITabBarItem(title: ele.title, image: UIImage(systemName: ele.systemImage), tag: idx)
                pages.append(page)
            }
            tabc.viewControllers = pages

            if let tc = appInfo.tintColor {
                let tint = UIColor(hexOrCSSName: tc)
                for ele in pages {
                    ele.navigationBar.tintColor = tint
                }
                tabc.tabBar.tintColor = tint
            }

            vc = tabc
        } else {
            let nvc = PannableNavigationViewController(rootViewController: MiniPageViewController(project: project, isRoot: true), orientations: orientations)
            if let tc = appInfo.tintColor {
                nvc.navigationBar.tintColor = UIColor(hexOrCSSName: tc)
            }
            vc = nvc
        }

        if appInfo.colorScheme == "dark" {
            vc.overrideUserInterfaceStyle = .dark
        } else if appInfo.colorScheme == "light" {
            vc.overrideUserInterfaceStyle = .light
        }

        return vc
    }

    func openMiniApp(parent: UIViewController, window: UIWindow? = nil, project: InstalledProject, animated: Bool = true, completion: (() -> Void)? = nil) {
        let app = project.appInfo

        Task { @MainActor in
            do {
                try app.validateRuntimeRequirements()
                if project.usesLocalWebServer {
                    try await self.prepareWebServer()
                }
            } catch {
                if project.developmentServerURL != nil {
                    try? FileManager.default.removeItem(at: project.rootURL)
                }
                let alert = UIAlertController(title: String(localized: "Error"), message: error.localizedDescription, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default))
                parent.present(alert, animated: true)
                return
            }

            self.openedProject = project
            self.developmentRequiresReconnect = false
            let vc = self.createMiniAppRootViewController(project: project)
            vc.modalPresentationStyle = .fullScreen

            if app.orientation == "landscape" {
                let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene
                windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape))
                try? await Task.sleep(nanoseconds: 220_000_000)
            }

            parent.present(vc, animated: animated, completion: completion)
            self.startDevelopmentSync(for: project)
        }
    }

    @MainActor
    private func startDevelopmentSync(for project: InstalledProject) {
        developmentSyncTask?.cancel()
        guard project.developmentServerURL != nil else { return }
        developmentSyncTask = Task { @MainActor [weak self] in
            var previousSHA256 = project.developmentSnapshotSHA256
            var previousError: String?
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    guard let self, self.openedProject?.rootURL == project.rootURL else { return }
                    guard let package = try await DevelopmentProject.prepareUpdate(for: project, previousSHA256: previousSHA256) else {
                        previousError = nil
                        continue
                    }
                    defer { package.discard() }
                    try Task.checkCancellation()
                    guard self.openedProject?.rootURL == project.rootURL else { return }
                    try package.install(at: project.rootURL)
                    previousSHA256 = package.sha256
                    previousError = nil
                    // Native /data, /tmp and open descriptors retain their session.
                    // A page only restarts after the complete /app tree is available.
                    for webView in MWebViewPool.shared.visibleWebViewSet {
                        if let page = webView.holderObject as? MiniPageViewController, page.project.rootURL == project.rootURL {
                            page.loadPage()
                        }
                    }
                } catch {
                    guard !Task.isCancelled, let self, self.openedProject?.rootURL == project.rootURL else { return }
                    let message = error.localizedDescription
                    if previousError != message {
                        logger.error("[Development] Package sync failed: \(message)")
                        self.appendWebViewLog("[Development] \(message)")
                        NotificationCenter.default.post(name: .logAppended, object: nil, userInfo: ["message": message])
                        previousError = message
                    }
                    if error is DevelopmentProject.ConfigurationChanged {
                        self.developmentRequiresReconnect = true
                        showSimpleError(err: error)
                        return
                    }
                }
            }
        }
    }
}
