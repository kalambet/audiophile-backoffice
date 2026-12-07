import AppKit
import Foundation
import Network
import Security

public enum QobuzSignIn {
    public static let accountPage = URL(string: "https://play.qobuz.com/")!

    @MainActor
    public static func authorizeWebPlayer(storefront: String) async throws -> QobuzCredentials {
        let bundle = Bundle.main
        guard let helper = bundle.url(forResource: "qobuz-login", withExtension: "mjs"),
              let nodePath = configuredPath("QobuzNodePath", in: bundle),
              FileManager.default.isExecutableFile(atPath: nodePath),
              let modulePath = configuredPath("QobuzPlaywrightPath", in: bundle),
              FileManager.default.isReadableFile(atPath: modulePath) else {
            throw ImportProblem.message("Set up the local Qobuz browser helper or use Advanced setup.")
        }

        let process = Process()
        let reply = Pipe()
        let control = Pipe()
        let controlWriter = control.fileHandleForWriting
        defer { try? controlWriter.close() }
        process.executableURL = URL(fileURLWithPath: nodePath)
        process.arguments = [helper.path, modulePath]
        process.standardOutput = reply
        process.standardInput = control
        process.standardError = FileHandle.nullDevice
        // Avoid inherited Node options and Playwright network logging.
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": NSHomeDirectory(),
            "TMPDIR": FileManager.default.temporaryDirectory.path
        ]

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: ImportProblem.message("Could not start the Qobuz browser helper."))
                }
            }
        } onCancel: {
            try? controlWriter.close()
        }
        try Task.checkCancellation()
        switch status {
        case 0: break
        case 2: throw CancellationError()
        case 3: throw ImportProblem.message("Qobuz sign-in timed out. Try again.")
        default: throw ImportProblem.message("Could not complete Qobuz browser sign-in. Check Google Chrome and the helper setup.")
        }
        let data = try reply.fileHandleForReading.read(upToCount: 8193) ?? Data()
        guard data.count <= 8192, let session = try? JSONDecoder().decode(WebSession.self, from: data) else {
            throw ImportProblem.message("The browser did not return a Qobuz session.")
        }
        return try QobuzCredentials(
            appID: session.appID, token: session.token, storefront: storefront, experimental: true
        )
    }

    private static func configuredPath(_ key: String, in bundle: Bundle) -> String? {
        let path = UserDefaults.standard.string(forKey: key) ?? bundle.object(forInfoDictionaryKey: key) as? String
        guard let path, path.hasPrefix("/") else { return nil }
        return path
    }

    private struct WebSession: Decodable { let appID: String; let token: String }

    @MainActor
    public static func authorize(
        appID: String, authorizationKey: String, storefront: String, experimental: Bool
    ) async throws -> QobuzCredentials {
        let provisional = try QobuzCredentials(
            appID: appID, token: "pending", storefront: storefront, experimental: experimental
        )
        guard !authorizationKey.isEmpty else { throw ImportProblem.unauthorized }
        let path = "/callback/" + UUID().uuidString
        let receiver = try LoopbackReceiver(path: path)
        defer { receiver.listener.cancel() }
        let code = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                for try await event in receiver.events {
                    switch event {
                    case .listening(let port):
                        var components = URLComponents()
                        components.scheme = "https"
                        components.host = "www.qobuz.com"
                        components.path = "/signin/oauth"
                        components.queryItems = [
                            URLQueryItem(name: "ext_app_id", value: provisional.appID),
                            URLQueryItem(name: "redirect_url", value: "http://127.0.0.1:\(port)\(path)")
                        ]
                        guard let url = components.url, NSWorkspace.shared.open(url) else {
                            throw ImportProblem.message("Could not open the Qobuz sign-in page.")
                        }
                    case .code(let code):
                        return code
                    }
                }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(300))
                throw ImportProblem.message("Qobuz sign-in timed out. Try again.")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw ImportProblem.unauthorized }
            return first
        }
        let api = QobuzAPI(appID: provisional.appID, token: nil)
        let result: OAuthResult = try await api.read("oauth/callback", fields: [
            "code": code, "private_key": authorizationKey
        ])
        return try QobuzCredentials(
            appID: provisional.appID, token: result.token,
            storefront: provisional.storefront, experimental: experimental
        )
    }

    private struct OAuthResult: Decodable { let token: String }
}

