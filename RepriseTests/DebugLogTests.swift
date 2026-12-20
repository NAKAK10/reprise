import Foundation
import Testing
@testable import Reprise

struct DebugLogTests {
    @Test func disabledLogDoesNotEvaluateMessagesOrCreateFiles() throws {
        try withLog { log, directory, defaults in
            log.write("test", unexpectedMessage())
            #expect(!FileManager.default.fileExists(atPath: directory.path))

            defaults.set(true, forKey: DebugLog.key)
            log.write("test", "retained message")
            let active = directory.appending(path: "debug.log")
            let before = try Data(contentsOf: active)

            defaults.set(false, forKey: DebugLog.key)
            log.write("test", unexpectedMessage())
            #expect(try Data(contentsOf: active) == before)
        }
    }

    @Test func enabledLogAppendsTimestampedLines() throws {
        try withLog { log, directory, defaults in
            defaults.set(true, forKey: DebugLog.key)
            log.write("call", "first event")
            log.write("drive", "second\nline")
            let contents = try String(contentsOf: directory.appending(path: "debug.log"), encoding: .utf8)
            let lines = contents.split(separator: "\n")
            #expect(lines.count == 2)
            let timestamp = #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}"#
            #expect(lines.first?.range(of: timestamp + #" \[call\] first event$"#, options: .regularExpression) != nil)
            #expect(lines.last?.range(of: timestamp + #" \[drive\] second line$"#, options: .regularExpression) != nil)
        }
    }

    @Test func rotationKeepsThreeFilesAndDropsTheOldest() throws {
        let limit = 80
        try withLog(sizeLimit: limit) { log, directory, defaults in
            defaults.set(true, forKey: DebugLog.key)
            for event in 1...5 {
                log.write("test", "event \(event) abcdefghijklmnopqrstuvwxyz")
            }
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(files.sorted() == ["debug.log", "debug.log.1", "debug.log.2"])
            for (name, event) in [("debug.log", 5), ("debug.log.1", 4), ("debug.log.2", 3)] {
                let data = try Data(contentsOf: directory.appending(path: name))
                #expect(data.count <= limit)
                #expect(String(decoding: data, as: UTF8.self).contains("event \(event)"))
            }

            defaults.set(false, forKey: DebugLog.key)
            try log.clear()
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    @Test func oversizedMessageKeepsValidUTF8WithinTheLimit() throws {
        let limit = 54
        try withLog(sizeLimit: limit) { log, directory, defaults in
            defaults.set(true, forKey: DebugLog.key)
            log.write("test", String(repeating: "🎙", count: 100))
            let data = try Data(contentsOf: directory.appending(path: "debug.log"))
            let line = try #require(String(data: data, encoding: .utf8))
            #expect(data.count <= limit)
            #expect(line.hasSuffix("🎙\n"))
        }
    }

    private func unexpectedMessage() -> String {
        Issue.record("A disabled log evaluated its message")
        return ""
    }

    private func withLog(sizeLimit: Int = 1_024, _ test: (DebugLog, URL, UserDefaults) throws -> Void) throws {
        let id = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appending(path: id, directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: id))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: id)
        }
        try test(DebugLog(defaults: defaults, directory: directory, sizeLimit: sizeLimit), directory, defaults)
    }
}
