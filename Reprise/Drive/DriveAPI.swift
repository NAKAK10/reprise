import CryptoKit
import Foundation
import OSLog

nonisolated struct DriveHTTPError: LocalizedError {
    let status: Int
    var reason: String? = nil

    var errorDescription: String? {
        if reason == "invalid_grant" { return String(localized: "Google Drive access expired. Disconnect and connect again.") }
        if let reason { return String(localized: "Google Drive returned HTTP \(status) (\(reason)).") }
        return String(localized: "Google Drive returned HTTP \(status).")
    }

    var canRetry: Bool {
        status == 408 || status == 429 || status >= 500
            || reason == "rateLimitExceeded" || reason == "userRateLimitExceeded"
    }

    static func logMessage(for error: any Error) -> String {
        guard let http = error as? Self else { return error.localizedDescription }
        return Self(status: http.status, reason: http.loggableReason).localizedDescription
    }

    static func debugMessage(for error: any Error) -> String {
        if let http = error as? Self {
            let reason = http.loggableReason.map { " (\($0))" } ?? ""
            return "HTTP \(http.status)\(reason)"
        }
        let failure = error as NSError
        let code = "\(failure.domain) (\(failure.code))"
        // Locally authored failures and file errors provide context without including request URLs,
        // headers, response bodies, or the underlying error's userInfo.
        if error is Failure || (error is CocoaError && !(error is DecodingError)) {
            return "\(code): \(failure.localizedDescription)"
        }
        return code
    }

    private var loggableReason: String? {
        // Public logs may include known Google error identifiers, but no arbitrary response text.
        switch reason {
        case "invalid_grant", "invalid_client", "invalid_request", "unauthorized_client", "unsupported_grant_type",
             "invalid_scope", "access_denied", "authError", "forbidden", "notFound", "insufficientPermissions",
             "rateLimitExceeded", "userRateLimitExceeded", "storageQuotaExceeded", "backendError":
            return reason
        default:
            return nil
        }
    }
}

final class DriveAPI {
    private static let files = URL(string: "https://www.googleapis.com/drive/v3/files")!
    private static let uploads = URL(string: "https://www.googleapis.com/upload/drive/v3/files")!
    private static let folderType = "application/vnd.google-apps.folder"

    private let client: DriveClient
    private let refreshToken: String
    private let session = URLSession.oneOff()
    private var accessToken: String?

    init(client: DriveClient, refreshToken: String) {
        self.client = client
        self.refreshToken = refreshToken
    }

    deinit { session.finishTasksAndInvalidate() }

