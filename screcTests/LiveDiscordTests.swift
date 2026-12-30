import CryptoKit
import Foundation
import Testing

/// Stands in for Discord.
private final class FakeDiscord: URLProtocol {
    struct Request { let path: String, body: String, token: String? }
    nonisolated(unsafe) static var requests: [Request] = []
    nonisolated(unsafe) static var answers: [String: (Int, String)] = [:]
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: 4096), count > 0 { body += buffer.prefix(count) }
        }
        let path = request.url!.path()
        let (status, text) = Self.lock.withLock {
            Self.requests.append(.init(path: path, body: String(decoding: body, as: UTF8.self),
                                       token: request.value(forHTTPHeaderField: "Authorization")))
            return Self.answers[path] ?? (404, "")
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) struct LiveDiscordTests {
    private let host = LiveHostKeys(kind: .permanent)
    private let visitor = VisitorKey(P256.KeyAgreement.PrivateKey().publicKey)
    private let login = LiveLogin(code: "a-code", salt: Base64URL.encode(Data(repeating: 7, count: 16)))!

    private func ask(_ answer: String, status: Int = 200) async -> LiveAccount? {
        FakeDiscord.lock.withLock {
            FakeDiscord.requests = []
            FakeDiscord.answers = ["/api/oauth2/token": (status, #"{"access_token":"secret","token_type":"Bearer"}"#),
                                   "/api/oauth2/@me": (200, answer), "/api/oauth2/token/revoke": (200, "{}")]
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeDiscord.self]
        return await LiveDiscord(clientID: "42", configuration: configuration)
            .account(of: login, visitor: visitor, host: host)
    }

    @Test func redeemsAsksAndGivesBack() async throws {
        let account = await ask(#"{"application":{"id":"42"},"scopes":["identify"],"user":{"id":"123","username":"zoe","global_name":"Zoe W."}}"#)
        #expect(account == LiveAccount(id: "123", name: "Zoe W."))
        for _ in 0..<100 where FakeDiscord.lock.withLock({ FakeDiscord.requests.count }) < 3 { try await Task.sleep(for: .milliseconds(20)) }
        let requests = FakeDiscord.lock.withLock { FakeDiscord.requests }
        #expect(requests.map(\.path) == ["/api/oauth2/token", "/api/oauth2/@me", "/api/oauth2/token/revoke"])
        let verifier = try #require(LiveDiscord.verifier(host: host.link.hostKey, visitor: visitor, salt: login.salt))
        #expect(Set(requests[0].body.split(separator: "&")) == [
            "grant_type=authorization_code", "code=a-code", "client_id=42", "code_verifier=\(verifier)",
            "redirect_uri=https%3A%2F%2Fscrec.app%2Flive%2F"])
        #expect(requests[1].token == "Bearer secret")
        #expect(requests[2].body.contains("token=secret"))
    }

    @Test func withoutADisplayNameTheUserName() async {
        #expect(await ask(#"{"application":{"id":"42"},"user":{"id":"5","username":"zoe","global_name":null}}"#)?.name == "zoe")
    }

    @Test(arguments: [
        #"{"application":{"id":"43"},"user":{"id":"5","username":"zoe"}}"#,   // another application's
        #"{"application":{"id":"42"}}"#,
        #"{"application":{"id":"42"},"user":{"id":"5/..","username":"zoe"}}"#,
        "nonsense",
    ]) func believesNothingElse(_ answer: String) async {
        #expect(await ask(answer) == nil)
    }

    @Test func aCodeThatIsNotGood() async {
        #expect(await ask("{}", status: 400) == nil)
    }

    /// Made with `verifierFor` in docs/live/discord.js; tools/live-e2e/units.mjs has the same.
    @Test func theSameVerifierAsThePage() throws {
        func key(_ byte: UInt8) throws -> P256.KeyAgreement.PublicKey {
            try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: byte, count: 32)).publicKey
        }
        #expect(LiveDiscord.verifier(host: try key(1), visitor: VisitorKey(try key(2)), salt: login.salt)
                == "EzkbCYHALQaD0MkquRvp9IXgja1m0AUVFlQ93ePKFW8")
        #expect(LiveDiscord.verifier(host: try key(1), visitor: VisitorKey(try key(2)), salt: "short") == nil)
    }
}
