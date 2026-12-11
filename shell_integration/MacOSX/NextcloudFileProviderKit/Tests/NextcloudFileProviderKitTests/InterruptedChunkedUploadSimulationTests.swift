//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import RealmSwift
import TestInterface
import XCTest

///
/// A server that keeps chunk folders between upload attempts and assembles them on MOVE, like Nextcloud's
/// chunking: chunks are joined in numeric order, and the result must have the announced `OC-Total-Length`.
///
/// It also has a clock and models what the live tests showed (knowledge/problems.md P23): when a chunk PUT is cut
/// off, the server's side of that request lives on until it times out, and then deletes the chunk file at that
/// path, even a good copy uploaded in the meantime. A timed-out request fires at the start of the next request.
///
private final class SimulatedChunkServer: ChunkUploadTransport, @unchecked Sendable {
    private(set) var chunkFolders: [String: [String: Data]] = [:]
    private(set) var files: [String: Data] = [:]
    private(set) var putNames: [String] = []
    private(set) var listCount = 0
    private(set) var deletedFolders: [String] = []

    /// Seconds since the start of the test. Each chunk PUT takes `putDuration`.
    var clock: TimeInterval = 0
    let putDuration: TimeInterval = 5
    /// How long the server keeps a cut-off PUT alive (the proxy's body timeout).
    var deadRequestTimeout: TimeInterval = 60

    /// After this many successful chunk PUTs the network "drops" (error -1005). `nil`: never.
    var successfulPutsBeforeNetworkLoss: Int?

    private var deadRequests: [(folder: String, name: String, deadline: TimeInterval)] = []

    private func endTimedOutRequests() {
        deadRequests.removeAll { request in
            guard clock >= request.deadline else {
                return false
            }
            chunkFolders[request.folder]?[request.name] = nil
            return true
        }
    }

    func ensureChunkFolder(
        at url: String, startFresh: Bool, options _: NKRequestOptions
    ) async -> (created: Bool, error: NKError) {
        endTimedOutRequests()
        if startFresh, chunkFolders[url] != nil {
            chunkFolders[url] = nil
            deletedFolders.append(url)
        }
        if chunkFolders[url] != nil {
            return (false, .success)
        }
        chunkFolders[url] = [:]
        return (true, .success)
    }

    func uploadChunk(
        from localPath: String,
        to url: String,
        options _: NKRequestOptions,
        requestHandler _: @escaping (UploadRequest) -> Void,
        taskHandler _: @escaping (URLSessionTask) -> Void,
        progressHandler _: @escaping (Int64) -> Void
    ) async -> NKError {
        endTimedOutRequests()
        let separator = url.lastIndex(of: "/")!
        let folder = String(url[..<separator])
        let name = String(url[url.index(after: separator)...])

        if let limit = successfulPutsBeforeNetworkLoss, putNames.count >= limit {
            clock += 1
            deadRequests.append((folder, name, clock + deadRequestTimeout))
            return NKError(errorCode: -1005, errorDescription: "The network connection was lost.")
        }
        guard chunkFolders[folder] != nil else {
            return NKError(errorCode: 404, errorDescription: "Chunk folder missing")
        }
        chunkFolders[folder]?[name] = try? Data(contentsOf: URL(fileURLWithPath: localPath))
        putNames.append(name)
        clock += putDuration
        return .success
    }

    func assembleChunks(
        from sourceUrl: String, to destinationUrl: String, fileSize _: Int64, options: NKRequestOptions
    ) async -> (file: NKFile?, error: NKError) {
        endTimedOutRequests()
        let folder = String(sourceUrl.dropLast("/.file".count))
        guard let chunks = chunkFolders[folder] else {
            return (nil, NKError(errorCode: 404, errorDescription: "Chunk folder missing"))
        }

        let assembled = chunks.keys
            .sorted { Int($0)! < Int($1)! }
            .reduce(into: Data()) { $0.append(chunks[$1]!) }

        let expected = options.customHeader?["OC-Total-Length"] ?? ""
        guard String(assembled.count) == expected else {
            return (nil, NKError(
                errorCode: 400,
                errorDescription: "Chunks on server do not sum up to \(expected) but to \(assembled.count) bytes"
            ))
        }

        files[destinationUrl] = assembled
        chunkFolders[folder] = nil
        return (NKFile(etag: UUID().uuidString, ocId: "ocid", size: Int64(assembled.count)), .success)
    }

