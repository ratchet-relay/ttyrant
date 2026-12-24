import CryptoKit
import Foundation

/// What ties a sign-in's answer to the app that began it.
struct OneTimeCode: Sendable {
    /// Sent along and expected back: an answer without it is not to this sign-in.
    let state = Self.random()
    /// Told only when the code is turned in, so a stolen code is of no use (PKCE, RFC 7636).
    let verifier = Self.random()

    var challenge: String { Self.challenge(for: verifier) }

    static func challenge(for verifier: String) -> String {
        text(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// 32 random bytes, as 43 characters. The generator is the system's, made for secrets.
    private static func random() -> String {
        var generator = SystemRandomNumberGenerator()
        return text(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private static func text(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
