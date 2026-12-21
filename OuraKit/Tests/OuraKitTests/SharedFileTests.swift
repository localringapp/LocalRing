// Files put into the shared folder: always a whole file there, the old one or the new one.
import XCTest
@testable import OuraKit

final class SharedFileTests: XCTestCase {
    private var dir: URL!, folder: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        folder = dir.appendingPathComponent("Ring Data")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: dir) }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    func testPutsANewFileAndLeavesTheSource() throws {
        let source = try file("new.txt", "first")
        let dest = folder.appendingPathComponent("diagnostics.txt")
        try SharedFile.put(source, at: dest)
        XCTAssertEqual(try text(dest), "first")
        XCTAssertEqual(try text(source), "first", "the caller's file is copied, not taken")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["diagnostics.txt"], "nothing else is left in the folder")
    }

    func testReplacesTheOldFile() throws {
        let dest = folder.appendingPathComponent("diagnostics.txt")
        try SharedFile.put(try file("a.txt", "first"), at: dest)
        try SharedFile.put(try file("b.txt", "second, and longer"), at: dest)
        XCTAssertEqual(try text(dest), "second, and longer")
        try SharedFile.put(try file("c.txt", "3"), at: dest)
        XCTAssertEqual(try text(dest), "3")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["diagnostics.txt"])
    }

    func testAFailedCopyLeavesTheOldFileThere() throws {
        // The old way deleted the file in the folder first, so a copy that then failed left nothing.
        let dest = folder.appendingPathComponent("activity.db")
        try SharedFile.put(try file("a.db", "the old one"), at: dest)
        let missing = dir.appendingPathComponent("never-written.db")
        XCTAssertThrowsError(try SharedFile.put(missing, at: dest))
        XCTAssertEqual(try text(dest), "the old one")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["activity.db"])
    }

    func testALeftoverFromACutOffPassIsNoObstacle() throws {
        let dest = folder.appendingPathComponent("activity.db")
        try "half".write(to: folder.appendingPathComponent(".incoming-activity.db"), atomically: true, encoding: .utf8)
        try SharedFile.put(try file("a.db", "whole"), at: dest)
        XCTAssertEqual(try text(dest), "whole")
    }
}
