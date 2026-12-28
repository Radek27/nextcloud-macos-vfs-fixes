//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

///
/// The chunked upload identifier must change when the content changes, even if size and modification date stay
/// the same, so an interrupted upload is never resumed with different content.
///
@Suite("Chunked upload identity")
struct ChunkUploadIdentityTests {
    let workDirectory: URL
    let fileUrl: URL
    let content = Data((0 ..< 35).map { UInt8($0) })

    init() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChunkUploadIdentityTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        fileUrl = workDirectory.appendingPathComponent("file.bin")
        try content.write(to: fileUrl)
    }

    @Test("The content fingerprint changes with the content, not with the file's dates")
    func fingerprintFollowsContent() throws {
        let first = try #require(contentFingerprint(ofFileAt: fileUrl.path))
        #expect(first.count == 32)

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: fileUrl.path)
        #expect(contentFingerprint(ofFileAt: fileUrl.path) == first)

        var changed = content
        changed[17] ^= 0xFF
        try changed.write(to: fileUrl)
        #expect(contentFingerprint(ofFileAt: fileUrl.path) != first)
    }

    @Test("A file larger than one read block gets a fingerprint")
    func fingerprintOfLargeFile() throws {
        let largeUrl = workDirectory.appendingPathComponent("large.bin")
        try Data(repeating: 7, count: 9 * 1024 * 1024).write(to: largeUrl)
        #expect(contentFingerprint(ofFileAt: largeUrl.path) != nil)
    }

    @Test("An unreadable file has no fingerprint")
    func fingerprintOfMissingFile() {
        #expect(contentFingerprint(ofFileAt: workDirectory.appendingPathComponent("missing").path) == nil)
    }

    @Test("Same size and date but other content gives another upload identifier")
    func identifierIncludesFingerprint() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let first = chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 35, modificationDate: date, contentFingerprint: "aa")
        let second = chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 35, modificationDate: date, contentFingerprint: "bb")
        #expect(first != second)
        #expect(first.hasPrefix(chunkUploadIdentifierPrefix(forItemWithIdentifier: "item")))
        #expect(first == chunkUploadIdentifier(forItemWithIdentifier: "item", fileSize: 35, modificationDate: date, contentFingerprint: "aa"))
    }

    @Test("A file deep inside a bundle gets an identifier short enough to be a folder name")
    func longItemIdentifierFitsInAFolderName() throws {
        let identifier = "__fp/fs/docID(4778077)/Journey to Bo\u{0308}hmerwald/Original Media/"
            + "Buster Keaton - Our Hospitality 1923 (Full Movie).mp4"
        let id = chunkUploadIdentifier(
            forItemWithIdentifier: identifier, fileSize: 746_980_984, modificationDate: Date(),
            contentFingerprint: String(repeating: "f", count: 32)
        )
        #expect(id.utf8.count <= 200)
        let prefix = chunkUploadIdentifierPrefix(forItemWithIdentifier: identifier)
        #expect(id.hasPrefix(prefix))
        #expect(prefix == chunkUploadIdentifierPrefix(forItemWithIdentifier: identifier), "Stable, so a stopped upload resumes")
        #expect(prefix != chunkUploadIdentifierPrefix(forItemWithIdentifier: identifier + "x"))
        #expect(!chunkUploadIdentifierPrefix(forItemWithIdentifier: identifier + "/more").hasPrefix(prefix))

        let ordinary = "00819837ocxsqlzozdwk"
        #expect(chunkUploadIdentifierPrefix(forItemWithIdentifier: ordinary) == Data(ordinary.utf8).map { String(format: "%02x", $0) }.joined() + "_", "Ordinary ids keep their old form")
    }
}
