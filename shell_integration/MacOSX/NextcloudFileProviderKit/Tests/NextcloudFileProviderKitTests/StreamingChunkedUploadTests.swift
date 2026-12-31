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
    private(set) var freshStarts: [Bool] = []
    var moveError: NKError = .success
    /// Replies for the next MOVEs, used before `moveError`.
    var moveErrors: [NKError] = []
    /// What `listChunks` returns.
    var listing: [String: Int64]?
    private(set) var listCount = 0
    var failingChunkName: String?
    var failingChunkError = NKError(errorCode: 400, errorDescription: "Bad request")
    var moveReturnsFile = true
    var readbackFile: NKFile?

    private(set) var puts: [ChunkPut] = []
    private(set) var moveHeaders: [String: String]?
    private(set) var moveTimeout: TimeInterval?
    private(set) var readbackCount = 0

    func ensureChunkFolder(
        at _: String, startFresh: Bool, options _: NKRequestOptions
    ) async -> (created: Bool, error: NKError) {
        freshStarts.append(startFresh)
        if chunkFolderExists, !startFresh {
            return (false, .success)
        }
        chunkFolderExists = true
        return (true, .success)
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
            return failingChunkError
        }
        progressHandler(Int64(data.count))
        return .success
    }

    func assembleChunks(
        from _: String, to _: String, fileSize: Int64, options: NKRequestOptions
    ) async -> (file: NKFile?, error: NKError) {
        moveHeaders = options.customHeader ?? [:]
        moveTimeout = options.timeout
        let error = moveErrors.isEmpty ? moveError : moveErrors.removeFirst()
        guard error == .success else {
            return (nil, error)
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

    func listChunks(in _: String, options _: NKRequestOptions) async -> [String: Int64]? {
        listCount += 1
        return listing
    }
}

@Suite("Streaming chunked upload")
struct StreamingChunkedUploadTests {
    let workDirectory: URL
    let sourceUrl: URL
    let chunksDirectory: URL
    let content: Data
    let logger = FileProviderLogger(category: "StreamingChunkedUploadTests", log: FileProviderLogMock())
    let registry = InterruptedChunkRegistry()
    let chunkFolderUrl = "https://cloud.example.com/remote.php/dav/uploads/user/upload-id"
    let notSummingUp = NKError(
        errorCode: 400, errorDescription: "Chunks on server do not sum up to 35 but to 25 bytes"
    )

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
        progress: @escaping (Int64, Int64) -> Void = { _, _ in },
        now: @escaping () -> Date = { Date(timeIntervalSince1970: 0) },
        wait: @escaping (TimeInterval) async -> Void = { _ in }
    ) async -> (file: NKFile?, error: NKError) {
        await streamChunkedUpload(
            localPath: sourceUrl.path,
            chunkFolderUrl: chunkFolderUrl,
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
            progressHandler: progress,
            interruptedChunks: registry,
            quietPeriod: 90,
            now: now,
            wait: wait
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

    @Test("If-Match becomes a condition on the destination of the final MOVE")
    func ifMatchOnlyOnMove() async throws {
        let transport = FakeChunkTransport()

        let result = await upload(transport: transport, headers: ["If-Match": "\"etag\""])

        #expect(result.error == .success)
        for put in transport.puts {
            #expect(put.headers["If-Match"] == nil)
            #expect(put.headers["If"] == nil)
        }
        let moveHeaders = try #require(transport.moveHeaders)
        #expect(moveHeaders["If-Match"] == nil)
        #expect(moveHeaders["If"] == "<https://cloud.example.com/remote.php/dav/files/user/folder/source.bin> ([\"etag\"])")
        #expect(moveHeaders["Overwrite"] == nil)
    }

    @Test("If-None-Match becomes Overwrite: F on the final MOVE")
    func ifNoneMatchOnlyOnMove() async throws {
        let transport = FakeChunkTransport()

        let result = await upload(transport: transport, headers: ["If-None-Match": "*"])

        #expect(result.error == .success)
        #expect(transport.puts.allSatisfy { $0.headers["If-None-Match"] == nil && $0.headers["Overwrite"] == nil })
        let moveHeaders = try #require(transport.moveHeaders)
        #expect(moveHeaders["If-None-Match"] == nil)
        #expect(moveHeaders["Overwrite"] == "F")
    }

    @Test("A lock token goes with every request, and the etag joins it on the final MOVE")
    func lockTokenOnEveryRequest() async throws {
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
        #expect(moveHeaders["If-Match"] == nil)
        #expect(moveHeaders["If"] == "<https://cloud.example.com/f> (<opaquelocktoken:t> [\"etag\"])")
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

    @Test("A new upload asks for a fresh chunk folder, a resume keeps the existing one")
    func freshFolderOnlyForNewUploads() async {
        let transport = FakeChunkTransport()
        _ = await upload(transport: transport)
        _ = await upload(transport: transport, remainingChunks: [(fileName: "4", size: 35)])

        #expect(transport.freshStarts == [true, false])
    }

    @Test("A chunk cut off by a network error keeps the upload resumable and is remembered")
    func networkLossDuringChunkIsRemembered() async {
        let transport = FakeChunkTransport()
        transport.failingChunkError = NKError(errorCode: -1005, errorDescription: "The network connection was lost.")
        transport.failingChunkName = "2"
        var completedNames: [String] = []

        let result = await upload(
            transport: transport,
            completed: { completedNames.append($0.fileName) },
            now: { Date(timeIntervalSince1970: 500) }
        )

        #expect(result.error.errorCode == -1005)
        #expect(!result.error.mustRestartChunkedUpload)
        #expect(completedNames == ["1"])
        #expect(transport.moveHeaders == nil)
        #expect(registry.entry(forFolder: chunkFolderUrl)?.fileName == "2")
        #expect(registry.entry(forFolder: chunkFolderUrl)?.date == Date(timeIntervalSince1970: 500))
    }

    @Test("A resume uploads the cut-off chunk last, after the quiet period, then forgets it")
    func resumeUploadsCutOffChunkLastAfterWaiting() async {
        let transport = FakeChunkTransport()
        registry.record(folder: chunkFolderUrl, fileName: "2", at: Date(timeIntervalSince1970: 1000))
        var waits: [TimeInterval] = []
        var putsBeforeWait = -1

        let result = await upload(
            transport: transport,
            remainingChunks: [(fileName: "2", size: 20), (fileName: "3", size: 30), (fileName: "4", size: 35)],
            now: { Date(timeIntervalSince1970: 1030) },
            wait: { seconds in
                waits.append(seconds)
                putsBeforeWait = transport.puts.count
            }
        )

        #expect(result.error == .success)
        #expect(transport.puts.map(\.name) == ["3", "4", "2"])
        #expect(transport.puts.last?.data == content.subdata(in: 10 ..< 20))
        #expect(waits == [60], "90 s quiet period, 30 s already passed")
        #expect(putsBeforeWait == 2, "The other chunks upload before the wait")
        #expect(registry.entry(forFolder: chunkFolderUrl) == nil)
    }

    @Test("No wait when the quiet period has already passed")
    func noWaitAfterQuietPeriod() async {
        let transport = FakeChunkTransport()
        registry.record(folder: chunkFolderUrl, fileName: "3", at: Date(timeIntervalSince1970: 1000))
        var waits: [TimeInterval] = []

        let result = await upload(
            transport: transport,
            remainingChunks: [(fileName: "3", size: 30), (fileName: "4", size: 35)],
            now: { Date(timeIntervalSince1970: 1200) },
            wait: { waits.append($0) }
        )

        #expect(result.error == .success)
        #expect(transport.puts.map(\.name) == ["4", "3"])
        #expect(waits.isEmpty)
    }

    @Test("A new upload of the same file also protects the cut-off chunk (same folder name)")
    func freshUploadAlsoProtectsCutOffChunk() async {
        let transport = FakeChunkTransport()
        registry.record(folder: chunkFolderUrl, fileName: "1", at: Date(timeIntervalSince1970: 1000))
        var waits: [TimeInterval] = []

        let result = await upload(
            transport: transport,
            now: { Date(timeIntervalSince1970: 1010) },
            wait: { waits.append($0) }
        )

        #expect(result.error == .success)
        #expect(transport.puts.map(\.name) == ["2", "3", "4", "1"])
        #expect(waits == [80])
    }

    @Test("\"Chunks on server do not sum up\": only the missing chunks are uploaded again, then the MOVE is retried")
    func incompleteChunksOnServerAreRepaired() async {
        let transport = FakeChunkTransport()
        transport.moveErrors = [notSummingUp]
        transport.listing = ["1": 10, "2": 10, "4": 5, "3": 4]
        var progress: [Int64] = []

        let result = await upload(transport: transport, progress: { _, uploaded in progress.append(uploaded) })

        #expect(result.error == .success)
        #expect(transport.listCount == 1)
        #expect(transport.puts.map(\.name) == ["1", "2", "3", "4", "3"])
        #expect(transport.puts.last?.data == content.subdata(in: 20 ..< 30))
        #expect(progress.contains(25), "Progress goes back by the chunk sent again")
        #expect(progress.last == 35)
    }

    @Test("If the repaired MOVE still fails, the upload starts over")
    func repairThatDoesNotHelpRestarts() async {
        let transport = FakeChunkTransport()
        transport.moveError = notSummingUp
        transport.listing = ["1": 10, "2": 10, "4": 5]

        let result = await upload(transport: transport)

        #expect(result.error == .chunkUploadIncompleteOnServer)
        #expect(result.error.mustRestartChunkedUpload)
        #expect(result.error.transientItemError != nil)
        #expect(transport.puts.map(\.name) == ["1", "2", "3", "4", "3"])
    }

    @Test("Without a usable chunk listing the upload starts over with a transient error")
    func incompleteChunksWithoutListingRestarts() async {
        for listing: [String: Int64]? in [nil, [:], ["1": 3, "2": 3]] {
            let transport = FakeChunkTransport()
            transport.moveError = notSummingUp
            transport.listing = listing

            let result = await upload(transport: transport)

            #expect(result.error == .chunkUploadIncompleteOnServer)
            #expect(transport.puts.count == 4, "Nothing is uploaded again")
        }
    }

    @Test("If the listing shows every chunk complete, the upload starts over")
    func completeListingButRefusedRestarts() async {
        let transport = FakeChunkTransport()
        transport.moveError = notSummingUp
        transport.listing = ["1": 10, "2": 10, "3": 10, "4": 5]

        let result = await upload(transport: transport)

        #expect(result.error == .chunkUploadIncompleteOnServer)
        #expect(transport.puts.count == 4)
    }

    @Test("A PROPFIND reply is read into chunk names and sizes; folders are skipped")
    func chunkListingParser() throws {
        let xml = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns">
         <d:response><d:href>/remote.php/dav/uploads/user/abc/</d:href>
          <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
          <d:propstat><d:prop><d:getcontentlength/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
         </d:response>
         <d:response><d:href>/remote.php/dav/uploads/user/abc/1</d:href>
          <d:propstat><d:prop><d:getcontentlength>209715200</d:getcontentlength><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
         </d:response>
         <d:response><d:href>/remote.php/dav/uploads/user/abc/2</d:href>
          <d:propstat><d:prop><d:getcontentlength>12</d:getcontentlength><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
         </d:response>
        </d:multistatus>
        """
        let chunks = try #require(ChunkListingParser.parse(Data(xml.utf8)))
        #expect(chunks == ["1": 209715200, "2": 12])
        #expect(ChunkListingParser.parse(Data("not xml <".utf8)) == nil)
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

        #expect(result.error.errorCode == 400)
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
