// Offline phone move. The new phone holds a temporary private key while the sheet
// is open. Its first code contains only the public half. The old phone seals its
// ring credential for that exact session using the OS implementation of HPKE.
// The user verifies the recipient in person and confirms on both phones.
import CryptoKit
import Foundation

public enum PhoneTransfer {
    private static let requestPrefix = "Ring.Request.1."
    private static let responsePrefix = "Ring.Response.1."
    private static let info = Data("Ring phone transfer 1".utf8)
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    private static let invalid = OuraError("This code doesn't match this transfer. Keep both phones together and start again.")

    private static func parse(_ text: String, prefix: String, bytes: Int) throws -> Data {
        guard text.utf8.count <= 128, text.hasPrefix(prefix),
              let data = Data(base64Encoded: String(text.dropFirst(prefix.count))),
              data.count == bytes else { throw invalid }
        return data
    }

    public struct Receiver {
        private let key = Curve25519.KeyAgreement.PrivateKey()
        private let started = ContinuousClock.now
        public init() {}

        public var request: String { requestPrefix + key.publicKey.rawRepresentation.base64EncodedString() }

        public func open(_ response: String) throws -> [UInt8] {
            guard started.duration(to: .now) < .seconds(300) else { throw invalid }
            // Encapsulated public key, 16-byte credential and authentication tag.
            let data = try parse(response, prefix: responsePrefix, bytes: 64)
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                               encapsulatedKey: Data(data.prefix(32)))
            let credential = try recipient.open(data.dropFirst(32))
            guard credential.count == 16 else { throw invalid }
            return Array(credential)
        }
    }

    /// A short public identifier for the two screens to display side by side.
    public static func recipientLabel(_ request: String) throws -> String {
        let data = try parse(request, prefix: requestPrefix, bytes: 32)
        return SHA256.hash(data: data).prefix(4).map { String(format: "%02X", $0) }.joined()
    }

    public static func response(to request: String, key: [UInt8]) throws -> String {
        guard key.count == 16 else { throw invalid }
        let data = try parse(request, prefix: requestPrefix, bytes: 32)
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: suite, info: info)
        let sealed = try sender.seal(Data(key))
        return responsePrefix + (sender.encapsulatedKey + sealed).base64EncodedString()
    }
}