    func readFile(at _: String, options _: NKRequestOptions) async -> (file: NKFile?, error: NKError) {
        (nil, NKError(errorCode: 404, errorDescription: "Not found"))
    }

    func listChunks(in folderUrl: String, options _: NKRequestOptions) async -> [String: Int64]? {
        endTimedOutRequests()
        listCount += 1
        return chunkFolders[folderUrl]?.mapValues { Int64($0.count) }
    }

    func resetPutLog() {
        putNames = []
    }
}

///
/// Simulates an upload that is interrupted, the Mac restarting, and the file being edited (or not) before the
/// upload is tried again. Runs the real upload code (`upload(...)`, the database bookkeeping, the startup cleanup
/// and the streaming chunked upload) against ``SimulatedChunkServer``.
///
final class InterruptedChunkedUploadSimulationTests: NextcloudFileProviderKitTestCase {
    static let account = Account(user: "user", id: "id", serverUrl: "https://cloud.example.com", password: "pw")
    let chunkSize = 10
    let itemIdentifier = "simulated-item"
    let logger = FileProviderLogger(category: "InterruptedChunkedUploadSimulationTests", log: FileProviderLogMock())

    private var dbManager: FilesDatabaseManager!
    private var remoteInterface: MockRemoteInterface!
    private var server: SimulatedChunkServer!
    /// The extension's in-memory record of cut-off chunks; replaced to simulate an extension restart.
    private var registry = InterruptedChunkRegistry()
    private var fileUrl: URL!
    private var remotePath: String!

