// The ring key's storage rules, against a stand-in Keychain. Never the real one: on the Mac the
// same service name holds the real ring key, and losing that key means a factory reset.
import Security
import XCTest
@testable import OuraKit

/// A Keychain in a dictionary (one value per account), which can be told to refuse writes.
private final class FakeKeychain {
    var items: [String: Data] = [:]
    var refuseWrites = false
    var refuseReads = false
    var protected = true

    private func account(_ q: CFDictionary) -> String { (q as NSDictionary)[kSecAttrAccount as String] as? String ?? "" }

    var calls: KeychainCalls {
        KeychainCalls(
            copy: { [self] q, out in
                if refuseReads { return errSecInteractionNotAllowed }
                guard let v = items[account(q)] else { return errSecItemNotFound }
                out?.pointee = v as CFData
                return errSecSuccess
            },
            update: { [self] q, attrs in
                guard items[account(q)] != nil else { return errSecItemNotFound }
                if refuseWrites { return errSecInteractionNotAllowed }
                protected = protected && (attrs as NSDictionary)[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
                items[account(q)] = (attrs as NSDictionary)[kSecValueData as String] as? Data
                return errSecSuccess
            },
            add: { [self] q in
                if refuseWrites { return errSecInteractionNotAllowed }
                guard items[account(q)] == nil else { return errSecDuplicateItem }
                protected = protected && (q as NSDictionary)[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
                items[account(q)] = (q as NSDictionary)[kSecValueData as String] as? Data
                return errSecSuccess
            },
            delete: { [self] q in
                if refuseWrites { return errSecInteractionNotAllowed }
                guard let service = (q as NSDictionary)[kSecAttrService as String] as? String, service == KeyStore.service,
                      !account(q).isEmpty else { return errSecParam }
                return items.removeValue(forKey: account(q)) == nil ? errSecItemNotFound : errSecSuccess
            })
    }
}

final class KeyStoreTests: XCTestCase {
    private var fake: FakeKeychain!
    private func key(_ b: UInt8) -> [UInt8] { [UInt8](repeating: b, count: 16) }

    override func setUp() {
        fake = FakeKeychain()
        KeyStore.keychain = fake.calls
    }
    // Left pointing at a refusing stand-in, so nothing that runs later can reach a real Keychain.
    override func tearDown() {
        fake.items = [:]
        fake.refuseWrites = true
    }

    func testErasureOnlyRemovesRingAccountsAndCanBeRetried() throws {
        fake.items["unrelated"] = Data([1])
        for i in UInt8(1)...4 { try KeyStore.replace(with: key(i)) }
        fake.refuseWrites = true
        XCTAssertThrowsError(try KeyStore.eraseRingKeys())
        XCTAssertEqual(KeyStore.load(), key(4))
        fake.refuseWrites = false
        try KeyStore.eraseRingKeys()
        try KeyStore.eraseRingKeys()
        XCTAssertNil(KeyStore.load())
        XCTAssertTrue(KeyStore.previous().isEmpty)
        XCTAssertEqual(fake.items, ["unrelated": Data([1])])
    }

    func testSaveAndLoad() throws {
        XCTAssertNil(KeyStore.load())
        try KeyStore.save(key(1))
        XCTAssertEqual(KeyStore.load(), key(1))
        try KeyStore.save(key(2))
        XCTAssertEqual(KeyStore.load(), key(2), "a second save changes the one item in place")
        XCTAssertEqual(fake.items.count, 1)
        XCTAssertThrowsError(try KeyStore.save([1, 2, 3]), "a key is 16 bytes")
        XCTAssertEqual(KeyStore.load(), key(2))
    }

    func testKeychainLockedOrCorruptIsNotAnEmptyKeychain() throws {
        XCTAssertNil(try KeyStore.loadIfPresent())
        try KeyStore.save(key(1))
        fake.refuseReads = true
        XCTAssertThrowsError(try KeyStore.loadIfPresent())
        XCTAssertThrowsError(try KeyStore.replace(with: key(2)))
        XCTAssertThrowsError(try KeyStore.create())
        fake.refuseReads = false
        XCTAssertEqual(try KeyStore.loadIfPresent(), key(1))
        try KeyStore.replace(with: key(3))
        XCTAssertTrue(fake.protected)
        fake.items[KeyStore.account] = Data([1])
        XCTAssertThrowsError(try KeyStore.loadIfPresent())
        XCTAssertThrowsError(try KeyStore.replace(with: key(2)))
    }

    func testAFailedSaveKeepsTheOldKey() throws {
        try KeyStore.save(key(1))
        fake.refuseWrites = true
        XCTAssertThrowsError(try KeyStore.save(key(2)))
        XCTAssertThrowsError(try KeyStore.replace(with: key(3)))
        XCTAssertEqual(KeyStore.load(), key(1), "the key is never removed before its replacement is in")
        XCTAssertEqual(KeyStore.previous(), [])
    }

    func testReplaceSetsTheOldKeysAside() throws {
        try KeyStore.save(key(1))
        try KeyStore.replace(with: key(2))
        XCTAssertEqual(KeyStore.load(), key(2))
        XCTAssertEqual(KeyStore.previous(), [key(1)])
        // Two wrong codes in a row still leave the first key here.
        try KeyStore.replace(with: key(3))
        try KeyStore.replace(with: key(4))
        XCTAssertEqual(KeyStore.previous(), [key(3), key(2), key(1)])
        try KeyStore.replace(with: key(5))
        XCTAssertEqual(KeyStore.previous(), [key(4), key(3), key(2)], "the last three are kept")
        XCTAssertEqual(KeyStore.load(), key(5))
    }

    func testReplacingWithTheSameKeyChangesNothing() throws {
        try KeyStore.save(key(1))
        try KeyStore.replace(with: key(2))
        try KeyStore.replace(with: key(2))
        XCTAssertEqual(KeyStore.previous(), [key(1)])
        // Going back to a key that was set aside doesn't leave it in both places.
        try KeyStore.replace(with: key(1))
        XCTAssertEqual(KeyStore.load(), key(1))
        XCTAssertEqual(KeyStore.previous().first, key(2))
        XCTAssertFalse(KeyStore.previous().dropFirst().contains(key(2)))
    }

    /// Ring, Advanced, Earlier keys: going back to the oldest key set aside loses none of the four.
    func testGoingBackToTheOldestKeyLosesNone() throws {
        try KeyStore.save(key(1))
        for b: UInt8 in 2...4 { try KeyStore.replace(with: key(b)) }
        XCTAssertEqual(KeyStore.previous(), [key(3), key(2), key(1)])
        try KeyStore.replace(with: key(1))
        XCTAssertEqual(KeyStore.load(), key(1))
        XCTAssertEqual(KeyStore.previous(), [key(4), key(3), key(2)], "the key it left is first, the one in use is not repeated")
    }

    #if os(macOS)
    func testAKeyFileNeverThrowsAwayTheKeyThatWasHere() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try KeyStore.save(key(1)) // the key this phone made for the ring

        let bad = dir.appendingPathComponent("bad.key")
        try "not a key".write(to: bad, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try KeyStore.importFile(at: bad))
        XCTAssertEqual(KeyStore.load(), key(1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bad.path), "a file that wasn't taken in is left alone")

        let good = dir.appendingPathComponent("ring.key")
        try (hex(key(7)) + "\n").write(to: good, atomically: true, encoding: .utf8)
        XCTAssertEqual(try KeyStore.importFile(at: good), fingerprint(key(7)))
        XCTAssertEqual(KeyStore.load(), key(7))
        XCTAssertEqual(KeyStore.previous(), [key(1)], "the phone's own key is set aside, not overwritten")
        XCTAssertFalse(FileManager.default.fileExists(atPath: good.path), "the key file is deleted once stored")
    }

    #endif
    func testCreateMakesAKeyAndKeepsIt() throws {
        let made = try KeyStore.create()
        XCTAssertEqual(made.count, 16)
        XCTAssertEqual(KeyStore.load(), made)
        XCTAssertNotEqual(try KeyStore.create(), made)
        XCTAssertEqual(KeyStore.previous(), [made])
    }
}
