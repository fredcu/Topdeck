// SPDX-License-Identifier: MIT
// Adapted from OpenUsage (https://github.com/robinebers/openusage) at 4ce7887.
// Copyright (c) Robin Ebers and contributors. MIT License; see THIRD_PARTY_NOTICES.md.
// swift-format-ignore-file

import Foundation

struct GrokRefreshResponse: Decodable, Hashable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var idToken: String?
    var expiresIn: Double?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
        case expiresIn = "expires_in"
    }
}

enum GrokUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return "Grok billing request failed. Check your connection."
        case .invalidResponse:
            return "Grok billing response changed."
        case .requestFailed(let statusCode):
            return "Grok billing request failed (HTTP \(statusCode)). Try again later."
        }
    }
}

struct GrokUsageClient: Sendable {
    static let settingsURL = URL(string: "https://cli-chat-proxy.grok.com/v1/settings")!
    static let refreshURL = URL(string: "https://auth.x.ai/oauth2/token")!
    static let tokenAuthHeader = "xai-grok-cli"

    /// The weekly shared-pool data: the same billing endpoint with `?format=credits`, which returns
    /// the `GetGrokCreditsConfig` message as JSON. This is exactly what the Grok CLI itself calls
    /// (its `billing.rs` appends `/billing?format=credits` to the same proxy base URL), so it shares
    /// the CLI's stability guarantees, auth headers, and token-refresh path.
    static let creditsConfigURL = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!

    /// The valid rate-limit reset cards: a gRPC-Web call to grok.com, the same one Forge makes
    /// (`UsageGrokQuotaClient` in `UsageQuotaClients.swift`). Only ever asked while Grok is on.
    static let resetCardsURL = URL(string: "https://grok.com/prod_mc_billing.ConsumerUiSvc/GetRemainingResets")!
    /// The longest the reset-card read may take; it never holds up the quota rows.
    static let resetCardsTimeout: TimeInterval = 2

    var httpClient: HTTPClient

    init(httpClient: HTTPClient = URLSessionHTTPClient()) {
        self.httpClient = httpClient
    }

    func refreshToken(_ refreshToken: String, clientID: String) async throws -> HTTPResponse {
        let body =
            "grant_type=refresh_token" +
            "&client_id=\(clientID.urlFormEncoded)" +
            "&refresh_token=\(refreshToken.urlFormEncoded)"

        return try await httpClient.send(HTTPRequest(
            method: "POST",
            url: Self.refreshURL,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data(body.utf8),
            timeout: 15
        ))
    }

    func fetchCreditsConfig(accessToken: String) async throws -> HTTPResponse {
        try await httpClient.send(HTTPRequest(
            method: "GET",
            url: Self.creditsConfigURL,
            headers: authHeaders(accessToken: accessToken),
            timeout: 10
        ))
    }

    func fetchSettings(accessToken: String) async throws -> HTTPResponse {
        try await httpClient.send(HTTPRequest(
            method: "GET",
            url: Self.settingsURL,
            headers: authHeaders(accessToken: accessToken),
            timeout: 10
        ))
    }

    func decodeRefreshResponse(_ response: HTTPResponse) -> GrokRefreshResponse? {
        try? JSONDecoder().decode(GrokRefreshResponse.self, from: response.body)
    }

    /// Asks grok.com how many valid rate-limit reset cards the account has, with the Grok sign-in as
    /// a gRPC-Web frame. The token goes only to grok.com; the caller treats any failure as no count.
    func fetchRemainingResets(accessToken: String) async throws -> HTTPResponse {
        try await httpClient.send(HTTPRequest(
            method: "POST",
            url: Self.resetCardsURL,
            headers: [
                "Authorization": "Bearer \(accessToken.trimmingCharacters(in: .whitespacesAndNewlines))",
                "Accept": "application/grpc-web+proto",
                "Content-Type": "application/grpc-web+proto",
                "X-Grpc-Web": "1",
                "Origin": "https://grok.com",
                "User-Agent": "Topdeck"
            ],
            body: Data([0, 0, 0, 0, 0]),
            timeout: Self.resetCardsTimeout
        ))
    }

