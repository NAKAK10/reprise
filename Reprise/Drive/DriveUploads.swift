import Foundation
import Observation
import OSLog

enum DriveSettings {
    static let uploadKey = "driveUpload"
    static let clientIDKey = "driveClientID"
    static let pathKey = "driveFolderPath"
    static let screenKey = "driveIncludeScreen"
    static let defaultPath = "Reprise"
    static let keychainService = "dev.nikiomori.reprise.drive"
    static let secretAccount = "clientSecret"
    static let tokenAccount = "refreshToken"

    static var clientSecret: String {
        Keychain.read(account: secretAccount, service: keychainService) ?? ""
    }
}

struct DriveUploadJob: Codable, Equatable {
    let path: String
    let remoteName: String
}

struct DriveUploadState: Codable {
    struct RemoteItem: Codable, Hashable {
        let parent: String
        let name: String
        let kind: String
    }

    private(set) var pending: [DriveUploadJob] = []
    private(set) var uploaded: Set<String> = []
    var reservations: [RemoteItem: String] = [:]
    var lastResult: String?

    mutating func enqueue(_ job: DriveUploadJob) {
        guard !uploaded.contains(job.path), !pending.contains(where: { $0.path == job.path }) else { return }
        pending.append(job)
    }

    mutating func complete(_ job: DriveUploadJob) {
        uploaded.insert(job.path)
        pending.removeAll { $0.path == job.path }
    }

    static func load(from url: URL) throws -> Self {
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self()
        }
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

@Observable final class DriveUploads {
    static let shared = DriveUploads()

    private let url = URL.applicationSupportDirectory.appending(path: "Reprise/drive-uploads.json")
    private var state = DriveUploadState()
    private var queueError: String?
    @ObservationIgnored private var queueLoaded = false
    private var connectionError: String?
    private var refreshToken: String?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var tryAgain = false
    private var authorization: Task<Void, Never>?

    var connected: Bool { refreshToken != nil }
    var connecting: Bool { authorization != nil }
    var pendingCount: Int { state.pending.count }
    var connectionMessage: String? { connectionError }
    var status: String { queueError ?? state.lastResult ?? String(localized: "No uploads yet") }

    private init() {
        refreshToken = Keychain.read(account: DriveSettings.tokenAccount, service: DriveSettings.keychainService)
    }

    func loadQueue() {
        guard !queueLoaded else { return }
        do {
            var disk = try DriveUploadState.load(from: url)
            for job in state.pending { disk.enqueue(job) }
            state = disk
            queueLoaded = true
            queueError = nil
            log.notice("Google Drive queue loaded from \(self.url.path, privacy: .public): \(disk.pending.count) pending")
            DebugLog.shared.write("drive", "Google Drive queue loaded from \(self.url.path): \(disk.pending.count) pending")
        } catch {
            reportQueueError(error)
        }
    }

