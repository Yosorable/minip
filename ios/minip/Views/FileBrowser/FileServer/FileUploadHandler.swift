import Darwin
import FlyingFox
import Foundation

struct FileUploadHandler: HTTPHandler {
    let root: URL

    func handleRequest(_ request: HTTPRequest) async -> HTTPResponse {
        var body = request.bodySequence.makeAsyncIterator()
        let status: HTTPStatusCode
        do {
            status = try await save(request, body: &body)
        } catch {
            let error = error as NSError
            switch (error.domain, error.code) {
            case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)):
                status = HTTPStatusCode(507, phrase: "Insufficient Storage")
            default:
                status = .internalServerError
            }
        }

        // FlyingFox leaves large request bodies on the socket when a handler returns early.
        if status != .ok {
            while !Task.isCancelled, (try? await body.next()) != nil {}
        }
        return HTTPResponse(statusCode: status)
    }

    private func save(_ request: HTTPRequest, body: inout HTTPBodySequence.Iterator) async throws -> HTTPStatusCode {
        // FlyingFox exposes a zero-length body when Content-Length is absent, even for chunked uploads.
        guard request.headers[.transferEncoding] == nil,
              let length = request.headers[.contentLength] else { return .lengthRequired }
        guard let directory = request.query["dir"], !directory.utf8.contains(0),
              let name = request.query["filename"], !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.utf8.contains(0),
              let expectedSize = Int(length), expectedSize >= 0,
              expectedSize == request.bodySequence.count else { return .badRequest }
        if let size = request.query["size"], Int(size) != expectedSize { return .badRequest }

        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.appending(component: "minip-upload-\(UUID().uuidString)")
        try Data().write(to: temporary, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: temporary) }

        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var received = 0
        while let chunk = try await body.next() {
            try Task.checkCancellation()
            guard chunk.count <= expectedSize - received else { return .badRequest }
            try handle.write(contentsOf: chunk)
            received += chunk.count
        }
        guard received == expectedSize else { return .badRequest }
        try handle.close()

        let root = self.root.resolvingSymlinksInPath().standardizedFileURL
        let parent = root.appending(path: directory, directoryHint: .isDirectory).resolvingSymlinksInPath().standardizedFileURL
        guard parent.pathComponents.starts(with: root.pathComponents) else { return .badRequest }
        let destination = parent.appending(component: name)
        try Task.checkCancellation()
        // tmp and Documents share the app's data volume. A single rename creates or replaces the file atomically.
        guard Darwin.rename(temporary.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return .ok
    }
}
