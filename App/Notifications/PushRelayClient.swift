import Foundation

/// Talks to the push relay in `Server/`.
///
/// The relay checks every call except unregistering against Render with the caller's own
/// credential, sent as a bearer token. It uses the credential for that call only and never
/// stores it.
struct PushRelayClient: Sendable {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    enum Failure: Error, Equatable {
        case notSignedIn
        /// 409 from registering: no admin has turned push on for the workspace yet.
        case workspaceOff
        /// 409 from turning push on: no webhook points at the relay.
        case noWebhook(String)
        /// 403: not a member, or (turning push on or off) not an admin.
        case forbidden(String)
        case failed(String)

        var message: String {
            switch self {
            case .notSignedIn: "Sign in again to change push notifications."
            case .workspaceOff: "Push isn't turned on for this workspace yet. Ask a workspace admin to turn it on."
            case let .noWebhook(message), let .forbidden(message), let .failed(message): message
            }
        }
    }

    struct WorkspaceStatus: Decodable, Equatable, Sendable {
        let enabled: Bool
        /// Where the workspace's webhook has to point. The relay says, so the app never builds it.
        let webhookURL: String
    }

    let baseURL: URL
    let credential: @Sendable () async -> String?
    let send: Send

    init(
        baseURL: URL,
        credential: @escaping @Sendable () async -> String?,
        send: @escaping Send = { try await URLSession.shared.data(for: $0) }
    ) {
        self.baseURL = baseURL
        self.credential = credential
        self.send = send
    }

    /// The relay from `PushRelayURL` in Info.plist, or `nil` when the build has none, which hides
    /// push entirely.
    static func configured(
        credential: @escaping @Sendable () async -> String?,
        bundle: Bundle = .main
    ) -> PushRelayClient? {
        guard let text = bundle.object(forInfoDictionaryKey: "PushRelayURL") as? String,
              let url = URL(string: text), url.scheme == "https" else { return nil }
        return PushRelayClient(baseURL: url, credential: credential)
    }

    func status(ownerID: String) async throws -> WorkspaceStatus {
        let data = try await call("GET", ["workspaces", ownerID])
        do {
            return try JSONDecoder().decode(WorkspaceStatus.self, from: data)
        } catch {
            throw Failure.failed("The push relay sent an answer the app doesn't understand.")
        }
    }

    func enable(ownerID: String) async throws {
        _ = try await call("PUT", ["workspaces", ownerID])
    }

    func disable(ownerID: String) async throws {
        _ = try await call("DELETE", ["workspaces", ownerID])
    }

    func register(ownerID: String, token: String, sandbox: Bool, serviceIDs: [String]) async throws {
        struct Body: Encodable { let sandbox: Bool; let serviceIds: [String] }
        let body = try JSONEncoder().encode(Body(sandbox: sandbox, serviceIds: serviceIDs))
        _ = try await call("PUT", ["workspaces", ownerID, "devices", token], body: body)
    }

    /// Needs no credential, so a phone can stop its pushes even after its user left the workspace
    /// or signed out.
    func unregister(ownerID: String, token: String) async throws {
        _ = try await call("DELETE", ["workspaces", ownerID, "devices", token], authenticated: false)
    }

    private func call(
        _ method: String,
        _ path: [String],
        body: Data? = nil,
        authenticated: Bool = true
    ) async throws -> Data {
        var url = baseURL
        for component in path { url.append(path: component) }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        if authenticated {
            guard let key = await credential(), !key.isEmpty else { throw Failure.notSignedIn }
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await send(request)
        } catch {
            throw Failure.failed("Couldn't reach the push relay. Check your connection and try again.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200..<300).contains(status) else { return data }

        struct Message: Decodable { let message: String }
        let message = (try? JSONDecoder().decode(Message.self, from: data))?.message
        switch status {
        case 401: throw Failure.notSignedIn
        case 403: throw Failure.forbidden(Self.sentence(message ?? "You don't have access to that workspace."))
        case 409 where method == "PUT" && path.count == 4: throw Failure.workspaceOff
        case 409: throw Failure.noWebhook(Self.sentence(message ?? "The workspace has no webhook for the relay."))
        default: throw Failure.failed(Self.sentence(message ?? "The push relay answered with an error (\(status))."))
        }
    }

    /// The relay's messages are lowercase fragments ("only a workspace admin can turn on push").
    private static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        let capitalized = first.uppercased() + text.dropFirst()
        return capitalized.hasSuffix(".") ? capitalized : capitalized + "."
    }
}
