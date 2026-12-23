// SPDX-License-Identifier: MIT
// Copyright (c) the Topdeck contributors. MIT License; see THIRD_PARTY_NOTICES.md.
// swift-format-ignore-file

import XCTest
@testable import TopdeckUsage

/// Grok's valid rate-limit reset cards: read from made-up gRPC-Web bytes, and never allowed to hurt
/// the quota rows.
@MainActor
final class GrokResetCardsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Parsing

    func testCountsValidAndUndatedCardsAndSkipsExpiredOnes() {
        let response = resetsReply(tokens: [
            card(expiresAt: Int64(now.timeIntervalSince1970) + 3600),
            card(),  // no validity: counts as valid
            card(expiresAt: Int64(now.timeIntervalSince1970) - 10),
            card(expiresAt: Int64(now.timeIntervalSince1970), nanos: 500_000_000),
        ])

        XCTAssertEqual(GrokUsageClient.validResetCards(response, now: now), 3)
    }

    func testZeroValidCardsReadAsNoAnswer() {
        let expired = resetsReply(tokens: [card(expiresAt: Int64(now.timeIntervalSince1970) - 1)])
        XCTAssertNil(GrokUsageClient.validResetCards(expired, now: now))
        XCTAssertNil(GrokUsageClient.validResetCards(resetsReply(tokens: []), now: now))
    }

    func testUnknownFieldsAreSkipped() {
        var body = varint(1 << 3 | 0) + varint(7)  // an unknown varint field before the cards
        body += lengthDelimited(10, card(expiresAt: Int64(now.timeIntervalSince1970) + 60))
        let response = HTTPResponse(
            statusCode: 200, headers: [:], body: Data(frame(0, body) + trailer("grpc-status: 0\r\n")))
        XCTAssertEqual(GrokUsageClient.validResetCards(response, now: now), 1)
    }

    func testBadRepliesLeaveTheCountOut() {
        let future = Int64(now.timeIntervalSince1970) + 3600
        let data = frame(0, lengthDelimited(10, card(expiresAt: future)))
        let replies: [(String, HTTPResponse)] = [
            ("HTTP 500", HTTPResponse(statusCode: 500, headers: [:], body: Data(data + trailer("grpc-status: 0\r\n")))),
            ("no trailer", HTTPResponse(statusCode: 200, headers: [:], body: Data(data))),
            (
                "error status",
                HTTPResponse(statusCode: 200, headers: [:], body: Data(data + trailer("grpc-status: 2\r\n")))
            ),
            ("trailing bytes", HTTPResponse(statusCode: 200, headers: [:], body: Data(data + trailer("grpc-status: 0\r\n") + [0]))),
            ("truncated frame", HTTPResponse(statusCode: 200, headers: [:], body: Data([0, 0, 0, 0, 9, 1]))),
            ("malformed card", resetsReply(tokens: [lengthDelimited(30, varint(1 << 3 | 0) + varint(0))])),
            ("nanos out of range", resetsReply(tokens: [card(expiresAt: future, nanos: 1_000_000_000)])),
            ("garbage body", HTTPResponse(statusCode: 200, headers: [:], body: Data("not grpc".utf8))),
        ]
        for (name, response) in replies {
            XCTAssertNil(GrokUsageClient.validResetCards(response, now: now), name)
        }
    }

    // MARK: Provider

    func testValidCardsBecomeARateLimitResetsRowAndKeepTheQuota() async throws {
        let now = self.now
        let http = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.resetCardsURL {
                return resetsReply(tokens: [
                    card(expiresAt: Int64(now.timeIntervalSince1970) + 3600),
                    card(expiresAt: Int64(now.timeIntervalSince1970) + 86_400),
                ])
            }
            return grokOtherResponse(request)
        }
        let snapshot = await makeProvider(http: http).refresh()

        XCTAssertNil(snapshot.errorMessage)
        XCTAssertNotNil(snapshot.line(label: "Weekly limit"), "the quota row is still there")
        XCTAssertEqual(AgentsUsage.resetCards(in: snapshot.lines, now: now)?.count, 2)
        let reset = try XCTUnwrap(http.requests.first { $0.url == GrokUsageClient.resetCardsURL })
        XCTAssertEqual(reset.method, "POST")
        XCTAssertEqual(reset.timeout, 2)
        XCTAssertEqual(reset.url.host, "grok.com")
        XCTAssertEqual(reset.headers["Authorization"], "Bearer grok-token")
        XCTAssertEqual(reset.headers["Origin"], "https://grok.com")
        XCTAssertEqual(reset.body, Data([0, 0, 0, 0, 0]))
    }

    func testAFailedResetReadLeavesTheCountOutAndNeverHurtsTheQuota() async {
        let http = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.resetCardsURL { throw URLError(.timedOut) }
            return grokOtherResponse(request)
        }
        let snapshot = await makeProvider(http: http).refresh()

        XCTAssertNil(snapshot.errorMessage)
        XCTAssertNotNil(snapshot.line(label: "Weekly limit"))
        XCTAssertFalse(snapshot.lines.contains { $0.label == "Rate Limit Resets" })
    }

    func testAGarbageResetReplyLeavesTheCountOut() async {
        let http = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.resetCardsURL {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data("oops".utf8))
            }
            return grokOtherResponse(request)
        }
        let snapshot = await makeProvider(http: http).refresh()

        XCTAssertNil(snapshot.errorMessage)
        XCTAssertNotNil(snapshot.line(label: "Weekly limit"))
        XCTAssertFalse(snapshot.lines.contains { $0.label == "Rate Limit Resets" })
    }

    func testDetectingGrokAsksNothingOfTheNetwork() async {
        let http = RoutingHTTPClient { _ in HTTPResponse(statusCode: 500, headers: [:], body: Data()) }
        _ = await makeProvider(http: http).hasLocalCredentials()
        XCTAssertTrue(http.requests.isEmpty, "only a refresh, while Grok is on, may call grok.com")
    }

    // MARK: Helpers

    private func makeProvider(http: RoutingHTTPClient) -> GrokProvider {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("grok-resets-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let now = self.now
        return GrokProvider(
            authStore: GrokAuthStore(
                files: FakeFiles([GrokAuthStore.authPath: #"{"https://auth.x.ai::client":{"key":"grok-token"}}"#]),
                now: { now }),
            usageClient: GrokUsageClient(httpClient: http),
            logUsageScanner: GrokLogUsageScanner(homeDirectory: { directory }),
            now: { now },
            pricing: { .empty }
        )
    }

}

private func grokOtherResponse(_ request: HTTPRequest) -> HTTPResponse {
    if request.url == GrokUsageClient.creditsConfigURL {
        return HTTPResponse(statusCode: 200, headers: [:], body: GrokCreditsFixtures.responseBody())
    }
    if request.url == GrokUsageClient.settingsURL {
        return HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))
    }
    return HTTPResponse(statusCode: 404, headers: [:], body: Data())
}