public struct QobuzCompletion: Sendable {
    private let nonce = UUID().uuidString
    private let expiration: ContinuousClock.Instant
    private let returnURL: URL
    public var url: URL { returnURL }

    public init?(scheme: String, now: ContinuousClock.Instant = .now) {
        var link = URLComponents()
        link.scheme = scheme
        link.host = "qobuz"
        link.path = "/complete"
        link.queryItems = [URLQueryItem(name: "state", value: nonce)]
        guard let url = link.url else { return nil }
        returnURL = url
        expiration = now.advanced(by: .seconds(30))
    }

    public static func consume(
        _ incoming: URL, pending: inout Self?, now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard let completion = pending, now < completion.expiration, incoming == completion.returnURL else {
            return false
        }
        pending = nil
        return true
    }
}

private struct LoopbackReceiver: Sendable {
    enum Event: Sendable {
        case listening(UInt16)
        case code(String)
    }

    let listener: NWListener
    let events: AsyncThrowingStream<Event, Error>

    init(path: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let (events, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
        let queue = DispatchQueue(label: "MusicImport.qobuz-callback")
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                guard let port = listener?.port else {
                    continuation.finish(throwing: ImportProblem.incomplete)
                    return
                }
                continuation.yield(.listening(port.rawValue))
            case .failed, .waiting:
                continuation.finish(throwing: ImportProblem.message("Could not start the local Qobuz sign-in callback."))
            case .cancelled: continuation.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.receiveHeader(connection, path: path, bytes: Data(), continuation: continuation)
        }
        continuation.onTermination = { [weak listener] _ in listener?.cancel() }
        self.listener = listener
        self.events = events
        listener.start(queue: queue)
    }

    private static func receiveHeader(
        _ connection: NWConnection, path: String, bytes: Data,
        continuation: AsyncThrowingStream<Event, Error>.Continuation
    ) {
        let budget = 8192 - bytes.count
        guard budget > 0 else { connection.cancel(); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: budget) { chunk, _, complete, error in
            guard error == nil, let chunk else { connection.cancel(); return }
            let data = bytes + chunk
            if data.range(of: Data("\r\n\r\n".utf8)) == nil {
                if complete { connection.cancel() }
                else { receiveHeader(connection, path: path, bytes: data, continuation: continuation) }
                return
            }
            let request = String(decoding: data, as: UTF8.self)
                .components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
            let url = request.count == 3 && request.first == "GET"
                ? URLComponents(string: "http://127.0.0.1" + request[1]) : nil
            let codes = url?.queryItems?.filter { $0.name == "code_autorisation" } ?? []
            guard url?.path == path, codes.count == 1, let code = codes.first?.value,
                  !code.isEmpty, code.utf8.count <= 4096 else {
                respond(connection, status: "404 Not Found", text: "No active sign-in at this address.")
                return
            }
            connection.send(
                content: response(status: "200 OK", text: "Sign-in received. Return to Music Import."),
                completion: .contentProcessed { _ in
                    connection.cancel()
                    continuation.yield(.code(code))
                    continuation.finish()
                }
            )
        }
    }

    private static func respond(_ connection: NWConnection, status: String, text: String) {
        connection.send(content: response(status: status, text: text), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func response(status: String, text: String) -> Data {
        Data(("HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\n" +
              "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n" +
              "Content-Length: \(text.utf8.count)\r\n\r\n\(text)").utf8)
    }
}

public enum QobuzKeychain {
    public static func read() throws -> QobuzCredentials? {
        let query = base.merging([kSecReturnData as String: true]) { _, new in new }
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = value as? Data else { throw ImportProblem.incomplete }
        return try JSONDecoder().decode(QobuzCredentials.self, from: data)
    }

    public static func save(_ credentials: QobuzCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let fields = [kSecValueData as String: data]
        let status = SecItemUpdate(base as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            let item = base.merging(fields) { _, new in new }
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    public static func forget() throws {
        let status = SecItemDelete(base as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static var base: [String: AnyHashable] {
        [
            kSecClass as String: kSecClassGenericPassword as String,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "local.MusicImport") + ".Qobuz",
            kSecAttrAccount as String: "session"
        ]
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw ImportProblem.message("Could not access the Qobuz session in Keychain (\(status)).")
        }
    }
}