    func connect(clientID: String, secret: String) {
        guard !connected, !connecting else { return }
        let client = DriveClient(id: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
                                 secret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        log.notice("Google Drive connect started with client ID prefix \(String(client.id.prefix(12)), privacy: .public)")
        DebugLog.shared.write("drive", "Google Drive connect started")
        authorization = Task {
            defer { authorization = nil }
            connectionError = nil
            do {
                guard Keychain.write(client.secret, account: DriveSettings.secretAccount, service: DriveSettings.keychainService) else {
                    throw Failure("Couldn’t save the Google Drive client secret to Keychain.")
                }
                try await DriveOAuth.connect(client) { token in
                    guard Keychain.write(token, account: DriveSettings.tokenAccount, service: DriveSettings.keychainService) else {
                        throw Failure("Couldn’t save Google Drive access to Keychain.")
                    }
                    UserDefaults.standard.set(client.id, forKey: DriveSettings.clientIDKey)
                    refreshToken = token
                }
                log.notice("Google Drive connected")
                DebugLog.shared.write("drive", "Google Drive connected")
                retryPending()
            } catch {
                if Task.isCancelled {
                    log.notice("Google Drive connect cancelled")
                    DebugLog.shared.write("drive", "Google Drive connect cancelled")
                } else {
                    connectionError = error.localizedDescription
                    log.error("Google Drive connect failed: \(DriveHTTPError.logMessage(for: error), privacy: .public)")
                    DebugLog.shared.write("drive", "Google Drive connect failed: \(DriveHTTPError.debugMessage(for: error))")
                }
            }
        }
    }

    func cancelConnect() { authorization?.cancel() }

    func disconnect() {
        connectionError = nil
        guard Keychain.write(nil, account: DriveSettings.tokenAccount, service: DriveSettings.keychainService) else {
            let message = String(localized: "Couldn’t remove Google Drive access from Keychain.")
            connectionError = message
            log.error("Google Drive disconnect failed: \(message, privacy: .public)")
            DebugLog.shared.write("drive", "Google Drive disconnect failed: \(message)")
            return
        }
        refreshToken = nil
        worker?.cancel()
        log.notice("Google Drive disconnected")
        DebugLog.shared.write("drive", "Google Drive disconnected")
    }

    func enqueue(_ recording: Recording, in folder: URL) {
        guard UserDefaults.standard.bool(forKey: DriveSettings.uploadKey) else { return }
        let job = DriveUploadJob(path: folder.standardizedFileURL.path,
                                 remoteName: DriveAPI.callFolderName(title: recording.title, date: recording.startedAt))
        // Keep the job in memory if the disk write fails. No requests start until it is persisted.
        let pendingCount = state.pending.count
        state.enqueue(job)
        if state.pending.count > pendingCount {
            log.notice("Google Drive job enqueued: \(job.path, privacy: .public) as \(job.remoteName, privacy: .public)")
            DebugLog.shared.write("drive", "Google Drive job enqueued: \(job.path) as \(job.remoteName)")
        }
        retryPending()
    }

    func retryPending() {
        guard UserDefaults.standard.bool(forKey: DriveSettings.uploadKey) else {
            worker?.cancel()
            return
        }
        loadQueue()
        guard queueLoaded else { return }
        do {
            if !state.pending.isEmpty { try state.save(to: url) }
            queueError = nil
        } catch {
            reportQueueError(error)
            return
        }
        if worker != nil {
            tryAgain = true
            return
        }
        guard let refreshToken, !state.pending.isEmpty else { return }
        let client = DriveClient(id: UserDefaults.standard.string(forKey: DriveSettings.clientIDKey) ?? "",
                                 secret: DriveSettings.clientSecret)
        log.notice("Google Drive queue retry started: \(self.pendingCount) pending")
        DebugLog.shared.write("drive", "Google Drive queue retry started: \(self.pendingCount) pending")
        worker = Task(priority: .background) {
            defer {
                worker = nil
                if tryAgain {
                    tryAgain = false
                    retryPending()
                }
            }
            let api = DriveAPI(client: client, refreshToken: refreshToken)
            let defaults = UserDefaults.standard
            let path = defaults.string(forKey: DriveSettings.pathKey) ?? DriveSettings.defaultPath
            let includeScreen = defaults.bool(forKey: DriveSettings.screenKey)
            for job in state.pending {
                do {
                    let remote = try await upload(job, with: api, path: path, includeScreen: includeScreen)
                    try Task.checkCancellation()
                    var updated = state
                    updated.complete(job)
                    updated.reservations = updated.reservations.filter { $0.key.parent != remote }
                    updated.lastResult = String(localized: "Uploaded \(job.remoteName)")
                    try updated.save(to: url)
                    state = updated
                    log.notice("Google Drive upload completed for \(job.path, privacy: .public) as \(job.remoteName, privacy: .public)")
                    DebugLog.shared.write("drive", "Google Drive upload completed for \(job.path) as \(job.remoteName)")
                } catch {
                    guard !Task.isCancelled else {
                        DebugLog.shared.write("drive", "Google Drive upload cancelled for \(job.path)")
                        return
                    }
                    let message = error.localizedDescription
                    state.lastResult = String(localized: "Upload failed: \(message)")
                    do { try state.save(to: url) } catch { reportQueueError(error) }
                    log.error("Google Drive upload failed for \(job.path, privacy: .public) as \(job.remoteName, privacy: .public): \(DriveHTTPError.logMessage(for: error), privacy: .public)")
                    DebugLog.shared.write("drive", "Google Drive upload failed for \(job.path) as \(job.remoteName): \(DriveHTTPError.debugMessage(for: error))")
                    if let error = error as? DriveHTTPError, error.status == 401 || error.reason == "invalid_grant" { return }
                }
            }
        }
    }

    private func upload(_ job: DriveUploadJob, with api: DriveAPI, path: String, includeScreen: Bool) async throws -> String {
        for delay in [2, 4] {
            do {
                try Task.checkCancellation()
                return try await api.upload(job, path: path, includeScreen: includeScreen, state: self)
            } catch {
                try Task.checkCancellation()
                let retryable = (error as? DriveHTTPError)?.canRetry ?? (error is URLError)
                guard retryable else { throw error }
                log.notice("Google Drive upload retry in \(delay)s for \(job.path, privacy: .public) as \(job.remoteName, privacy: .public): \(DriveHTTPError.logMessage(for: error), privacy: .public)")
                DebugLog.shared.write("drive", "Google Drive upload retry in \(delay)s for \(job.path) as \(job.remoteName): \(DriveHTTPError.debugMessage(for: error))")
                try await Task.sleep(for: .seconds(delay))
            }
        }
        return try await api.upload(job, path: path, includeScreen: includeScreen, state: self)
    }

    func reservation(for item: DriveUploadState.RemoteItem) -> String? { state.reservations[item] }

    func reserve(_ id: String, for item: DriveUploadState.RemoteItem) throws {
        var updated = state
        updated.reservations[item] = id
        try updated.save(to: url)
        state = updated
    }

    func releaseReservation(for item: DriveUploadState.RemoteItem) throws {
        guard state.reservations[item] != nil else { return }
        var updated = state
        updated.reservations.removeValue(forKey: item)
        try updated.save(to: url)
        state = updated
    }

    private func reportQueueError(_ error: any Error) {
        let message = error.localizedDescription
        queueError = String(localized: "Couldn’t save or read the upload queue: \(message)")
        log.error("Google Drive queue error at \(self.url.path, privacy: .public): \(message, privacy: .public)")
        DebugLog.shared.write("drive", "Google Drive queue error at \(self.url.path): \(DriveHTTPError.debugMessage(for: error))")
    }
}
