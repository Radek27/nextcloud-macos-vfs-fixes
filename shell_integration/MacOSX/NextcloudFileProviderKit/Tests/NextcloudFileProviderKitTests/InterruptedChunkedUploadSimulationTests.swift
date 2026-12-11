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
/// chunking v2: chunks are joined in numeric order, and the result must have the announced `OC-Total-Length`.
///
private final class SimulatedChunkServer: ChunkUploadTransport, @unchecked Sendable {
    private(set) var chunkFolders: [String: [String: Data]] = [:]
    private(set) var files: [String: Data] = [:]
    private(set) var putNames: [String] = []

    /// After this many successful chunk PUTs the network "drops" (error -1005). `nil`: never.
    var successfulPutsBeforeNetworkLoss: Int?

    func ensureChunkFolder(
        at url: String, options _: NKRequestOptions
    ) async -> (created: Bool, chunks: [String: Int64]?, error: NKError) {
        if let folder = chunkFolders[url] {
            return (false, folder.mapValues { Int64($0.count) }, .success)
        }
        chunkFolders[url] = [:]
        return (true, [:], .success)
    }

    /// Removes one chunk from every chunk folder, as a server might after a dropped connection.
    func loseChunk(named name: String) {
        for key in chunkFolders.keys {
            chunkFolders[key]?[name] = nil
        }
    }

    func uploadChunk(
        from localPath: String,
        to url: String,
        options _: NKRequestOptions,
        requestHandler _: @escaping (UploadRequest) -> Void,
        taskHandler _: @escaping (URLSessionTask) -> Void,
        progressHandler _: @escaping (Int64) -> Void
    ) async -> NKError {
        if let limit = successfulPutsBeforeNetworkLoss, putNames.count >= limit {
            return NKError(errorCode: -1005, errorDescription: "The network connection was lost.")
        }

        let separator = url.lastIndex(of: "/")!
        let folder = String(url[..<separator])
        let name = String(url[url.index(after: separator)...])
        guard chunkFolders[folder] != nil else {
            return NKError(errorCode: 404, errorDescription: "Chunk folder missing")
        }
        chunkFolders[folder]?[name] = try? Data(contentsOf: URL(fileURLWithPath: localPath))
        putNames.append(name)
        return .success
    }

    func assembleChunks(
        from sourceUrl: String, to destinationUrl: String, fileSize _: Int64, options: NKRequestOptions
    ) async -> (file: NKFile?, error: NKError) {
        let folder = String(sourceUrl.dropLast("/.file".count))
        guard let chunks = chunkFolders[folder] else {
            return (nil, NKError(errorCode: 404, errorDescription: "Chunk folder missing"))
        }

        let assembled = chunks.keys
            .sorted { Int($0)! < Int($1)! }
            .reduce(into: Data()) { $0.append(chunks[$1]!) }

        guard String(assembled.count) == options.customHeader?["OC-Total-Length"] else {
            return (nil, NKError(errorCode: 400, errorDescription: "Assembled size does not match OC-Total-Length"))
        }

        files[destinationUrl] = assembled
        chunkFolders[folder] = nil
        return (NKFile(etag: UUID().uuidString, ocId: "ocid", size: Int64(assembled.count)), .success)
    }

    func readFile(at _: String, options _: NKRequestOptions) async -> (file: NKFile?, error: NKError) {
        (nil, NKError(errorCode: 404, errorDescription: "Not found"))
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
        remoteInterface.chunkedUploadOverride = { localPath, remotePath, uploadId, chunkSize, remaining, chunksDirectory, started, completed in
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
                }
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

    /// Network drops after 2 of 4 chunks; the item is left in the upload-error state, then the Mac restarts and
    /// the extension runs its startup cleanup.
    private func interruptedUploadThenRestart(original: Data, modificationDate: Date) async throws {
        try writeFile(original, modificationDate: modificationDate)
        server.successfulPutsBeforeNetworkLoss = 2

        let error = await uploadFile(modificationDate: modificationDate)
        XCTAssertEqual(error.errorCode, -1005)
        XCTAssertEqual(server.putNames, ["1", "2"])
        XCTAssertNil(server.files[remotePath])

        if var metadata = dbManager.itemMetadata(ocId: itemIdentifier) {
            metadata.status = Status.uploadError.rawValue
            dbManager.addItemMetadata(metadata)
        }

        // Restart: the extension starts again and cleans up uploads that cannot be resumed.
        cleanupAbandonedChunkUploads(usingRemoteInterface: remoteInterface, dbManager: dbManager, logger: logger)
        server.successfulPutsBeforeNetworkLoss = nil
        server.resetPutLog()
    }

    func testRestartWithoutEditResumesAndUploadsOriginal() async throws {
        let original = bytes(35, startingAt: 0)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUploadThenRestart(original: original, modificationDate: date)

        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["3", "4"], "Only the chunks the server does not have yet are sent.")
        XCTAssertEqual(server.files[remotePath], original)
    }

    /// P23: after the dropped connection the server no longer has chunk 2, although it was recorded as uploaded.
    func testRestartWithChunkLostOnServerUploadsItAgain() async throws {
        let original = bytes(35, startingAt: 0)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUploadThenRestart(original: original, modificationDate: date)
        server.loseChunk(named: "2")

        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.putNames, ["2", "3", "4"])
        XCTAssertEqual(server.files[remotePath], original)
    }

    func testRestartThenEditWithOtherSizeUploadsEditedFile() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await interruptedUploadThenRestart(original: bytes(35, startingAt: 0), modificationDate: date)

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
        try await interruptedUploadThenRestart(original: bytes(35, startingAt: 0), modificationDate: date)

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
        try await interruptedUploadThenRestart(original: bytes(35, startingAt: 0), modificationDate: date)

        let edited = bytes(35, startingAt: 100)
        try writeFile(edited, modificationDate: date)
        let error = await uploadFile(modificationDate: date)

        XCTAssertEqual(error, .success)
        XCTAssertEqual(server.files[remotePath], edited, "The server must never get a mix of old and new content.")
    }
}
