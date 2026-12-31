//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
import NextcloudKit

// Streaming chunked upload.
//
// NextcloudKit's `uploadChunkAsync` first copies the whole file into chunk files, then uploads them, and
// deletes them only after the whole upload succeeded. It also refuses to start unless the free space is three
// times the file size. A 20 GB file therefore needs another 20 GB of temporary disk space, and several big
// uploads that start together all pass the check and then fill the disk.
//
// This uploads the same chunks with the same server protocol (chunking v2), but writes only one chunk at a time:
// write chunk N from the source file, upload it, delete it, continue with N + 1. Extra disk space per upload is
// one chunk (100 MiB by default), however big the file is.
//
// Things to keep in mind (see also knowledge/problems.md, P3):
// - Protocol details NextcloudKit handled must be kept here: `Destination` and `OC-Total-Length` on every
//   request, chunk names "1"..."n", `If-Match` only on the final MOVE (never on the chunk PUTs, which would fail
//   with 412), `X-OC-MTime`/`X-OC-CTime` on the MOVE, and a longer timeout for the MOVE of big files.
// - Resume: chunks are cut again from the source file. That is safe because the upload identifier contains the
//   file size, modification date and a content fingerprint (`chunkUploadIdentifier` in Upload.swift), so changed
//   content never resumes an old upload, even when a tool kept the old size and date. The stored chunk list is
//   checked against the chunk layout computed now; if they differ (for example the server's chunk size
//   changed), the upload starts over instead of splicing bytes at wrong offsets. If the server already removed
//   the chunk folder of the unfinished upload, all chunks are uploaded again.
// - A new upload (no stored chunk list) deletes any old chunk folder of the same identifier first.
// - A chunk PUT cut off by a network error is resumed, not restarted, but with care (knowledge/problems.md P23):
//   when the connection dies without the server noticing (cable pulled, Wi-Fi gone), the server keeps waiting for
//   the rest of that PUT. When it gives up (~60 s, proxy body timeout), its cleanup deletes that chunk file, even if
//   the client has uploaded the chunk again in the meantime. So the cut-off chunk is remembered
//   (``InterruptedChunkRegistry``), uploaded last on the next attempt, and only after
//   ``chunkUploadQuietPeriodAfterInterruption`` has passed since the cut-off.
// - If the final MOVE still says "Chunks on server do not sum up", the chunk folder is listed, missing or short
//   chunks are uploaded again and the MOVE is tried once more. Only if that fails too does the upload start over.
// - Disk full: before writing a chunk, enough free space for the chunk plus a reserve is required. If missing,
//   the upload fails with a transient error so the system retries later, when other uploads may have finished.

/// The server requests a streaming chunked upload needs. `NextcloudKit` provides them; tests use a fake.
protocol ChunkUploadTransport {
    /// Makes sure the server-side chunk folder exists: reads it and creates it (MKCOL) when it is missing.
    /// `created` tells whether it had to be created, i.e. holds no chunks. With `startFresh`, an existing folder is
    /// deleted first, so chunks of an earlier attempt (possibly one cut off mid-transfer) cannot end up in the file.
    func ensureChunkFolder(
        at url: String, startFresh: Bool, options: NKRequestOptions
    ) async -> (created: Bool, error: NKError)

    /// Uploads one chunk file (PUT).
    func uploadChunk(
        from localPath: String,
        to url: String,
        options: NKRequestOptions,
        requestHandler: @escaping (UploadRequest) -> Void,
        taskHandler: @escaping (URLSessionTask) -> Void,
        progressHandler: @escaping (_ bytesSent: Int64) -> Void
    ) async -> NKError

    /// Asks the server to join the uploaded chunks into the destination file (MOVE of `<chunk folder>/.file`).
    /// Returns the assembled file when the reply identifies it (`OC-FileID`), otherwise `nil`.
    func assembleChunks(
        from sourceUrl: String,
        to destinationUrl: String,
        fileSize: Int64,
        options: NKRequestOptions
    ) async -> (file: NKFile?, error: NKError)

    /// Reads one file (PROPFIND depth 0), used when the MOVE reply did not identify the assembled file.
    func readFile(at url: String, options: NKRequestOptions) async -> (file: NKFile?, error: NKError)

    /// Lists the chunks in the chunk folder (name → size in bytes), or `nil` when the listing is not available.
    func listChunks(in folderUrl: String, options: NKRequestOptions) async -> [String: Int64]?
}

