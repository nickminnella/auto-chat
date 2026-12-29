import XCTest
@testable import Core

final class BackupsTests: XCTestCase {
    private var root: URL!
    private var inbox: URL { root.appendingPathComponent("inbox") }
    private var vault: URL { root.appendingPathComponent("vault") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func hand(_ text: String) throws {
        try Data(text.utf8).write(to: inbox.appendingPathComponent("key"))
    }

    private func kept() throws -> String {
        try String(contentsOf: vault.appendingPathComponent("key"), encoding: .utf8)
    }

    func testMovesTheSecretIntoAFolderBackupsSkip() throws {
        try hand("one")
        try Backups.keepOut("key", from: inbox, in: vault)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("key").path))
        XCTAssertEqual(try kept(), "one")
        let values = try URL(fileURLWithPath: vault.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testKeepsItWhenNothingNewArrivesAndReplacesItWhenSomethingDoes() throws {
        try hand("one")
        try Backups.keepOut("key", from: inbox, in: vault)
        try Backups.keepOut("key", from: inbox, in: vault)
        XCTAssertEqual(try kept(), "one")
        try hand("two")
        try Backups.keepOut("key", from: inbox, in: vault)
        XCTAssertEqual(try kept(), "two")
    }
}
