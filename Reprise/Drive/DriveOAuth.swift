import AppKit
import CryptoKit
import Network
import OSLog
import Security

nonisolated struct DriveClient: Sendable {
    let id: String
    let secret: String
}

nonisolated enum DriveOAuth {
    struct Tokens: Decodable {
        let accessToken: String
        let refreshToken: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token"
        }
    }

    @MainActor static func connect(_ client: DriveClient, save: (String) throws -> Void) async throws {
        let verifier = try randomString()
        let state = try randomString()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let callback = try DriveCallback(state: state)
        let timeout = Task {
            try await Task.sleep(for: .seconds(180))
            callback.end(throwing: Failure("Google Drive authorization timed out."))
        }
        defer {
            timeout.cancel()
            callback.close()
        }
        var redirect = ""
        for try await event in callback.events {
            try Task.checkCancellation()
            switch event {
            case .ready(let port):
                redirect = "http://127.0.0.1:\(port)/callback"
                var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
                url.queryItems = [
                    .init(name: "client_id", value: client.id),
                    .init(name: "redirect_uri", value: redirect),
                    .init(name: "response_type", value: "code"),
                    .init(name: "scope", value: "https://www.googleapis.com/auth/drive.file"),
                    .init(name: "access_type", value: "offline"),
                    .init(name: "prompt", value: "consent"),
                    .init(name: "state", value: state),
                    .init(name: "code_challenge", value: challenge),
                    .init(name: "code_challenge_method", value: "S256"),
                ]
                guard let consent = url.url, NSWorkspace.shared.open(consent) else {
                    throw Failure("Couldn’t open the browser for Google Drive authorization.")
                }
            case .answer(let code, let connection):
                log.notice("Google Drive browser callback received")
                DebugLog.shared.write("oauth", "Google Drive browser callback received")
                timeout.cancel()
                do {
                    guard let code else { throw Failure("Google Drive access was declined.") }
                    let refresh = try await exchangeCode(client, code: code, redirect: redirect, verifier: verifier)
                    try save(refresh)
                } catch {
                    await DriveCallback.reply(to: connection, status: "400 Bad Request",
                                              message: String(localized: "Couldn’t connect. See Reprise settings for details."))
                    throw error
                }
                await DriveCallback.reply(to: connection, status: "200 OK", message: String(localized: "Connected. You can close this tab."))
                return
            }
        }
        throw CancellationError()
    }

    private static func exchangeCode(_ client: DriveClient, code: String, redirect: String, verifier: String) async throws -> String {
        DebugLog.shared.write("oauth", "Google Drive token exchange started")
        do {
            let tokens = try await token(client, fields: [
                ("grant_type", "authorization_code"), ("redirect_uri", redirect),
                ("code", code), ("code_verifier", verifier),
            ])
            try Task.checkCancellation()
            guard let refresh = tokens.refreshToken, !refresh.isEmpty else {
                throw Failure("Google didn’t provide a refresh token. Connect Google Drive again.")
            }
            log.notice("Google Drive token exchange succeeded")
            DebugLog.shared.write("oauth", "Google Drive token exchange succeeded")
            return refresh
        } catch {
            if !Task.isCancelled {
                log.error("Google Drive token exchange failed: \(DriveHTTPError.logMessage(for: error), privacy: .public)")
                DebugLog.shared.write("oauth", "Google Drive token exchange failed: \(DriveHTTPError.debugMessage(for: error))")
            }
            throw error
        }
    }

    static func refresh(_ client: DriveClient, token: String) async throws -> String {
        DebugLog.shared.write("oauth", "Google Drive access token refresh started")
        do {
            let tokens = try await self.token(client, fields: [("grant_type", "refresh_token"), ("refresh_token", token)])
            DebugLog.shared.write("oauth", "Google Drive access token refresh succeeded")
            return tokens.accessToken
        } catch {
            DebugLog.shared.write("oauth", "Google Drive access token refresh failed: \(DriveHTTPError.debugMessage(for: error))")
            throw error
        }
    }

    private static func token(_ client: DriveClient, fields: [(String, String)]) async throws -> Tokens {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let fields = fields + [("client_id", client.id), ("client_secret", client.secret)]
        request.httpBody = Data(fields.map { key, value in
            key + "=" + value.addingPercentEncoding(withAllowedCharacters: unreserved)!
        }.joined(separator: "&").utf8)
        let session = URLSession.oneOff()
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let reason = (try? JSONDecoder().decode(TokenError.self, from: data))?.error
            throw DriveHTTPError(status: status, reason: reason)
        }
        return try JSONDecoder().decode(Tokens.self, from: data)
    }

    private struct TokenError: Decodable { let error: String }

    private static func randomString() throws -> String {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure("Couldn’t start Google Drive authorization.") }
        return base64URL(bytes)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

final class DriveCallback {
    nonisolated enum Event: Sendable {
        case ready(UInt16)
        case answer(String?, NWConnection)
    }

    let events: AsyncThrowingStream<Event, any Error>
    private let continuation: AsyncThrowingStream<Event, any Error>.Continuation
    private let listener: NWListener
    private let state: String
    private var answered = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(state: String) throws {
        self.state = state
        (events, continuation) = AsyncThrowingStream.makeStream()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port { self.continuation.yield(.ready(port.rawValue)) }
                case .failed(let error): self.end(throwing: error)
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, !self.answered, self.connections.count < 8 else { return connection.cancel() }
                self.connections[ObjectIdentifier(connection)] = connection
                connection.start(queue: .main)
                self.receive(on: connection, header: Data())
            }
        }
        listener.start(queue: .main)
    }

    func end(throwing error: any Error) { continuation.finish(throwing: error) }

    func close() {
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        continuation.finish()
    }

    private func receive(on connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - header.count) { [weak self] chunk, _, complete, error in
            MainActor.assumeIsolated {
                guard let self else { return connection.cancel() }
                let data = header + (chunk ?? Data())
                if data.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.handle(data, on: connection)
                } else if data.count < 8192, !complete, error == nil {
                    self.receive(on: connection, header: data)
                } else {
                    connection.cancel()
                    self.connections.removeValue(forKey: ObjectIdentifier(connection))
                }
            }
        }
    }

    private func handle(_ data: Data, on connection: NWConnection) {
        let line = String(decoding: data, as: UTF8.self).prefix(while: { !$0.isNewline }).split(separator: " ")
        if !answered, line.count == 3, line[0] == "GET", line[1].hasPrefix("/callback?"),
           let url = URLComponents(string: String(line[1])), url.path == "/callback",
           let items = url.queryItems, items.filter({ $0.name == "state" }).map(\.value) == [state] {
            let code = items.first(where: { $0.name == "code" })?.value
            if code?.isEmpty == false || items.contains(where: { $0.name == "error" }) {
                answered = true
                continuation.yield(.answer(code, connection))
                return
            }
        }
        Task {
            await Self.reply(to: connection, status: "400 Bad Request", message: String(localized: "Invalid Google Drive callback."))
            connections.removeValue(forKey: ObjectIdentifier(connection))
        }
    }

    static func reply(to connection: NWConnection, status: String, message: String) async {
        let body = "<!doctype html><meta charset='utf-8'><title>Reprise</title><p>\(message)</p>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        await withCheckedContinuation { finished in
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
                finished.resume()
            })
        }
    }
}