/// How long after a chunk PUT was cut off the server may still delete that chunk (P23: the server's own copy of the
/// dead request times out after ~60 s and its cleanup removes the chunk file). Uploading the chunk again before
/// this has passed risks losing it.
let chunkUploadQuietPeriodAfterInterruption: TimeInterval = 90

///
/// Remembers, per chunk folder, the chunk whose PUT was cut off by a network error and when. Only kept in memory:
/// after a restart of the extension the MOVE check (list + upload missing chunks again) still covers the case.
///
final class InterruptedChunkRegistry: @unchecked Sendable {
    static let shared = InterruptedChunkRegistry()

    private let lock = NSLock()
    private var entries: [String: (fileName: String, date: Date)] = [:]

    func record(folder: String, fileName: String, at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        entries[folder] = (fileName, date)
    }

    func entry(forFolder folder: String) -> (fileName: String, date: Date)? {
        lock.lock()
        defer { lock.unlock() }
        return entries[folder]
    }

    func remove(folder: String) {
        lock.lock()
        defer { lock.unlock() }
        entries[folder] = nil
    }
}

/// One chunk of the file: its name on the server and its byte range in the source file.
struct ChunkPlanEntry: Equatable {
    let fileName: String
    let offset: Int64
    let length: Int64

    /// The end of this chunk in the file. Stored as the chunk "size" in ``RemoteFileChunk``, which is what
    /// NextcloudKit stored as well (cumulative sizes), so upload bookkeeping from before this change stays valid.
    var endOffset: Int64 {
        offset + length
    }
}

/// The server accepts at most this many chunks for one upload.
let maximumChunkCountPerUpload: Int64 = 10000

/// Free space kept untouched on top of the chunk being written, so a chunked upload never fills the disk
/// completely.
let chunkUploadFreeSpaceReserve: Int64 = 512 * 1024 * 1024

/// The domain of the errors this file reports.
let streamingChunkedUploadErrorDomain = "NextcloudFileProviderKit.StreamingChunkedUpload"

extension NKError {
    /// Not enough local disk space to write the next chunk. Transient: retried later.
    static let chunkUploadDiskFull = NKError(error: NSError(
        domain: streamingChunkedUploadErrorDomain,
        code: -7001,
        userInfo: [NSLocalizedDescriptionKey: "Not enough free disk space to prepare the next upload chunk."]
    ))

    /// The stored chunk list does not fit the file's chunk layout. The upload must start over.
    static let chunkUploadPlanMismatch = NKError(error: NSError(
        domain: streamingChunkedUploadErrorDomain,
        code: -7002,
        userInfo: [NSLocalizedDescriptionKey: "The stored chunk list does not match the file. The upload starts over."]
    ))

    /// The source file could not be read.
    static let chunkUploadSourceUnreadable = NKError(error: NSError(
        domain: streamingChunkedUploadErrorDomain,
        code: -7003,
        userInfo: [NSLocalizedDescriptionKey: "Could not read the file to upload."]
    ))

    /// The server could not join the chunks because some were missing or incomplete ("Chunks on server do not
    /// sum up to …"), and uploading the missing ones again did not help. The upload must start over.
    static let chunkUploadIncompleteOnServer = NKError(error: NSError(
        domain: streamingChunkedUploadErrorDomain,
        code: -7004,
        userInfo: [NSLocalizedDescriptionKey: "Some upload chunks were missing on the server. The upload starts over."]
    ))
}

/// Whether a failed final MOVE means the server's chunks do not add up to the file (Nextcloud's
/// `ChunkingV2Plugin`: "Chunks on server do not sum up to X but to Y bytes"). Other 400 replies are left alone,
/// so a permanent error is not turned into an endless re-upload.
func isChunksIncompleteOnServerError(_ error: NKError) -> Bool {
    error.errorCode == 400 && error.errorDescription.localizedCaseInsensitiveContains("do not sum up")
}

