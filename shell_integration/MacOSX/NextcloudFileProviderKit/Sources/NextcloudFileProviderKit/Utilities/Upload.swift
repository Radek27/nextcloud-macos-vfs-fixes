//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import CryptoKit
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit
import RealmSwift

let defaultFileChunkSize = 104_857_600 // 100 MiB

/// The per-item prefix shared by every chunked-upload identifier for a given item, so stale chunk
/// bookkeeping from earlier versions of the same item can be swept without matching another item.
///
/// The identifier names a folder on the server and on disk, where a name may have at most 255 bytes. A long item
/// identifier (a file deep inside a bundle is identified by the bundle and its whole path) is therefore replaced
/// by its SHA-256, marked with a leading "s", which a hex encoding never contains.
func chunkUploadIdentifierPrefix(forItemWithIdentifier itemIdentifier: String) -> String {
    let bytes = Data(itemIdentifier.utf8)
    guard bytes.count <= maxHexEncodedItemIdentifierBytes else {
        return "s" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + "_"
    }
    return bytes.map { String(format: "%02x", $0) }.joined() + "_"
}

/// Longest item identifier, in bytes, kept readable in a chunk upload identifier.
let maxHexEncodedItemIdentifierBytes = 64

/// Derives a stable, *content-scoped* identifier for a chunked upload's server folder and its local
/// `RemoteFileChunk` bookkeeping.
///
/// The identity is `(item, size, modificationDate)`: the same content re-uploads under the same id,
/// so an interrupted transfer resumes and reuses the chunks already stored on the server. Any content
/// change yields a different id, so chunks from a previous version are never spliced into a different
/// one (see F3). The value is prefixed with an unambiguous encoding of the item id so stale sets
/// can be swept by prefix without collisions between identifiers such as `a` and `a_b`, or `a/b`
/// and `ab`.
///
/// When no modification date is available the content can't be bound to an id, so a per-attempt unique
/// id is used: this forgoes resume for that upload but never risks a bad splice. In the File Provider
/// model a real content change always bumps `contentModificationDate` (that is how the change was
/// detected), so equal `(size, modificationDate)` reliably means identical content.
///
/// `contentFingerprint` (see ``contentFingerprint(ofFileAt:)``) also binds the identifier to the bytes. Without it,
/// a file changed by a tool that keeps the old size and modification time (`cp -p`, `rsync -t`, `touch -r`) would
/// resume the old upload: the server would join the old chunks it already has with new ones from the changed file.
func chunkUploadIdentifier(
    forItemWithIdentifier itemIdentifier: String,
    fileSize: Int64,
    modificationDate: Date?,
    contentFingerprint: String? = nil
) -> String {
    let prefix = chunkUploadIdentifierPrefix(forItemWithIdentifier: itemIdentifier)

    guard let modificationDate else {
        return prefix + UUID().uuidString
    }

    let mtimeSeconds = Int64(modificationDate.timeIntervalSince1970.rounded())
    guard let contentFingerprint else {
        return "\(prefix)\(fileSize)_\(mtimeSeconds)"
    }
    return "\(prefix)\(fileSize)_\(mtimeSeconds)_\(contentFingerprint)"
}

/// A short SHA-256 of the file's content (32 hex characters), or `nil` if the file cannot be read or the task is
/// cancelled. Reads the whole file once; on a Mac with an SSD that takes seconds even for a file of many gigabytes,
/// far less than uploading it.
func contentFingerprint(ofFileAt path: String) -> String? {
    guard let handle = FileHandle(forReadingAtPath: path) else {
        return nil
    }
    defer { try? handle.close() }

    var hasher = SHA256()
    while true {
        if Task.isCancelled {
            return nil
        }

        let block: Data?
        do {
            block = try autoreleasepool { try handle.read(upToCount: 8 * 1024 * 1024) }
        } catch {
            return nil
        }
        // `read(upToCount:)` returns nil or empty data at the end of the file.
        guard let block, !block.isEmpty else {
            break
        }
        hasher.update(data: block)
    }

    return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
}

