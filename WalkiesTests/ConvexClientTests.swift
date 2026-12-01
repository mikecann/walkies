import Foundation
import Testing
@testable import Walkies

/// Access tokens last a minute and a sync can run for several, so a client kept for a whole
/// sync asks for its token on each call (Account.client()).
@MainActor
@Suite(.serialized)
struct ConvexClientTests {
    @Test func eachCallGetsTheTokenItsAskedForNotTheOneItStartedWith() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeaderStub.self]
        HeaderStub.seen = []
        var client = ConvexClient(token: "access-1", session: URLSession(configuration: configuration))
        let tokens = Tokens(["access-1", "access-2"])
        client.freshToken = { await tokens.next() }
        let _: Nothing? = try await client.query("sync:snapshot")
        let _: Nothing? = try await client.query("sync:snapshot")
        // Signed out meanwhile: the call fails here, as an expired token would, and isn't sent.
        await #expect(throws: ConvexError.self) {
            let _: Nothing? = try await client.query("sync:snapshot")
        }
        #expect(HeaderStub.seen == ["Bearer access-1", "Bearer access-2"], "a later call still sent the token the client started with")
    }
}

/// What the session hands out, one per call, then nothing once it's signed out.
@MainActor final class Tokens {
    private var left: [String]
    init(_ tokens: [String]) { left = tokens }
    func next() -> String? { left.isEmpty ? nil : left.removeFirst() }
}

nonisolated final class HeaderStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var seen: [String?] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.seen.append(request.value(forHTTPHeaderField: "Authorization"))
        let url = request.url!
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"status":"success","value":null}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