    /// The number of valid reset cards in a `GetRemainingResets` reply, or nil when the reply is not
    /// one: not 2xx, not a clean gRPC-Web data frame followed by a `grpc-status: 0` trailer, or a
    /// malformed message. A card counts while its validity deadline is still ahead of `now`; a card
    /// with no validity counts as valid. Zero valid cards read as nil, the same as no answer.
    ///
    /// Ported from Forge's `UsageGrokQuotaClient.validResetCards` (UsageQuotaClients.swift), which
    /// landed in commits 729188d8 and 74d1fda8.
    static func validResetCards(_ response: HTTPResponse, now: Date) -> Int? {
        guard (200..<300).contains(response.statusCode),
              let body = grpcWebDataFrame(response.body),
              let tokens = lengthDelimitedFields(10, in: body),
              !tokens.isEmpty
        else { return nil }

        var count = 0
        for token in tokens {
            guard let validityFields = lengthDelimitedFields(30, in: token) else { return nil }
            guard let validity = validityFields.first else {
                count += 1
                continue
            }
            guard let rawSeconds = AntigravityProtoDecoder.varintField(1, in: validity),
                  let seconds = Int64(exactly: rawSeconds), seconds > 0
            else { return nil }

            let rawNanos = AntigravityProtoDecoder.varintField(2, in: validity) ?? 0
            guard rawNanos < 1_000_000_000 else { return nil }
            let expiry = Date(timeIntervalSince1970: TimeInterval(seconds) + Double(rawNanos) / 1_000_000_000)
            if expiry > now { count += 1 }
        }
        return count > 0 ? count : nil
    }

    /// The data frame of a gRPC-Web reply: one unflagged frame followed by the trailer frame, ending
    /// the body, whose `grpc-status` is 0. Nil for anything else.
    private static func grpcWebDataFrame(_ data: Data) -> [UInt8]? {
        let bytes = [UInt8](data)
        guard let first = frame(bytes, at: 0), first.flag == 0,
              let trailer = frame(bytes, at: first.nextOffset), trailer.flag == 0x80,
              trailer.nextOffset == bytes.count,
              let text = String(bytes: trailer.payload, encoding: .utf8),
              text.split(whereSeparator: \.isNewline).contains(where: {
                  $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "grpc-status: 0"
              })
        else { return nil }
        return first.payload
    }

    private static func frame(_ bytes: [UInt8], at offset: Int) -> (flag: UInt8, payload: [UInt8], nextOffset: Int)? {
        guard offset >= 0, bytes.count - offset >= 5 else { return nil }
        let flag = bytes[offset]
        let length = (UInt32(bytes[offset + 1]) << 24) | (UInt32(bytes[offset + 2]) << 16) |
            (UInt32(bytes[offset + 3]) << 8) | UInt32(bytes[offset + 4])
        guard let count = Int(exactly: length), count <= bytes.count - offset - 5 else { return nil }
        let start = offset + 5
        return (flag, Array(bytes[start..<(start + count)]), start + count)
    }

    /// The length-delimited fields numbered `requested`, in order; nil when the message doesn't
    /// decode. Other fields are skipped by wire type.
    private static func lengthDelimitedFields(_ requested: UInt32, in bytes: [UInt8]) -> [[UInt8]]? {
        var values: [[UInt8]] = []
        var offset = 0
        while offset < bytes.count {
            guard let tag = AntigravityProtoDecoder.decodeVarint(bytes, at: offset),
                  let number = UInt32(exactly: tag.value >> 3), number > 0, number <= 0x1fff_ffff
            else { return nil }
            let wire = tag.value & 0x7
            switch wire {
            case 0:
                guard number != requested,
                      let value = AntigravityProtoDecoder.decodeVarint(bytes, at: tag.nextOffset)
                else { return nil }
                offset = value.nextOffset
            case 1, 5:
                let width = wire == 1 ? 8 : 4
                guard number != requested, bytes.count - tag.nextOffset >= width else { return nil }
                offset = tag.nextOffset + width
            case 2:
                guard let length = AntigravityProtoDecoder.decodeVarint(bytes, at: tag.nextOffset),
                      let count = Int(exactly: length.value), count <= bytes.count - length.nextOffset
                else { return nil }
                let end = length.nextOffset + count
                if number == requested { values.append(Array(bytes[length.nextOffset..<end])) }
                offset = end
            default:
                return nil
            }
        }
        return values
    }

    private func authHeaders(accessToken: String) -> [String: String] {
        [
            "Authorization": "Bearer \(accessToken.trimmingCharacters(in: .whitespacesAndNewlines))",
            "X-XAI-Token-Auth": Self.tokenAuthHeader,
            "Accept": "application/json",
            "User-Agent": "Topdeck"
        ]
    }
}