func upload(
    fileLocatedAt localFilePath: String,
    toRemotePath remotePath: String,
    usingRemoteInterface remoteInterface: RemoteInterface,
    withAccount account: Account,
    inChunksSized chunkSize: Int? = nil,
    forItemWithIdentifier itemIdentifier: String,
    dbManager: FilesDatabaseManager,
    creationDate: Date? = nil,
    modificationDate: Date? = nil,
    options: NKRequestOptions = .init(queue: .global(qos: .utility)),
    log: any FileProviderLogging,
    requestHandler: @escaping (UploadRequest) -> Void = { _ in },
    taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in },
    progressHandler: @escaping (Progress) -> Void = { _ in },
    chunkUploadCompleteHandler: @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
) async -> (
    ocId: String?,
    etag: String?,
    date: Date?,
    size: Int64?,
    remoteError: NKError
) {
    let uploadLogger = FileProviderLogger(category: "upload", log: log)

    let fileSize =
        (try? FileManager.default.attributesOfItem(atPath: localFilePath)[.size] as? Int64) ?? 0

    // Preconditions are about the uploaded file; on the queries below they would fail with 412.
    let queryHeaders = (options.customHeader ?? [:]).filter { header in
        !["if", "if-match", "if-none-match"].contains(header.key.lowercased())
    }
    let queryOptions = copyOfRequestOptions(options, customHeader: queryHeaders)

    // Pre-flight quota check: a depth-0 PROPFIND on the destination's parent picks up
    // the user-level quota plus any tighter per-folder quota (group folders, external
    // shares). Failing fast here keeps multi-GB chunked uploads from running for minutes
    // before being rejected by a final 507. See nextcloud/desktop#9598.

    if let lastSlash = remotePath.lastIndex(of: "/") {
        let parentRemotePath = String(remotePath[..<lastSlash])

        if !parentRemotePath.isEmpty {
            let (_, files, _, propfindError) = await remoteInterface.enumerate(remotePath: parentRemotePath, depth: .target, showHiddenFiles: true, includeHiddenFiles: [], requestBody: nil, account: account, options: queryOptions, taskHandler: { _ in })

            if propfindError == .success, let availableBytes = files.first?.quotaAvailableBytes, availableBytes >= 0, fileSize > availableBytes {
                uploadLogger.info("Refusing upload: file size \(fileSize) bytes exceeds available server quota of \(availableBytes) bytes.", [.url: remotePath])

                return (nil, nil, nil, nil, NKError(statusCode: 507, fallbackDescription: "Insufficient quota on the server."))
            } else if propfindError != .success {
                uploadLogger.info("Could not check available quota. Proceeding with upload anyway.", [.error: propfindError, .url: parentRemotePath])
            }
        }
    }

    let chunkSize = await {
        if let chunkSize {
            uploadLogger.info("Using provided chunkSize: \(chunkSize)")
            return chunkSize
        }

        let (_, capabilities, _, error) = await remoteInterface.currentCapabilities(account: account, options: queryOptions)

        guard error == .success,
              let capabilities,
              let serverChunkSize = capabilities.files?.chunkedUpload?.maxChunkSize,
              serverChunkSize > 0
        else {
            uploadLogger.info(
                """
                Received nil capabilities data.
                    Received error: \(error.errorDescription)
                    Capabilities nil: \(capabilities == nil ? "YES" : "NO")
                    (if capabilities are not nil the server may just not provide chunk size data).
                    Using default file chunk size: \(defaultFileChunkSize)
                """
            )
            return defaultFileChunkSize
        }
        uploadLogger.info(
            """
            Received file chunk size from server: \(serverChunkSize)
            """
        )
        return Int(serverChunkSize)
    }()

    guard fileSize > chunkSize else {
        let (_, ocId, etag, date, size, _, remoteError) = await remoteInterface.upload(
            remotePath: remotePath,
            localPath: localFilePath,
            creationDate: creationDate,
            modificationDate: modificationDate,
            account: account,
            options: options,
            requestHandler: requestHandler,
            taskHandler: taskHandler,
            progressHandler: progressHandler
        )

        return (ocId, etag, date as? Date, size, remoteError)
    }

    // Binds a resume to the exact content. If the file cannot be read for the fingerprint, do not resume at all
    // (a unique identifier): resuming without knowing the content could mix old and new chunks.
    let fingerprint = contentFingerprint(ofFileAt: localFilePath)
    let chunkUploadId = chunkUploadIdentifier(
        forItemWithIdentifier: itemIdentifier,
        fileSize: fileSize,
        modificationDate: fingerprint == nil ? nil : modificationDate,
        contentFingerprint: fingerprint
    )

    uploadLogger.info(
        """
        Performing chunked upload to \(remotePath)
            localFilePath: \(localFilePath)
            remoteChunkStoreFolderName: \(chunkUploadId)
            chunkSize: \(chunkSize)
        """
    )

    var completedChunksDirectory: URL?
    var shouldRemoveLocalChunkUpload = false
    defer {
        if shouldRemoveLocalChunkUpload {
            removeLocalChunkUpload(
                uploadIdentifier: chunkUploadId,
                chunksDirectory: completedChunksDirectory,
                usingRemoteInterface: remoteInterface,
                dbManager: dbManager,
                logger: uploadLogger
            )
        }
    }

    // A prior interrupted upload of different content has a different identifier. Remove its local
    // chunks and bookkeeping, while preserving the current identifier for a genuine resume. If local
    // removal fails, its rows remain so a later attempt can retry the cleanup; the exact-identifier
    // query below prevents those stale rows from being used for this upload.
    discardChunkUploads(
        forItemIdentifiers: [itemIdentifier],
        excluding: chunkUploadId,
        usingRemoteInterface: remoteInterface,
        dbManager: dbManager,
        logger: uploadLogger
    )

    setChunkUploadIdentifier(
        uploadIdentifier: chunkUploadId,
        itemIdentifier: itemIdentifier,
        dbManager: dbManager,
        logger: uploadLogger
    )

    let remainingChunks = dbManager
        .ncDatabase()
        .objects(RemoteFileChunk.self)
        .where { $0.remoteChunkStoreFolderName == chunkUploadId }
        .toUnmanagedResults()

    let (_, file, chunksDirectory, nkError) = await remoteInterface.chunkedUpload(
        localPath: localFilePath,
        remotePath: remotePath,
        remoteChunkStoreFolderName: chunkUploadId,
        chunkSize: chunkSize,
        remainingChunks: remainingChunks,
        creationDate: creationDate,
        modificationDate: modificationDate,
        account: account,
        options: options,
        currentNumChunksUpdateHandler: { _ in },
        chunkCounter: { currentChunk in
            uploadLogger.info(
                """
                \(localFilePath) current chunk: \(currentChunk)
                """
            )
        },
        log: log,
        chunkUploadStartHandler: { chunks in
            uploadLogger.info("\(localFilePath) chunked upload starting...")

            // Do not add chunks to database if we have done this already
            guard remainingChunks.isEmpty else { return }

            let db = dbManager.ncDatabase()
            do {
                try db.write { db.add(chunks.map { RemoteFileChunk(value: $0) }) }
            } catch {
                uploadLogger.error("Could not write chunks to db, won't be able to resume upload if transfer stops.")
            }
        },
        requestHandler: requestHandler,
        taskHandler: taskHandler,
        progressHandler: progressHandler,
        chunkUploadCompleteHandler: { chunk in
            uploadLogger.info(
                "\(localFilePath) chunk \(chunk.fileName) done"
            )
            let db = dbManager.ncDatabase()
            do {
                try db.write {
                    db
                        .objects(RemoteFileChunk.self)
                        .where {
                            $0.remoteChunkStoreFolderName == chunkUploadId &&
                                $0.fileName == chunk.fileName
                        }
                        .forEach { db.delete($0) }
                }
            } catch {
                uploadLogger.error("Could not delete chunks in db, won't resume upload correctly if transfer stops.", [.error: error])
            }

            chunkUploadCompleteHandler(chunk)
        }
    )

    completedChunksDirectory = chunksDirectory
    let chunkUploadCompleted = nkError == .success && file != nil
    let hasRemainingChunks = !dbManager
        .ncDatabase()
        .objects(RemoteFileChunk.self)
        .where { $0.remoteChunkStoreFolderName == chunkUploadId }
        .isEmpty
    // A resume reuses the stored chunk list. If that list cannot be used (chunk files missing, or it does not
    // match the file's chunk layout), it can never succeed, so discard the stored upload: the retry starts over.
    shouldRemoveLocalChunkUpload = chunkUploadCompleted || !hasRemainingChunks || nkError.mustRestartChunkedUpload

    if nkError == .success, file != nil {
        uploadLogger.info("File successfully uploaded in chunks.", [.url: remotePath])
    }

    return (file?.ocId, file?.etag, file?.date, file?.size, nkError)
}
