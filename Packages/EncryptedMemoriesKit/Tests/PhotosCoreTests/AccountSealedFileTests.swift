import Foundation
import Testing

@testable import PhotosCore

@Suite struct AccountSealedFileTests {
    @Test func aWrittenFileReadsBackAndHoldsNoClearText() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = AccountSealedFile(directory: directory, name: "seen.sealed", accountUID: "a", keyPassword: "secret")
        let secret = Data("volume-123 node-456".utf8)

        #expect(file.write(secret))

        #expect(file.read() == .found(secret))
        let raw = try Data(contentsOf: directory.appendingPathComponent("seen.sealed"))
        #expect(raw.range(of: Data("node-456".utf8)) == nil)
        #expect(raw.range(of: Data("secret".utf8)) == nil)
    }

    @Test func anotherAccountPasswordOrFileNameCannotOpenIt() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = AccountSealedFile(directory: directory, name: "seen.sealed", accountUID: "a", keyPassword: "secret")
        #expect(file.write(Data("x".utf8)))

        let otherAccount = AccountSealedFile(
            directory: directory, name: "seen.sealed", accountUID: "b", keyPassword: "secret")
        let otherPassword = AccountSealedFile(
            directory: directory, name: "seen.sealed", accountUID: "a", keyPassword: "other")
        #expect(otherAccount.read() == .unknown)
        #expect(otherPassword.read() == .unknown)
        // A copy under another name keeps the bytes but not the authenticated purpose.
        try FileManager.default.copyItem(
            at: directory.appendingPathComponent("seen.sealed"), to: directory.appendingPathComponent("moved.sealed"))
        let moved = AccountSealedFile(
            directory: directory, name: "moved.sealed", accountUID: "a", keyPassword: "secret")
        #expect(moved.read() == .unknown)
    }

    @Test func aWriteAfterThePurgeRemovedTheAccountDirectoryWritesNothing() throws {
        let directory = try makeDirectory()
        let file = AccountSealedFile(directory: directory, name: "seen.sealed", accountUID: "a", keyPassword: "secret")
        #expect(file.write(Data("x".utf8)))
        try FileManager.default.removeItem(at: directory)

        #expect(!file.write(Data("y".utf8)))

        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(file.read() == .absent)
    }

    /// A read error is unknown, never a missing file: a caller must not write over a file it could not read.
    @Test func aFileThatCannotBeReadIsUnknownAndOnlyAMissingFileIsAbsent() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = AccountSealedFile(directory: directory, name: "seen.sealed", accountUID: "a", keyPassword: "secret")
        #expect(file.read() == .absent)
        #expect(file.write(Data("x".utf8)))
        let url = directory.appendingPathComponent("seen.sealed")

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }

        #expect(file.read() == .unknown)
    }

    @Test func aDamagedFileIsUnknown() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = AccountSealedFile(directory: directory, name: "seen.sealed", accountUID: "a", keyPassword: "secret")
        try Data("damaged".utf8).write(to: directory.appendingPathComponent("seen.sealed"))

        #expect(file.read() == .unknown)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
