import Foundation
import Testing
@testable import Reprise

@MainActor struct DriveTests {
    @Test func sanitizesCallFolderName() {
        let date = Date(timeIntervalSince1970: 0)
        let name = DriveAPI.callFolderName(title: " 企画/定例:Zoom\nお知らせ\u{0001} ", date: date, timeZone: .gmt)
        #expect(name == "1970-01-01 00.00 企画-定例-Zoom-お知らせ-")
    }

    @Test func splitsPathFromMyDriveRoot() {
        #expect(DriveAPI.pathComponents("/ 通話録音 // Reprise /") == ["通話録音", "Reprise"])
        #expect(DriveAPI.pathComponents(" / ") == [])
    }

    @Test func debugErrorsExcludeUntrustedOAuthDetails() {
        let detail = "auth-code=synthetic-secret"
        let response = DriveHTTPError(status: 400, reason: detail)
        #expect(DriveHTTPError.debugMessage(for: response) == "HTTP 400")
        #expect(DriveHTTPError.debugMessage(for: DriveHTTPError(status: 400, reason: "invalid_grant")) == "HTTP 400 (invalid_grant)")

        let transportError = URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: detail])
        #expect(!DriveHTTPError.debugMessage(for: transportError).contains(detail))
    }

    @Test(.timeLimit(.minutes(1))) func loopbackRejectsWrongStateBeforeAcceptingCode() async throws {
        let callback = try DriveCallback(state: "expected")
        defer { callback.close() }
        var events = callback.events.makeAsyncIterator()
        guard case .ready(let port) = try await events.next() else {
            Issue.record("Loopback listener did not start")
            return
        }
        let session = URLSession.oneOff()
        defer { session.finishTasksAndInvalidate() }
        let endpoint = "http://127.0.0.1:\(port)/callback"
        let wrongState = URL(string: endpoint + "?state=wrong&code=example")!
        let (_, rejected) = try await session.data(from: wrongState)
        #expect((rejected as? HTTPURLResponse)?.statusCode == 400)

        let valid = URL(string: endpoint + "?state=expected&code=example")!
        async let browser = session.data(from: valid)
        guard case .answer(let code, let connection) = try await events.next() else {
            Issue.record("Loopback listener did not receive the code")
            return
        }
        #expect(code == "example")
        await DriveCallback.reply(to: connection, status: "200 OK", message: "Connected. You can close this tab.")
        let (page, accepted) = try await browser
        #expect((accepted as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: page, as: UTF8.self).contains("Connected. You can close this tab."))
    }

    @Test func queuePersistsPendingAndCompletedPaths() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let url = directory.appending(path: "queue.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = DriveUploadJob(path: "/calls/one", remoteName: "A call")
        let second = DriveUploadJob(path: "/calls/two", remoteName: "Another call")
        let item = DriveUploadState.RemoteItem(parent: "root", name: "Reprise", kind: "folder")
        var state = try DriveUploadState.load(from: url)
        state.enqueue(first)
        state.enqueue(second)
        state.enqueue(first)
        state.reservations[item] = "drive-id"
        try state.save(to: url)

        state = try DriveUploadState.load(from: url)
        #expect(state.pending == [first, second])
        #expect(state.reservations[item] == "drive-id")
        state.complete(first)
        state.lastResult = "Uploaded A call"
        try state.save(to: url)

        state = try DriveUploadState.load(from: url)
        state.enqueue(first)
        #expect(state.pending == [second])
        #expect(state.uploaded == [first.path])
        #expect(state.lastResult == "Uploaded A call")
    }
}