/// Splits a file into chunks of `chunkSize` bytes (the last one can be shorter), named "1", "2", ….
/// The chunk size grows when needed to stay within ``maximumChunkCountPerUpload``.
func chunkPlan(fileSize: Int64, chunkSize: Int) -> [ChunkPlanEntry] {
    guard fileSize > 0, chunkSize > 0 else {
        return []
    }

    let smallestAllowedChunkSize = (fileSize + maximumChunkCountPerUpload - 1) / maximumChunkCountPerUpload
    let effectiveChunkSize = max(Int64(chunkSize), smallestAllowedChunkSize)

    var entries: [ChunkPlanEntry] = []
    var offset: Int64 = 0

    while offset < fileSize {
        let length = min(effectiveChunkSize, fileSize - offset)
        entries.append(ChunkPlanEntry(fileName: String(entries.count + 1), offset: offset, length: length))
        offset += length
    }

    return entries
}

/// Returns the free space of the volume containing `url` that the system considers usable for important data.
func availableDiskCapacity(at url: URL) -> Int64? {
    try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage
}

/// Copies one chunk of `source` into a new file at `destination`, in small pieces to keep memory use low.
func writeChunk(_ entry: ChunkPlanEntry, from source: FileHandle, to destination: URL) throws {
    let bufferSize: Int64 = 8 * 1024 * 1024

    guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
        throw CocoaError(.fileWriteUnknown)
    }

    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }

    try source.seek(toOffset: UInt64(entry.offset))
    var remaining = entry.length

    while remaining > 0 {
        guard let data = try source.read(upToCount: Int(min(bufferSize, remaining))), !data.isEmpty else {
            // The file is shorter than when the upload was planned.
            throw CocoaError(.fileReadCorruptFile)
        }

        try output.write(contentsOf: data)
        remaining -= Int64(data.count)
    }
}

private func isOutOfSpaceError(_ error: Error) -> Bool {
    let nsError = error as NSError

    if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError {
        return true
    }

    if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) {
        return true
    }

    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
        return isOutOfSpaceError(underlying)
    }

    return false
}

/// Returns a copy of `options` with other headers and timeout. `NKRequestOptions.customHeader` cannot be changed
/// from outside NextcloudKit.
func copyOfRequestOptions(
    _ options: NKRequestOptions, customHeader: [String: String], timeout: TimeInterval? = nil
) -> NKRequestOptions {
    NKRequestOptions(
        endpoint: options.endpoint,
        version: options.version,
        customHeader: customHeader,
        customUserAgent: options.customUserAgent,
        contentType: options.contentType,
        e2eToken: options.e2eToken,
        timeout: timeout ?? options.timeout,
        taskDescription: options.taskDescription,
        createProperties: options.createProperties,
        removeProperties: options.removeProperties,
        checkInterceptor: options.checkInterceptor,
        paginate: options.paginate,
        paginateToken: options.paginateToken,
        paginateOffset: options.paginateOffset,
        paginateCount: options.paginateCount,
        queue: options.queue
    )
}

/// Holds the running chunk request so a cancellation can stop it.
private final class ChunkRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: UploadRequest?
    private var cancelled = false

    func set(_ newRequest: UploadRequest) {
        lock.lock()
        request = newRequest
        let cancelNow = cancelled
        lock.unlock()

        if cancelNow {
            newRequest.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = request
        lock.unlock()
        current?.cancel()
    }
}

