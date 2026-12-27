import Foundation
import OSLog

/// An error of Reprise's own, which has its text in English too.
nonisolated protocol LoggedError: LocalizedError {
    var english: String { get }
}

nonisolated extension Error {
    /// What went wrong, for the debug log: the same whatever language Reprise is in. macOS describes its
    /// errors in that language, so those go by their domain, code and file.
    var logText: String {
        if let error = self as? any LoggedError { return error.english }
        let error = self as NSError
        let file = (error.userInfo[NSFilePathErrorKey] as? String).map { ": \($0)" } ?? ""
        let cause = error.underlyingErrors.first.map { ", \($0.logText)" } ?? ""
        return "\(error.domain) (\(error.code))\(file)\(cause)"
    }
}

extension LocalizedStringResource {
    /// The text as it is in the code.
    nonisolated var english: String {
        var text = self
        text.locale = Locale(identifier: "en")
        return String(localized: text)
    }
}

/// Serializes appends, rotation, and clearing. Disabled calls don't evaluate the message or touch the file system.
nonisolated final class DebugLog: @unchecked Sendable {
    static let key = "debugLogging"
    static let shared = DebugLog(defaults: isTesting ? nil : .standard)

    private let defaults: UserDefaults?
    private let directoryOverride: URL?
    private let sizeLimit: Int
    private let queue = DispatchQueue(label: "dev.nikiomori.reprise.debug-log")
    private let files = FileManager.default
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    init(defaults: UserDefaults?, directory: URL? = nil, sizeLimit: Int = 2 * 1024 * 1024) {
        precondition(sizeLimit > 0)
        self.defaults = defaults
        directoryOverride = directory
        self.sizeLimit = sizeLimit
    }

    private var directory: URL {
        directoryOverride ?? files.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Logs/Reprise", directoryHint: .isDirectory)
    }

    private var isEnabled: Bool { defaults?.bool(forKey: Self.key) == true }

    func write(_ category: String, _ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let date = Date.now
        let message = message()
        queue.sync {
            guard isEnabled else { return }
            do {
                try append("\(Self.formatter.string(from: date)) [\(category)] \(message)")
            } catch {
                log.error("Debug log write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Waits for an in-progress write after the setting is turned off.
    func finishWriting() { queue.sync {} }

    func finderTarget() throws -> URL {
        try queue.sync {
            let folder = directory
            let active = logURL(in: folder, generation: 0)
            if files.fileExists(atPath: active.path) { return active }
            try createDirectory(folder)
            return folder
        }
    }

    func clear() throws {
        try queue.sync {
            let folder = directory
            for generation in 0...2 {
                try removeIfPresent(logURL(in: folder, generation: generation))
            }
        }
    }

    private func append(_ message: String) throws {
        // Keep each event on one line and truncate an unusually large message at a UTF-8 boundary.
        let line = message.components(separatedBy: .newlines).joined(separator: " ")
        var bytes = line.utf8.prefix(sizeLimit - 1)
        while bytes.endIndex != line.utf8.endIndex, line.utf8[bytes.endIndex] & 0xC0 == 0x80 {
            bytes = bytes.dropLast()
        }
        var data = Data(bytes)
        data.append(0x0A)

        let folder = directory
        let active = logURL(in: folder, generation: 0)
        if let size = try fileSize(active) {
            if size <= sizeLimit - data.count {
                let handle = try FileHandle(forWritingTo: active)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                return
            }
            let previous = logURL(in: folder, generation: 1)
            let oldest = logURL(in: folder, generation: 2)
            try removeIfPresent(oldest)
            if try fileSize(previous) != nil { try files.moveItem(at: previous, to: oldest) }
            if size <= sizeLimit {
                try files.moveItem(at: active, to: previous)
            } else {
                try files.removeItem(at: active)
            }
        }
        try createDirectory(folder)
        guard files.createFile(atPath: active.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func createDirectory(_ folder: URL) throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func logURL(in folder: URL, generation: Int) -> URL {
        folder.appending(path: generation == 0 ? "debug.log" : "debug.log.\(generation)")
    }

    private func fileSize(_ file: URL) throws -> Int? {
        do {
            return try files.attributesOfItem(atPath: file.path)[.size] as? Int
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func removeIfPresent(_ file: URL) throws {
        do {
            try files.removeItem(at: file)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // Clearing an empty log or rotating for the first time.
        }
    }
}
