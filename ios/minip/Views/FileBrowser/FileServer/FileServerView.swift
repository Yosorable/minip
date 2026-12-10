//
//  FileServerView.swift
//  minip
//
//  Created by LZY on 2025/3/28.
//

import FlyingFox
import SwiftUI

struct FileServerView: View {
    @Environment(\.dismiss) var dismiss
    @State private var serverTask: Task<Void, Never>?
    @State private var serverAddress: String?

    var body: some View {
        NavigationView {
            List {
                Section {
                    if let serverAddress {
                        Button {
                            UIPasteboard.general.string = serverAddress
                            showSimpleSuccess(msg: String(localized: "Copied"))
                        } label: {
                            HStack {
                                Text(verbatim: serverAddress)
                                    .font(.system(size: 14, design: .monospaced))
                                    .foregroundStyle(Color(uiColor: .label))
                                Spacer()
                                Image(systemName: "doc.on.doc")
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                            }
                            .contentShape(Rectangle())
                        }
                    } else {
                        Text(serverTask?.isCancelled == false ? "Unknown" : String(localized: "File server is not running"))
                    }
                } header: {
                    Text("Network")
                } footer: {
                    VStack(alignment: .leading) {
                        Text("1. Start the file server.")
                        Text("2. On the same network, use another device’s web browser to open the displayed URL.")
                        Text("3. Transfer files.")
                        Text("The file server will automatically shut down if you leave this page, the app goes to the background, or your device's screen turns off.")
                            .padding(.vertical)
                    }
                }
                Button {
                    if serverTask != nil {
                        stopFileServer()
                    } else {
                        startFileServer()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Text(serverTask != nil ? String(localized: "Stop") : String(localized: "Start"))
                        Spacer()
                    }
                }
            }
            .navigationBarTitle(Text("File Server"), displayMode: .inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Close")
                    }
                }
            }
        }
        .onDisappear { stopFileServer() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            stopFileServer()
        }
    }

    private func stopFileServer() {
        serverTask?.cancel()
        serverAddress = nil
    }

    private func startFileServer() {
        serverTask = Task {
            defer {
                serverAddress = nil
                serverTask = nil
            }
            do {
                let server = try await makeFileServer()
                try Task.checkCancellation()
                let previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await server.run() }
                    group.addTask { @MainActor in
                        try await server.waitUntilListening()
                        try Task.checkCancellation()
                        serverAddress = getIPAddresses().ipv4.map { "http://\($0):8080" }
                    }
                    while try await group.next() != nil {}
                }
            } catch {
                if !Task.isCancelled {
                    logger.error("[file-server] error: \(error.localizedDescription)")
                }
            }
        }
    }

    private func makeFileServer() async throws -> HTTPServer {
        let serv = HTTPServer(config: .init(
            address: try .inet(ip4: "0.0.0.0", port: 8080),
            timeout: 60 * 60,
            sharedRequestBufferSize: 64 * 1024,
            logger: LoggerForFlyingFox(prefix: "file-server")
        ))
        let documentURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

        // frontend
        await serv.appendRoute("GET /", to: .file(named: "web/index.html"))
        await serv.appendRoute("GET /index.css", to: .file(named: "web/index.css"))
        await serv.appendRoute("GET /index.js", to: .file(named: "web/index.js"))
        for name in ["minip.png", "folder.png", "file.png"] {
            await serv.appendRoute(HTTPRoute("GET /assets/\(name)"), to: .file(named: "web/assets/\(name)"))
        }

        // download file
        let dirHandler = DirectoryHTTPHandler(root: documentURL)
        await serv.appendRoute("GET /file/*") { req in
            var _req: HTTPRequest = req
            _req.path = String(_req.path.dropFirst(5))
            do {
                return try await dirHandler.handleRequest(_req)
            } catch {
                return HTTPResponse(statusCode: .notFound)
            }
        }

        // list files and folders
        // {"path": "/"}
        await serv.appendRoute("POST /files") { req in
            if let data = try? await req.bodyData,
               let jsonObj = try? JSONSerialization.jsonObject(with: data)
                as? [String: String],
               let path = jsonObj["path"]
            {
                do {
                    let files = try listFilesAndFolders(in: documentURL.appending(path: path))
                    var res = [[String:Any]]()
                    for file in files.folders + files.files {
                        res.append([
                            "name": file.fileName,
                            "type": file.isFolder ? "folder" : "file",
                            "path": file.url.path.dropFirst(documentURL.path.count),
                            "size": file.size ?? "-",
                            "modified": (file.lastModified != nil) ? formatDateToLocalString(file.lastModified!) : "unknown"
                        ])
                    }
                    let resBody = try JSONSerialization.data(withJSONObject: res)
                    return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: resBody)
                } catch {
                    return HTTPResponse(statusCode: .internalServerError)
                }
            }
            return HTTPResponse(statusCode: .badRequest)
        }

        // delete file or folder
        // {"path": "/", "file": "hello.txt"}
        await serv.appendRoute("POST /delete") { req in
            if let data = try? await req.bodyData,
               let jsonObj = try? JSONSerialization.jsonObject(with: data)
                as? [String: String],
               let path = jsonObj["path"], let file = jsonObj["file"] {
                do {
                    let toDel = documentURL.appending(path: path).appending(component: file)
                    try FileManager.default.removeItem(at: toDel)
                    return HTTPResponse(statusCode: .ok)
                } catch {
                    return HTTPResponse(statusCode: .internalServerError)
                }
            }
            return HTTPResponse(statusCode: .badRequest)
        }

        // creare file or folder
        // {"path": "/", "file": "hello.txt", "type": "folder"}
        await serv.appendRoute("POST /create") { req in
            if let data = try? await req.bodyData,
               let jsonObj = try? JSONSerialization.jsonObject(with: data)
                as? [String: String],
               let path = jsonObj["path"],
               let file = jsonObj["file"],
               let tp = jsonObj["type"] {
                let isFolder = tp == "folder"
                let url = documentURL.appending(path: path).appending(component: file)

                if FileManager.default.fileExists(atPath: url.path) {
                    return HTTPResponse(statusCode: .internalServerError)
                }

                do {
                    if isFolder {
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    } else {
                        try Data().write(to: url)
                    }
                    return HTTPResponse(statusCode: .ok)
                } catch {
                    return HTTPResponse(statusCode: .internalServerError)
                }
            }
            return HTTPResponse(statusCode: .badRequest)
        }

        // rename file or folder
        // {"path": "/", "file": "hello.txt", "rename": "world.txt"}
        await serv.appendRoute("POST /rename") { req in
            if let data = try? await req.bodyData,
               let jsonObj = try? JSONSerialization.jsonObject(with: data)
                as? [String: String],
               let path = jsonObj["path"],
               let file = jsonObj["file"],
               let rename = jsonObj["rename"] {
                do {
                    let folder = documentURL.appending(path: path)
                    let ori = folder.appending(path: file)
                    let dst = folder.appending(path: rename)
                    try FileManager.default.moveItem(at: ori, to: dst)
                    return HTTPResponse(statusCode: .ok)
                } catch {
                    return HTTPResponse(statusCode: .internalServerError)
                }
            }
            return HTTPResponse(statusCode: .badRequest)
        }

        await serv.appendRoute("POST /upload", to: FileUploadHandler(root: documentURL))
        return serv
    }
}
