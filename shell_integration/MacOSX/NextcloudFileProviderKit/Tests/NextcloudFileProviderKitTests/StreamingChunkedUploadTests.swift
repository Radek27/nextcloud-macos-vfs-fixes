//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import NextcloudKit
import Testing

///
/// A server stand-in for the streaming chunked upload. Records every request and checks the local chunk folder
/// while a chunk is "uploaded".
///
private final class FakeChunkTransport: ChunkUploadTransport, @unchecked Sendable {
    struct ChunkPut {
        let name: String
        let data: Data
        let headers: [String: String]
        /// Number of files in the local chunk folder while this chunk was uploaded.
        let localChunkFileCount: Int
    }

    var chunkFolderExists = true
    /// What the server reports as already in the chunk folder. `nil`: listing not available.
    var serverChunks: [String: Int64]?
    var moveError: NKError = .success
    var failingChunkName: String?
    var moveReturnsFile = true
    var readbackFile: NKFile?

    private(set) var puts: [ChunkPut] = []
    private(set) var moveHeaders: [String: String]?
    private(set) var moveTimeout: TimeInterval?
    private(set) var readbackCount = 0

    func ensureChunkFolder(
        at _: String, options _: NKRequestOptions
    ) async -> (created: Bool, chunks: [String: Int64]?, error: NKError) {
        if chunkFolderExists {
            return (false, serverChunks, .success)
        }
        chunkFolderExists = true
        return (true, [:], .success)
    }

    func uploadChunk(
        from localPath: String,
        to url: String,
        options: NKRequestOptions,
        requestHandler _: @escaping (UploadRequest) -> Void,
        taskHandler _: @escaping (URLSessionTask) -> Void,
        progressHandler: @escaping (Int64) -> Void
    ) async -> NKError {
        let name = String(url.split(separator: "/").last ?? "")
        let directory = URL(fileURLWithPath: localPath).deletingLastPathComponent()
        let fileCount = (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) ?? -1
        let data = (try? Data(contentsOf: URL(fileURLWithPath: localPath))) ?? Data()
        puts.append(ChunkPut(name: name, data: data, headers: options.customHeader ?? [:], localChunkFileCount: fileCount))

        if name == failingChunkName {
            return NKError(errorCode: 502, errorDescription: "Bad gateway")
        }
        progressHandler(Int64(data.count))
        return .success
    }

    func assembleChunks(
        from _: String, to _: String, fileSize: Int64, options: NKRequestOptions
    ) async -> (file: NKFile?, error: NKError) {
        moveHeaders = options.customHeader ?? [:]
        moveTimeout = options.timeout
        guard moveError == .success else {
            return (nil, moveError)
        }
        guard moveReturnsFile else {
            return (nil, .success)
        }
        return (NKFile(etag: "etag", ocId: "ocid", size: fileSize), .success)
    }

    func readFile(at _: String, options _: NKRequestOptions) async -> (file: NKFile?, error: NKError) {
        readbackCount += 1
        return (readbackFile, readbackFile == nil ? NKError(errorCode: 404, errorDescription: "Not found") : .success)
    }
}

@Suite("Streaming chunked upload")
struct StreamingChunkedUploadTests {
    let workDirectory: URL
    let sourceUrl: URL
    let chunksDirectory: URL
    let content: Data
    let logger = FileProviderLogger(category: "StreamingChunkedUploadTests", log: FileProviderLogMock())

    /// A 10-byte chunk size splits the 35-byte file into 4 chunks: 10, 10, 10 and 5 bytes.
    let chunkSize = 10

    init() throws {
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StreamingChunkedUploadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        sourceUrl = workDirectory.appendingPathComponent("source.bin")
        chunksDirectory = workDirectory.appendingPathComponent("chunks")
        content = Data((0 ..< 35).map { UInt8($0) })
        try content.write(to: sourceUrl)
    }

