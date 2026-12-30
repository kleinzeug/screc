import CryptoKit
import Foundation

/// Finds out from Discord whose login a visitor has passed on.
///
/// The page never redeems the code. This Mac does, with a verifier made of its own key, the
/// visitor's key and a salt: somebody who gets hold of the code can do nothing with it, and a
/// dishonest broadcaster cannot pass a visitor's login on as their own. Nothing is kept but the
/// account's id and name, and the token is given back at once.
struct LiveDiscord: Sendable {
    /// Of the registered application, the same as in `docs/live/discord.js`. Public. While it
    /// is empty nobody can log in.
    static let clientID = ""
    static let current = clientID.isEmpty ? nil : LiveDiscord(clientID: clientID)

    /// Where Discord sent the visitor back to. It has to be named again when redeeming.
    private static let page = "https://screc.app/live/"
    private static let api = URL(string: "https://discord.com/api/")!

    let clientID: String
    private let session: URLSession

    init(clientID: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.clientID = clientID
        configuration.timeoutIntervalForRequest = 6
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpAdditionalHeaders = ["User-Agent": "DiscordBot (https://screc.app, 1)"]
        session = URLSession(configuration: configuration)
    }

    /// Nil: nobody's, or it could not be found out.
    func account(of login: LiveLogin, visitor: VisitorKey, host: LiveHostKeys) async -> LiveAccount? {
        do {
            guard let verifier = Self.verifier(host: host.link.hostKey, visitor: visitor, salt: login.salt)
            else { return nil }
            let token: Token = try await ask("oauth2/token", form: [
                "grant_type": "authorization_code", "code": login.code, "redirect_uri": Self.page,
                "client_id": clientID, "code_verifier": verifier,
            ])
            defer { giveBack(token.access_token) }
            let answer: Authorization = try await ask("oauth2/@me", token: token.access_token)
            // A token of another application says nothing about who is here.
            guard answer.application.id == clientID, let user = answer.user,
                  (1...20).contains(user.id.utf8.count), user.id.allSatisfy({ $0.isASCII && $0.isNumber })
            else { return nil }
            let name = user.global_name.flatMap { $0.isEmpty ? nil : $0 } ?? user.username
            return LiveAccount(id: user.id, name: name)
        } catch {
            // Never the code, the token or a name.
            Log.live.error("Discord did not confirm a login: \(Self.reason(error), privacy: .public)")
            return nil
        }
    }

    /// The same as `verifierFor` in `docs/live/discord.js`.
    static func verifier(host: P256.KeyAgreement.PublicKey, visitor: VisitorKey, salt: String) -> String? {
        guard let salt = Base64URL.decode(salt), salt.count == 16 else { return nil }
        let text = Data("screc discord 1".utf8) + host.x963Representation + visitor.bytes + salt
        return Base64URL.encode(Data(SHA256.hash(data: text)))
    }

    // MARK: Requests

    private struct Token: Decodable { let access_token: String }
    private struct Authorization: Decodable {
        struct Application: Decodable { let id: String }
        struct User: Decodable { let id: String, username: String, global_name: String? }
        let application: Application
        let user: User?
    }
    private struct Refusal: Error { let status: Int }

    private static func reason(_ error: any Error) -> String {
        switch error {
        case let refusal as Refusal: "status \(refusal.status)"
        case let error as URLError: "network error \(error.code.rawValue)"
        default: "unexpected answer"
        }
    }

    private func ask<Answer: Decodable>(_ path: String, form: [String: String]? = nil,
                                        token: String? = nil) async throws -> Answer {
        try JSONDecoder().decode(Answer.self, from: try await send(path, form: form, token: token))
    }

    private func send(_ path: String, form: [String: String]?, token: String?) async throws -> Data {
        var request = URLRequest(url: Self.api.appending(path: path))
        if let form {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let plain = CharacterSet(charactersIn: "a"..."z").union(.init(charactersIn: "A"..."Z"))
                .union(.init(charactersIn: "0"..."9")).union(.init(charactersIn: "-._~"))
            request.httpBody = Data(form.map { name, value in
                name + "=" + (value.addingPercentEncoding(withAllowedCharacters: plain) ?? "")
            }.joined(separator: "&").utf8)
        }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Refusal(status: status) }
        return data
    }

    /// Nobody waits for it. Unless it works, the token ends by itself after some days.
    private func giveBack(_ token: String) {
        Task {
            do { _ = try await send("oauth2/token/revoke", form: ["token": token, "client_id": clientID], token: nil) }
            catch { Log.live.notice("a Discord token could not be given back: \(Self.reason(error), privacy: .public)") }
        }
    }
}