private func resetsReply(
    tokens: [[UInt8]], status: String = "grpc-status: 0\r\n", statusCode: Int = 200
) -> HTTPResponse {
    let body = tokens.reduce(into: [UInt8]()) { $0 += lengthDelimited(10, $1) }
    return HTTPResponse(statusCode: statusCode, headers: [:], body: Data(frame(0, body) + trailer(status)))
}

/// One card message: field 30 carries its validity (seconds in field 1, nanos in field 2). No expiry
/// builds a card without a validity.
private func card(expiresAt seconds: Int64? = nil, nanos: UInt64 = 0) -> [UInt8] {
    guard let seconds else { return [] }
    var validity = varint(1 << 3 | 0) + varint(UInt64(seconds))
    if nanos > 0 { validity += varint(2 << 3 | 0) + varint(nanos) }
    return lengthDelimited(30, validity)
}

private func trailer(_ text: String) -> [UInt8] {
    frame(0x80, Array(text.utf8))
}

private func frame(_ flag: UInt8, _ payload: [UInt8]) -> [UInt8] {
    let length = UInt32(payload.count)
    return [
        flag, UInt8(length >> 24 & 0xff), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff),
        UInt8(length & 0xff),
    ] + payload
}

private func lengthDelimited(_ number: UInt32, _ payload: [UInt8]) -> [UInt8] {
    varint(UInt64(number) << 3 | 2) + varint(UInt64(payload.count)) + payload
}

private func varint(_ value: UInt64) -> [UInt8] {
    var bytes: [UInt8] = []
    var remaining = value
    repeat {
        var byte = UInt8(remaining & 0x7f)
        remaining >>= 7
        if remaining > 0 { byte |= 0x80 }
        bytes.append(byte)
    } while remaining > 0
    return bytes
}