    private func upload(
        transport: FakeChunkTransport,
        remainingChunks: [(fileName: String, size: Int64)] = [],
        headers: [String: String] = [:],
        freeSpace: @escaping (URL) -> Int64? = { _ in Int64.max },
        started: @escaping ([(fileName: String, size: Int64)]) -> Void = { _ in },
        completed: @escaping ((fileName: String, size: Int64)) -> Void = { _ in },
        progress: @escaping (Int64, Int64) -> Void = { _, _ in }
    ) async -> (file: NKFile?, error: NKError) {
        await streamChunkedUpload(
            localPath: sourceUrl.path,
            chunkFolderUrl: "https://cloud.example.com/remote.php/dav/uploads/user/upload-id",
            destinationUrl: "https://cloud.example.com/remote.php/dav/files/user/folder/source.bin",
            chunkSize: chunkSize,
            remainingChunks: remainingChunks,
            chunksDirectory: chunksDirectory,
            creationDate: Date(timeIntervalSince1970: 1000),
            modificationDate: Date(timeIntervalSince1970: 2000),
            options: NKRequestOptions(customHeader: headers),
            transport: transport,
            logger: logger,
            freeSpace: freeSpace,
            chunkUploadStartHandler: started,
            chunkUploadCompleteHandler: completed,
            progressHandler: progress
        )
    }

    // MARK: - Chunk layout

    @Test("The file is split into numbered chunks; the last one holds the rest")
    func planSplitsFile() {
        let plan = chunkPlan(fileSize: 35, chunkSize: 10)
        #expect(plan.map(\.fileName) == ["1", "2", "3", "4"])
        #expect(plan.map(\.offset) == [0, 10, 20, 30])
        #expect(plan.map(\.length) == [10, 10, 10, 5])
        #expect(plan.map(\.endOffset) == [10, 20, 30, 35])
    }

    @Test("A file of exactly n chunks has no empty last chunk")
    func planExactMultiple() {
        #expect(chunkPlan(fileSize: 30, chunkSize: 10).map(\.length) == [10, 10, 10])
    }

    @Test("Chunks grow to stay within the server limit of 10 000 chunks")
    func planRespectsChunkLimit() {
        let plan = chunkPlan(fileSize: 25000, chunkSize: 1)
        #expect(plan.count <= Int(maximumChunkCountPerUpload))
        #expect(plan.reduce(0) { $0 + $1.length } == 25000)
    }

    @Test("An empty file or chunk size gives no chunks")
    func planEmpty() {
        #expect(chunkPlan(fileSize: 0, chunkSize: 10).isEmpty)
        #expect(chunkPlan(fileSize: 10, chunkSize: 0).isEmpty)
    }

    // MARK: - Uploading