/// Uploads `localPath` in chunks, holding at most one chunk on disk at a time. See the comment at the top of
/// this file.
///
/// - Parameters:
///   - chunkFolderUrl: The server folder for the chunks, `<dav>/uploads/<user>/<upload identifier>`.
///   - destinationUrl: The full server URL of the file to create or replace.
///   - remainingChunks: Chunks a previous attempt did not upload yet, as `(fileName, endOffset)`. Empty for a new
///     upload.
///   - chunksDirectory: Local folder for the chunk file being uploaded. Anything in it is removed first.
///   - chunkUploadStartHandler: Called with the whole chunk list when a new upload starts, so it can be stored
///     for a later resume.
///   - chunkUploadCompleteHandler: Called after each chunk the server accepted.
///   - progressHandler: Called with the total size and the bytes uploaded so far.
///   - interruptedChunks, quietPeriod, now, wait: Handling of a chunk PUT cut off by a network error (see the
///     comment at the top of this file). Tests replace them to avoid real waiting.
func streamChunkedUpload(
    localPath: String,
    chunkFolderUrl: String,
    destinationUrl: String,
    chunkSize: Int,
    remainingChunks: [(fileName: String, size: Int64)],
    chunksDirectory: URL,
    creationDate: Date?,
    modificationDate: Date?,
    options: NKRequestOptions,
    transport: ChunkUploadTransport,
    logger: FileProviderLogger,
    freeSpace: (URL) -> Int64? = availableDiskCapacity(at:),
    chunkUploadStartHandler: ([(fileName: String, size: Int64)]) -> Void = { _ in },
    chunkUploadCompleteHandler: ((fileName: String, size: Int64)) -> Void = { _ in },
    requestHandler: @escaping (UploadRequest) -> Void = { _ in },
    taskHandler: @escaping (URLSessionTask) -> Void = { _ in },
    progressHandler: @escaping (_ totalBytes: Int64, _ uploadedBytes: Int64) -> Void = { _, _ in },
    interruptedChunks: InterruptedChunkRegistry = .shared,
    quietPeriod: TimeInterval = chunkUploadQuietPeriodAfterInterruption,
    now: () -> Date = Date.init,
    wait: (TimeInterval) async -> Void = { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
) async -> (file: NKFile?, error: NKError) {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: localPath),
          let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
          fileSize > 0
    else {
        logger.error("Could not read the size of the file to upload.", [.url: localPath])
        return (nil, .chunkUploadSourceUnreadable)
    }

    let plan = chunkPlan(fileSize: fileSize, chunkSize: chunkSize)
    var chunksToUpload: [ChunkPlanEntry]

    if remainingChunks.isEmpty {
        chunksToUpload = plan
        chunkUploadStartHandler(plan.map { (fileName: $0.fileName, size: $0.endOffset) })
    } else {
        // Resume. Every stored chunk must match the layout computed now, or the bytes would land at the
        // wrong place in the assembled file.
        let planByName = Dictionary(uniqueKeysWithValues: plan.map { ($0.fileName, $0) })
        chunksToUpload = []

        for stored in remainingChunks {
            guard let entry = planByName[stored.fileName], entry.endOffset == stored.size else {
                logger.error(
                    "Stored chunk does not match the chunk layout of the file. Starting the upload over.",
                    [.name: stored.fileName, .url: localPath]
                )
                return (nil, .chunkUploadPlanMismatch)
            }
            chunksToUpload.append(entry)
        }

        chunksToUpload.sort { $0.offset < $1.offset }
    }

    // Common headers for every request. `If-Match` and `If-None-Match` are kept only for the final MOVE: the chunk
    // PUTs create new resources, and the preconditions would make them fail with 412.
    var commonHeaders = options.customHeader ?? [:]
    func takeHeader(_ name: String) -> String? {
        let key = commonHeaders.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame }
        return key.flatMap { commonHeaders.removeValue(forKey: $0) }
    }
    let ifMatch = takeHeader("If-Match")
    let ifNoneMatch = takeHeader("If-None-Match")
    commonHeaders["Destination"] = destinationUrl.urlEncoded ?? destinationUrl
    commonHeaders["OC-Total-Length"] = String(fileSize)
    let chunkOptions = copyOfRequestOptions(options, customHeader: commonHeaders)

    if Task.isCancelled {
        return (nil, .cancelled)
    }

    let startFresh = remainingChunks.isEmpty
    let (folderCreated, folderError) = await transport.ensureChunkFolder(
        at: chunkFolderUrl, startFresh: startFresh, options: chunkOptions
    )
    guard folderError == .success else {
        logger.error("Could not read or create the chunk folder on the server.", [.error: folderError])
        return (nil, folderError)
    }

    // The server removes unfinished uploads after a while. Then the chunks uploaded earlier are gone too, and
    // uploading only the remaining ones would make the final MOVE fail: upload all of them again.
    if folderCreated, chunksToUpload != plan {
        logger.info("The chunk folder on the server was gone. Uploading all chunks again.", [.url: localPath])
        chunksToUpload = plan
    }

    // Chunk files left by an earlier attempt are never needed: chunks are written again from the source.
    // Older versions kept a full copy of the file here.
    let fileManager = FileManager.default
    try? fileManager.removeItem(at: chunksDirectory)
    do {
        try fileManager.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
    } catch {
        logger.error("Could not create the local chunk folder.", [.error: error])
        return (nil, isOutOfSpaceError(error) ? .chunkUploadDiskFull : NKError(error: error))
    }

    let source: FileHandle
    do {
        source = try FileHandle(forReadingFrom: URL(fileURLWithPath: localPath))
    } catch {
        logger.error("Could not open the file to upload.", [.error: error, .url: localPath])
        return (nil, .chunkUploadSourceUnreadable)
    }
    defer { try? source.close() }

    // A chunk cut off by a network error in an earlier attempt goes last, so the server has as long as possible to
    // finish its own copy of the dead request before the chunk is uploaded again (P23).
    if let interrupted = interruptedChunks.entry(forFolder: chunkFolderUrl),
       let index = chunksToUpload.firstIndex(where: { $0.fileName == interrupted.fileName })
    {
        chunksToUpload.append(chunksToUpload.remove(at: index))
    }

    var uploadedBytes = fileSize - chunksToUpload.reduce(0) { $0 + $1.length }
    progressHandler(fileSize, uploadedBytes)

    /// Uploads one chunk: writes it from the source file, PUTs it, removes the local file. Waits first if it is
    /// the chunk cut off recently (see above).
    func uploadChunk(_ entry: ChunkPlanEntry) async -> NKError {
        if let interrupted = interruptedChunks.entry(forFolder: chunkFolderUrl),
           interrupted.fileName == entry.fileName
        {
            let remaining = interrupted.date.addingTimeInterval(quietPeriod).timeIntervalSince(now())
            if remaining > 0 {
                logger.info(
                    "Waiting before uploading the chunk that was cut off, so the server cannot delete it afterwards.",
                    [.name: entry.fileName, .url: localPath]
                )
                await wait(remaining)
            }
        }

        if Task.isCancelled {
            return .cancelled
        }

        if let available = freeSpace(chunksDirectory), available < entry.length + chunkUploadFreeSpaceReserve {
            logger.error(
                "Not enough free disk space for the next chunk. The upload will be retried later.",
                [.name: entry.fileName, .url: localPath]
            )
            return .chunkUploadDiskFull
        }

        let chunkUrl = chunksDirectory.appendingPathComponent(entry.fileName)
        defer { try? fileManager.removeItem(at: chunkUrl) }

        do {
            try writeChunk(entry, from: source, to: chunkUrl)
        } catch {
            logger.error("Could not write a chunk file.", [.error: error, .name: entry.fileName])
            return isOutOfSpaceError(error) ? .chunkUploadDiskFull : .chunkUploadSourceUnreadable
        }

        let requestBox = ChunkRequestBox()
        let bytesBeforeChunk = uploadedBytes
        let chunkError = await withTaskCancellationHandler {
            await transport.uploadChunk(
                from: chunkUrl.path,
                to: chunkFolderUrl + "/" + entry.fileName,
                options: chunkOptions,
                requestHandler: { request in
                    requestBox.set(request)
                    requestHandler(request)
                },
                taskHandler: taskHandler,
                progressHandler: { bytesSent in
                    progressHandler(fileSize, bytesBeforeChunk + min(bytesSent, entry.length))
                }
            )
        } onCancel: {
            requestBox.cancel()
        }

        if Task.isCancelled {
            return .cancelled
        }

        guard chunkError == .success else {
            logger.error("Chunk upload failed.", [.error: chunkError, .name: entry.fileName])
            if chunkError.isCouldntConnectError {
                // The server may still be busy with this PUT and delete the chunk later. The stored chunk list is
                // kept, so the next attempt resumes and handles this chunk with care.
                interruptedChunks.record(folder: chunkFolderUrl, fileName: entry.fileName, at: now())
            }
            return chunkError
        }

        uploadedBytes += entry.length
        progressHandler(fileSize, uploadedBytes)
        chunkUploadCompleteHandler((fileName: entry.fileName, size: entry.endOffset))
        return .success
    }

    for entry in chunksToUpload {
        if Task.isCancelled {
            return (nil, .cancelled)
        }

        let chunkError = await uploadChunk(entry)
        guard chunkError == .success else {
            return (nil, chunkError)
        }
    }

    if Task.isCancelled {
        return (nil, .cancelled)
    }

    // Join the chunks. Same headers and timeout NextcloudKit used: the server needs time to assemble big files.
    var moveHeaders = commonHeaders
    if let creationDate, creationDate.timeIntervalSince1970 > 0 {
        moveHeaders["X-OC-CTime"] = "\(creationDate.timeIntervalSince1970)"
    }
    if let modificationDate, modificationDate.timeIntervalSince1970 > 0 {
        moveHeaders["X-OC-MTime"] = "\(modificationDate.timeIntervalSince1970)"
    }
    // On a MOVE the server applies `If-Match` and `If-None-Match` to the source, the assembled chunks, so `If-Match`
    // always fails there. An `If` list tagged with the destination and `Overwrite: F` check the destination instead.
    // A lock token is already in such a list, `<url> (<token>)`. Both conditions have to hold, so the etag joins it.
    if let ifMatch {
        if let lockCondition = moveHeaders["If"], lockCondition.hasSuffix(")") {
            moveHeaders["If"] = lockCondition.dropLast() + " [\(ifMatch)])"
        } else {
            moveHeaders["If"] = "<\(destinationUrl.urlEncoded ?? destinationUrl)> ([\(ifMatch)])"
        }
    }
    if ifNoneMatch != nil {
        moveHeaders["Overwrite"] = "F"
    }
    let sizeInGB = Double(fileSize) / 1e9
    let assembleTimeout = max(60, min(3 * 60 * sizeInGB, 30 * 60))
    let moveOptions = copyOfRequestOptions(options, customHeader: moveHeaders, timeout: assembleTimeout)

    func assemble() async -> (file: NKFile?, error: NKError) {
        await transport.assembleChunks(
            from: chunkFolderUrl + "/.file",
            to: destinationUrl,
            fileSize: fileSize,
            options: moveOptions
        )
    }

    var (assembledFile, moveError) = await assemble()

    if isChunksIncompleteOnServerError(moveError) {
        // Some chunks are missing or short on the server, most likely the one cut off earlier (P23). Upload just
        // those again instead of the whole file.
        logger.error("The server is missing some chunks. Checking which ones.", [.error: moveError])

        // The listing must show at least one intact chunk, or it cannot be trusted (unknown server layout).
        guard let listing = await transport.listChunks(in: chunkFolderUrl, options: chunkOptions),
              plan.contains(where: { listing[$0.fileName] == $0.length })
        else {
            logger.error("Could not list the chunks on the server. The upload starts over.", [.url: localPath])
            return (nil, .chunkUploadIncompleteOnServer)
        }

        let missing = plan.filter { listing[$0.fileName] != $0.length }
        guard !missing.isEmpty else {
            logger.error("All chunks look complete, yet the server refused them. The upload starts over.")
            return (nil, .chunkUploadIncompleteOnServer)
        }

        logger.info(
            "Uploading missing chunks again.",
            [.name: missing.map(\.fileName).joined(separator: ","), .url: localPath]
        )
        var repairOrder = missing
        if let interrupted = interruptedChunks.entry(forFolder: chunkFolderUrl),
           let index = repairOrder.firstIndex(where: { $0.fileName == interrupted.fileName })
        {
            repairOrder.append(repairOrder.remove(at: index))
        }

        uploadedBytes = fileSize - missing.reduce(0) { $0 + $1.length }
        progressHandler(fileSize, uploadedBytes)
        for entry in repairOrder {
            if Task.isCancelled {
                return (nil, .cancelled)
            }

            let chunkError = await uploadChunk(entry)
            guard chunkError == .success else {
                return (nil, chunkError)
            }
        }

        (assembledFile, moveError) = await assemble()
        if isChunksIncompleteOnServerError(moveError) {
            logger.error("The server still misses chunks. The upload starts over.", [.error: moveError])
            return (nil, .chunkUploadIncompleteOnServer)
        }
    }

    guard moveError == .success else {
        logger.error("The server could not assemble the uploaded chunks.", [.error: moveError])
        return (nil, moveError)
    }

    // The chunk folder is gone with a successful MOVE, so nothing is left to protect.
    interruptedChunks.remove(folder: chunkFolderUrl)

    if let assembledFile {
        return (assembledFile, .success)
    }

    // The MOVE reply did not identify the file (older server, or a proxy removed the header). The file is on the
    // server already, so read it back, with a few retries in case it shows up with a delay.
    let readbackOptions = NKRequestOptions(timeout: 120, queue: options.queue)
    for delay: UInt64 in [0, 1_000_000_000, 3_000_000_000] {
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }

        let (file, readError) = await transport.readFile(at: destinationUrl, options: readbackOptions)
        if readError == .success, let file {
            return (file, .success)
        }
    }

    logger.error("Could not read the assembled file back from the server.", [.url: destinationUrl])
    return (nil, .errorChunkMoveFile)
}