    override func setUp() {
        super.setUp()
        dbManager = FilesDatabaseManager(
            account: Self.account,
            databaseDirectory: makeDatabaseDirectory(),
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(name),
            log: FileProviderLogMock()
        )
        server = SimulatedChunkServer()
        remoteInterface = MockRemoteInterface(account: Self.account, rootItem: MockRemoteItem.rootItem(account: Self.account))
        fileUrl = FileManager.default.temporaryDirectory.appendingPathComponent("simulated-\(UUID().uuidString).bin")
        remotePath = Self.account.davFilesUrl + "/big.bin"

        let server = server!
        let logger = logger
        registry = InterruptedChunkRegistry()
        remoteInterface.chunkedUploadOverride = { [unowned self] localPath, remotePath, uploadId, chunkSize, remaining, chunksDirectory, started, completed in
            await streamChunkedUpload(
                localPath: localPath,
                chunkFolderUrl: "https://cloud.example.com/remote.php/dav/uploads/user/" + uploadId,
                destinationUrl: remotePath,
                chunkSize: chunkSize,
                remainingChunks: remaining.toNcKitChunks(),
                chunksDirectory: chunksDirectory,
                creationDate: nil,
                modificationDate: nil,
                options: NKRequestOptions(),
                transport: server,
                logger: logger,
                chunkUploadStartHandler: { chunks in
                    started(RemoteFileChunk.fromNcKitChunks(chunks, remoteChunkStoreFolderName: uploadId))
                },
                chunkUploadCompleteHandler: { chunk in
                    completed(RemoteFileChunk(ncKitChunk: chunk, remoteChunkStoreFolderName: uploadId))
                },
                interruptedChunks: self.registry,
                quietPeriod: 90,
                now: { Date(timeIntervalSince1970: server.clock) },
                wait: { server.clock += $0 }
            )
        }

        // The item being uploaded, as the File Provider extension records it.
        var metadata = SendableItemMetadata(ocId: itemIdentifier, fileName: "big.bin", account: Self.account)
        metadata.status = Status.uploading.rawValue
        dbManager.addItemMetadata(metadata)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileUrl)
        super.tearDown()
    }

    private func bytes(_ count: Int, startingAt first: UInt8) -> Data {
        Data((0 ..< count).map { first &+ UInt8(truncatingIfNeeded: $0) })
    }

    private func writeFile(_ data: Data, modificationDate: Date) throws {
        try data.write(to: fileUrl)
        try FileManager.default.setAttributes([.modificationDate: modificationDate], ofItemAtPath: fileUrl.path)
    }

    private func uploadFile(modificationDate: Date) async -> NKError {
        await NextcloudFileProviderKit.upload(
            fileLocatedAt: fileUrl.path,
            toRemotePath: remotePath,
            usingRemoteInterface: remoteInterface,
            withAccount: Self.account,
            inChunksSized: chunkSize,
            forItemWithIdentifier: itemIdentifier,
            dbManager: dbManager,
            modificationDate: modificationDate,
            log: FileProviderLogMock()
        ).remoteError
    }

    /// Network drops after 2 of 4 chunks (chunk 3 is cut off at t = 11 s, the server deletes it at t = 71 s). The
    /// network is back after `offline` seconds. With `restart`, the item is left in the upload-error state and
    /// the extension restarts (losing its memory of the cut-off chunk) and runs its startup cleanup.
    private func interruptedUpload(
        original: Data, modificationDate: Date, offline: TimeInterval = 50, restart: Bool = true
    ) async throws {
        try writeFile(original, modificationDate: modificationDate)
        server.successfulPutsBeforeNetworkLoss = 2

        let error = await uploadFile(modificationDate: modificationDate)
        XCTAssertEqual(error.errorCode, -1005)
        XCTAssertEqual(server.putNames, ["1", "2"])
        XCTAssertNil(server.files[remotePath])

        if restart {
            if var metadata = dbManager.itemMetadata(ocId: itemIdentifier) {
                metadata.status = Status.uploadError.rawValue
                dbManager.addItemMetadata(metadata)
            }
            registry = InterruptedChunkRegistry()
            cleanupAbandonedChunkUploads(usingRemoteInterface: remoteInterface, dbManager: dbManager, logger: logger)
        }

        server.clock += offline
        server.successfulPutsBeforeNetworkLoss = nil
        server.resetPutLog()
    }

    /// The live case (P23 run 23:17): the resume finishes just before the server deletes the cut-off chunk.
    func testNetworkLossResumesAndUploadsCutOffChunkLastAfterQuietPeriod() async throws {
        let original = bytes(35, startingAt: 0)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUpload(original: original, modificationDate: date, restart: false)

        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["4", "3"], "Resumed, cut-off chunk last.")
        XCTAssertGreaterThanOrEqual(server.clock, 11 + 90, "Chunk 3 went up only after the quiet period.")
        XCTAssertEqual(server.listCount, 0)
        XCTAssertTrue(server.deletedFolders.isEmpty)
        XCTAssertEqual(server.files[remotePath], original)
    }

    /// After an extension restart the cut-off chunk is not known any more. The server deletes it after it was
    /// uploaded again; the MOVE fails, and only that chunk is uploaded again.
    func testRestartWithoutEditResumesAndRepairsDeletedChunk() async throws {
        let original = bytes(35, startingAt: 0)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUpload(original: original, modificationDate: date)

        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["3", "4", "3"], "Only the chunk deleted by the server is sent again.")
        XCTAssertEqual(server.listCount, 1)
        XCTAssertEqual(server.files[remotePath], original)
    }

    /// The network comes back after the server already gave up on the cut-off PUT: a plain resume.
    func testLongOutageResumesWithoutWaiting() async throws {
        let original = bytes(35, startingAt: 0)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUpload(original: original, modificationDate: date, offline: 200, restart: false)
        let clockBefore = server.clock

        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["4", "3"])
        XCTAssertEqual(server.clock, clockBefore + 2 * server.putDuration, "No waiting.")
        XCTAssertEqual(server.files[remotePath], original)
    }

    func testRestartThenEditWithOtherSizeUploadsEditedFile() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUpload(original: bytes(35, startingAt: 0), modificationDate: date)

        let edited = bytes(47, startingAt: 100)
        let editDate = date.addingTimeInterval(600)
        try writeFile(edited, modificationDate: editDate)
        let error = await uploadFile(modificationDate: editDate)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["1", "2", "3", "4", "5"])
        XCTAssertEqual(server.files[remotePath], edited)
    }

    func testRestartThenEditWithSameSizeUploadsEditedFile() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUpload(original: bytes(35, startingAt: 0), modificationDate: date)

        let edited = bytes(35, startingAt: 100)
        let editDate = date.addingTimeInterval(600)
        try writeFile(edited, modificationDate: editDate)
        let error = await uploadFile(modificationDate: editDate)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["1", "2", "3", "4"])
        XCTAssertEqual(server.files[remotePath], edited)
    }

    /// Some tools keep the old modification time when they change a file (for example `touch -r`, `cp -p`,
    /// `rsync -t`). Same size and same time look like the same file.
    func testRestartThenEditKeepingSizeAndModificationTimeUploadsEditedFile() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUpload(original: bytes(35, startingAt: 0), modificationDate: date)

        let edited = bytes(35, startingAt: 100)
        try writeFile(edited, modificationDate: date)
        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.files[remotePath], edited, "The server must never get a mix of old and new content.")
    }
}