    @Test("Each chunk carries the right bytes and only one chunk file exists on disk at a time")
    func uploadsOneChunkAtATime() async throws {
        let transport = FakeChunkTransport()
        var startedChunks: [(fileName: String, size: Int64)] = []
        var completedNames: [String] = []

        let result = await upload(
            transport: transport,
            started: { startedChunks = $0 },
            completed: { completedNames.append($0.fileName) }
        )

        #expect(result.error == .success)
        #expect(result.file?.ocId == "ocid")
        #expect(transport.puts.map(\.name) == ["1", "2", "3", "4"])
        #expect(transport.puts.map(\.data) == [
            content.subdata(in: 0 ..< 10), content.subdata(in: 10 ..< 20),
            content.subdata(in: 20 ..< 30), content.subdata(in: 30 ..< 35)
        ])
        #expect(transport.puts.allSatisfy { $0.localChunkFileCount == 1 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: chunksDirectory.path).isEmpty)
        // Stored like NextcloudKit did: cumulative sizes, so older bookkeeping stays compatible.
        #expect(startedChunks.map(\.fileName) == ["1", "2", "3", "4"])
        #expect(startedChunks.map(\.size) == [10, 20, 30, 35])
        #expect(completedNames == ["1", "2", "3", "4"])
    }

    @Test("If-Match is sent only with the final MOVE; other headers go with every request")
    func ifMatchOnlyOnMove() async throws {
        let transport = FakeChunkTransport()
        let lockHeader = "<https://cloud.example.com/f> (<opaquelocktoken:t>)"

        let result = await upload(transport: transport, headers: ["If-Match": "\"etag\"", "If": lockHeader])

        #expect(result.error == .success)
        for put in transport.puts {
            #expect(put.headers["If-Match"] == nil)
            #expect(put.headers["If"] == lockHeader)
            #expect(put.headers["OC-Total-Length"] == "35")
            #expect(put.headers["Destination"] != nil)
        }
        let moveHeaders = try #require(transport.moveHeaders)
        #expect(moveHeaders["If-Match"] == "\"etag\"")
        #expect(moveHeaders["If"] == lockHeader)
        #expect(moveHeaders["OC-Total-Length"] == "35")
        #expect(moveHeaders["X-OC-MTime"] == "2000.0")
        #expect(moveHeaders["X-OC-CTime"] == "1000.0")
        #expect(transport.moveTimeout == 60)
    }

    @Test("Chunk files left by an earlier version are removed before uploading")
    func removesLeftoverChunkFiles() async throws {
        try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
        try Data(count: 10).write(to: chunksDirectory.appendingPathComponent("1"))
        try Data(count: 10).write(to: chunksDirectory.appendingPathComponent("2"))
        let transport = FakeChunkTransport()

        let result = await upload(transport: transport)

        #expect(result.error == .success)
        #expect(transport.puts.allSatisfy { $0.localChunkFileCount == 1 })
    }

    // MARK: - Resume

    @Test("A resume uploads only the remaining chunks, cut again from the file")
    func resumeUploadsRemainingChunks() async {
        let transport = FakeChunkTransport()
        var startCalled = false
        var progress: [Int64] = []

        let result = await upload(
            transport: transport,
            remainingChunks: [(fileName: "4", size: 35), (fileName: "3", size: 30)],
            started: { _ in startCalled = true },
            progress: { _, uploaded in progress.append(uploaded) }
        )

        #expect(result.error == .success)
        #expect(startCalled == false)
        #expect(transport.puts.map(\.name) == ["3", "4"])
        #expect(transport.puts.map(\.data) == [content.subdata(in: 20 ..< 30), content.subdata(in: 30 ..< 35)])
        #expect(progress.first == 20)
        #expect(progress.last == 35)
    }

    @Test("A stored chunk list that does not fit the file starts the upload over")
    func resumeWithMismatchedPlanRestarts() async {
        let transport = FakeChunkTransport()

        // Stored with a different chunk size: chunk 3 ended at byte 24.
        let result = await upload(transport: transport, remainingChunks: [(fileName: "3", size: 24)])

        #expect(result.error == .chunkUploadPlanMismatch)
        #expect(result.error.mustRestartChunkedUpload)
        #expect(result.error.transientItemError != nil)
        #expect(transport.puts.isEmpty)
        #expect(transport.moveHeaders == nil)
    }

    @Test("If the server removed the unfinished upload, a resume uploads all chunks again")
    func resumeWithRemovedServerFolderUploadsEverything() async {
        let transport = FakeChunkTransport()
        transport.chunkFolderExists = false

        let result = await upload(transport: transport, remainingChunks: [(fileName: "4", size: 35)])

        #expect(result.error == .success)
        #expect(transport.puts.map(\.name) == ["1", "2", "3", "4"])
    }

    @Test("A resume uploads again the chunks recorded as done that are missing on the server")
    func resumeReuploadsChunksMissingOnServer() async {
        let transport = FakeChunkTransport()
        // Chunks 1 and 2 are recorded as done, but only 1 is on the server; 2 is there only partly.
        transport.serverChunks = ["1": 10, "2": 4]

        let result = await upload(transport: transport, remainingChunks: [(fileName: "4", size: 35), (fileName: "3", size: 30)])

        #expect(result.error == .success)
        #expect(transport.puts.map(\.name) == ["2", "3", "4"])
        #expect(transport.puts.first?.data == content.subdata(in: 10 ..< 20))
    }

    @Test("A resume trusts the stored list when the server has every chunk recorded as done")
    func resumeWithAllRecordedChunksOnServer() async {
        let transport = FakeChunkTransport()
        transport.serverChunks = ["1": 10, "2": 10]

        let result = await upload(transport: transport, remainingChunks: [(fileName: "3", size: 30), (fileName: "4", size: 35)])

        #expect(result.error == .success)
        #expect(transport.puts.map(\.name) == ["3", "4"])
    }

    @Test("\"Chunks on server do not sum up\" from the MOVE restarts the upload with a transient error")
    func incompleteChunksOnServerRestarts() async {
        let transport = FakeChunkTransport()
        transport.moveError = NKError(
            errorCode: 400,
            errorDescription: "Chunks on server do not sum up to 1073741824 but to 864026624 bytes"
        )

        let result = await upload(transport: transport)

        #expect(result.error == .chunkUploadIncompleteOnServer)
        #expect(result.error.mustRestartChunkedUpload)
        #expect(result.error.transientItemError != nil)
    }

    @Test("Another 400 from the MOVE is returned unchanged")
    func otherBadRequestFromMoveIsKept() async {
        let transport = FakeChunkTransport()
        transport.moveError = NKError(errorCode: 400, errorDescription: "Invalid file name")

        let result = await upload(transport: transport)

        #expect(result.error.errorCode == 400)
        #expect(!result.error.mustRestartChunkedUpload)
    }

    // MARK: - Failures

    @Test("Too little free space fails with a transient error before the chunk is written")
    func diskFullBeforeFirstChunk() async throws {
        let transport = FakeChunkTransport()

        let result = await upload(transport: transport, freeSpace: { _ in chunkUploadFreeSpaceReserve })

        #expect(result.error == .chunkUploadDiskFull)
        #expect(result.error.isChunkUploadDiskFullError)
        #expect(result.error.transientItemError != nil)
        #expect(result.error.mustRestartChunkedUpload == false)
        #expect(transport.puts.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: chunksDirectory.path).isEmpty)
    }

    @Test("Running out of space midway keeps the chunks already uploaded for a resume")
    func diskFullMidway() async {
        let transport = FakeChunkTransport()
        var checks = 0
        var completedNames: [String] = []

        let result = await upload(
            transport: transport,
            freeSpace: { _ in
                checks += 1
                return checks <= 2 ? Int64.max : 0
            },
            completed: { completedNames.append($0.fileName) }
        )

        #expect(result.error == .chunkUploadDiskFull)
        #expect(completedNames == ["1", "2"])
        #expect(transport.moveHeaders == nil)
    }

    @Test("A failed chunk stops the upload, removes its local file and returns the server error")
    func failedChunk() async throws {
        let transport = FakeChunkTransport()
        transport.failingChunkName = "2"
        var completedNames: [String] = []

        let result = await upload(transport: transport, completed: { completedNames.append($0.fileName) })

        #expect(result.error.errorCode == 502)
        #expect(completedNames == ["1"])
        #expect(transport.puts.map(\.name) == ["1", "2"])
        #expect(transport.moveHeaders == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: chunksDirectory.path).isEmpty)
    }

    @Test("Without OC-FileID in the MOVE reply the assembled file is read back")
    func readbackAfterMove() async {
        let transport = FakeChunkTransport()
        transport.moveReturnsFile = false
        transport.readbackFile = NKFile(etag: "readback-etag", ocId: "readback-ocid", size: 35)

        let result = await upload(transport: transport)

        #expect(result.error == .success)
        #expect(result.file?.ocId == "readback-ocid")
        #expect(transport.readbackCount == 1)
    }

    @Test("A missing source file fails without contacting the server")
    func missingSource() async throws {
        try FileManager.default.removeItem(at: sourceUrl)
        let transport = FakeChunkTransport()

        let result = await upload(transport: transport)

        #expect(result.error == .chunkUploadSourceUnreadable)
        #expect(transport.puts.isEmpty)
    }
}