    static func pathComponents(_ path: String) -> [String] {
        path.split(separator: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func callFolderName(title: String, date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let clean = String(String.UnicodeScalarView(title.unicodeScalars.map {
            forbidden.contains($0) ? "-" : $0
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(formatter.string(from: date)) \(clean)"
    }

    func upload(_ job: DriveUploadJob, path: String, includeScreen: Bool, state: DriveUploads) async throws -> String {
        let folder = URL(filePath: job.path, directoryHint: .isDirectory)
        let files = try await Self.localFiles(folder, includeScreen: includeScreen)
        guard !files.isEmpty else { throw Failure("The call’s local files are missing.") }
        let components = Self.pathComponents(path)
        var parent = "root"
        for name in components {
            parent = try await remoteFolder(named: name, parent: parent, state: state)
        }
        log.notice("Google Drive base folder resolved: \(components.last ?? "My Drive", privacy: .public) (\(parent, privacy: .public))")
        DebugLog.shared.write("drive", "Google Drive base folder resolved: \(components.isEmpty ? "My Drive" : components.joined(separator: "/")) (\(parent))")
        // Two calls can start in the same minute with the same title. Keep their files in separate folders.
        let marker = SHA256.hash(data: Data(job.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let call = try await remoteFolder(named: job.remoteName, parent: parent, marker: marker, state: state)
        for (file, mime, length) in files {
            let name = file.lastPathComponent
            let key = DriveUploadState.RemoteItem(parent: call, name: name, kind: mime)
            if try await find(name, parent: call, isFolder: false).isEmpty {
                log.notice("Google Drive file upload started: \(file.path, privacy: .public) (\(length) bytes), folder \(call, privacy: .public)")
                DebugLog.shared.write("drive", "Google Drive file upload started: \(file.path) (\(length) bytes), folder \(call)")
                let id = try await reservedID(for: key, state: state)
                let metadata = Metadata(id: id, name: name, parents: [call], mimeType: mime, appProperties: nil)
                var request = try createRequest(Self.uploads, metadata: metadata, query: [.init(name: "uploadType", value: "resumable")])
                request.setValue(mime, forHTTPHeaderField: "X-Upload-Content-Type")
                request.setValue(String(length), forHTTPHeaderField: "X-Upload-Content-Length")
                do {
                    let (_, response) = try await send(request)
                    guard let location = response.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:)),
                          location.scheme == "https", location.host == Self.uploads.host else {
                        throw Failure("Google Drive didn’t return an upload session.")
                    }
                    var put = URLRequest(url: location, timeoutInterval: 120)
                    put.httpMethod = "PUT"
                    put.setValue(mime, forHTTPHeaderField: "Content-Type")
                    put.setValue(String(length), forHTTPHeaderField: "Content-Length")
                    _ = try await send(put, file: file)
                    log.notice("Google Drive file upload completed: \(file.path, privacy: .public) (\(length) bytes), folder \(call, privacy: .public)")
                    DebugLog.shared.write("drive", "Google Drive file upload completed: \(file.path) (\(length) bytes), folder \(call)")
                } catch let error as DriveHTTPError where error.status == 409 {
                    try await confirmCreated(id, name: name, parent: call)
                    log.notice("Google Drive file upload skipped existing file: \(file.path, privacy: .public) (\(length) bytes), folder \(call, privacy: .public)")
                    DebugLog.shared.write("drive", "Google Drive file upload skipped existing file: \(file.path) (\(length) bytes), folder \(call)")
                }
            } else {
                log.notice("Google Drive file upload skipped existing file: \(file.path, privacy: .public) (\(length) bytes), folder \(call, privacy: .public)")
                DebugLog.shared.write("drive", "Google Drive file upload skipped existing file: \(file.path) (\(length) bytes), folder \(call)")
            }
        }
        return call
    }

    @concurrent private static func localFiles(_ folder: URL, includeScreen: Bool) async throws -> [(URL, String, Int)] {
        let types = [
            "audio.m4a": "audio/mp4", "you.m4a": "audio/mp4", "them.m4a": "audio/mp4",
            "you.wav": "audio/wav", "them.wav": "audio/wav", "screen.mov": "video/quicktime",
            "recording.json": "application/json", "transcript.json": "application/json", "transcript.txt": "text/plain",
        ]
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { file in
                let name = file.lastPathComponent
                guard let mime = types[name], includeScreen || name != "screen.mov" else { return nil }
                let properties = try file.resourceValues(forKeys: keys)
                guard properties.isRegularFile == true, properties.isSymbolicLink != true,
                      let size = properties.fileSize else { return nil }
                return (file, mime, size)
            }
    }

    private func remoteFolder(named base: String, parent: String, marker: String? = nil, state: DriveUploads) async throws -> String {
        var index = 1
        while true {
            let name = index == 1 ? base : "\(base) (\(index))"
            let matches = try await find(name, parent: parent, isFolder: true)
            let key = DriveUploadState.RemoteItem(parent: parent, name: name, kind: Self.folderType)
            if let existing = matches.first(where: { marker == nil || $0.appProperties?["repriseCall"] == marker })
                ?? matches.first(where: { $0.appProperties?["repriseCall"] == nil }) {
                try state.releaseReservation(for: key)
                if marker != nil {
                    log.notice("Google Drive call folder found: \(name, privacy: .public) (\(existing.id, privacy: .public))")
                    DebugLog.shared.write("drive", "Google Drive call folder found: \(name) (\(existing.id))")
                }
                return existing.id
            }
            if !matches.isEmpty {
                index += 1
                continue
            }
            let id = try await reservedID(for: key, state: state)
            let metadata = Metadata(id: id, name: name, parents: [parent], mimeType: Self.folderType,
                                    appProperties: marker.map { ["repriseCall": $0] })
            do {
                _ = try await send(createRequest(Self.files, metadata: metadata, query: []))
                if marker != nil {
                    log.notice("Google Drive call folder created: \(name, privacy: .public) (\(id, privacy: .public))")
                    DebugLog.shared.write("drive", "Google Drive call folder created: \(name) (\(id))")
                }
            } catch let error as DriveHTTPError where error.status == 409 {
                let existing = try await confirmCreated(id, name: name, parent: parent)
                if let marker, existing.appProperties?["repriseCall"] != marker {
                    try state.releaseReservation(for: key)
                    index += 1
                    continue
                }
                if marker != nil {
                    log.notice("Google Drive call folder found: \(name, privacy: .public) (\(id, privacy: .public))")
                    DebugLog.shared.write("drive", "Google Drive call folder found: \(name) (\(id))")
                }
            }
            return id
        }
    }

    private struct Item: Decodable {
        let id: String
        let name: String?
        let parents: [String]?
        let trashed: Bool?
        let appProperties: [String: String]?
    }

    private struct FileList: Decodable {
        let files: [Item]
        let nextPageToken: String?
    }

    private struct Metadata: Encodable {
        let id: String
        let name: String
        let parents: [String]
        let mimeType: String
        let appProperties: [String: String]?
    }

    private func find(_ name: String, parent: String, isFolder: Bool) async throws -> [Item] {
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        }
        let type = "mimeType \(isFolder ? "=" : "!=") '\(Self.folderType)'"
        let query = "name = '\(escape(name))' and '\(escape(parent))' in parents and trashed = false and \(type)"
        let fields = URLQueryItem(name: "fields", value: "nextPageToken,files(id,appProperties)")
        var page: String?
        var items: [Item] = []
        repeat {
            var url = URLComponents(url: Self.files, resolvingAgainstBaseURL: false)!
            url.queryItems = [.init(name: "q", value: query), fields] + (page.map { [.init(name: "pageToken", value: $0)] } ?? [])
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            let (data, _) = try await send(URLRequest(url: url.url!))
            let result = try JSONDecoder().decode(FileList.self, from: data)
            items += result.files
            page = result.nextPageToken
        } while page != nil
        return items
    }

    /// Reuse the same server-issued ID if a create's response is lost before Drive's name search catches up.
    private func reservedID(for item: DriveUploadState.RemoteItem, state: DriveUploads) async throws -> String {
        if let reserved = state.reservation(for: item) { return reserved }
        struct IDs: Decodable { let ids: [String] }
        let url = URL(string: Self.files.absoluteString + "/generateIds?count=1&space=drive")!
        let (data, _) = try await send(URLRequest(url: url))
        guard let id = try JSONDecoder().decode(IDs.self, from: data).ids.first else {
            throw Failure("Google Drive didn’t provide a file ID.")
        }
        try state.reserve(id, for: item)
        return id
    }

    @discardableResult
    private func confirmCreated(_ id: String, name: String, parent: String) async throws -> Item {
        var url = URLComponents(url: Self.files.appending(path: id), resolvingAgainstBaseURL: false)!
        url.queryItems = [.init(name: "fields", value: "id,name,parents,trashed,appProperties")]
        let (data, _) = try await send(URLRequest(url: url.url!))
        let item = try JSONDecoder().decode(Item.self, from: data)
        // The root alias is expanded to the real root ID in a file's parents.
        guard item.name == name, item.trashed == false, parent == "root" || item.parents?.contains(parent) == true else {
            throw Failure("Google Drive’s existing file was moved, renamed, or trashed.")
        }
        return item
    }

    private func createRequest(_ url: URL, metadata: Metadata, query: [URLQueryItem]) throws -> URLRequest {
        var url = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if !query.isEmpty { url.queryItems = query }
        var request = URLRequest(url: url.url!)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(metadata)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func send(_ request: URLRequest, file: URL? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0...1 {
            try Task.checkCancellation()
            if accessToken == nil { accessToken = try await DriveOAuth.refresh(client, token: refreshToken) }
            var authorized = request
            authorized.setValue("Bearer \(accessToken!)", forHTTPHeaderField: "Authorization")
            let (data, response) = if let file {
                try await session.upload(for: authorized, fromFile: file)
            } else {
                try await session.data(for: authorized)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let response = response as? HTTPURLResponse, (200...201).contains(status) { return (data, response) }
            if status == 401, attempt == 0 {
                accessToken = nil
                continue
            }
            struct ErrorBody: Decodable {
                struct Body: Decodable {
                    struct Detail: Decodable { let reason: String? }
                    let errors: [Detail]?
                }
                let error: Body
            }
            let reason = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.errors?.first?.reason
            throw DriveHTTPError(status: status, reason: reason)
        }
        throw DriveHTTPError(status: 401)
    }
}
