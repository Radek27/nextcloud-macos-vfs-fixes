//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
@preconcurrency import FileProvider
import Foundation
import NextcloudCapabilitiesKit
import NextcloudKit

func chunkedUploadRemotePathComponents(from remotePath: String) -> (serverUrl: String, destinationFileName: String)? {
    guard let separatorIndex = remotePath.lastIndex(of: "/") else {
        return nil
    }

    let destinationFileNameIndex = remotePath.index(after: separatorIndex)
    guard destinationFileNameIndex < remotePath.endIndex else {
        return nil
    }

    return (
        serverUrl: String(remotePath[..<separatorIndex]),
        destinationFileName: String(remotePath[destinationFileNameIndex...])
    )
}

extension NextcloudKit: RemoteInterface {
    public func setDelegate(_ delegate: any NextcloudKitDelegate) {
        setup(delegate: delegate)
    }

    public func file(withFileId fileId: String, account: Account) async -> (file: NKFile?, error: NKError) {
        let (_, file, _, error) = await getFileFromFileIdAsync(fileId: fileId, account: account.ncKitAccount)
        return (file, error)
    }

    public func createFolder(
        remotePath: String,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError) {
        await withCheckedContinuation { continuation in
            createFolder(
                serverUrlFileName: remotePath,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, ocId, date, _, error in
                continuation.resume(returning: (account, ocId, date as NSDate?, error))
            }
        }
    }

    public func upload(
        remotePath: String,
        localPath: String,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        requestHandler: @escaping (UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in },
        progressHandler: @escaping (Progress) -> Void = { _ in }
    ) async -> (
        account: String,
        ocId: String?,
        etag: String?,
        date: NSDate?,
        size: Int64,
        response: HTTPURLResponse?,
        remoteError: NKError
    ) {
        await withCheckedContinuation { continuation in
            upload(
                serverUrlFileName: remotePath,
                fileNameLocalPath: localPath,
                dateCreationFile: creationDate,
                dateModificationFile: modificationDate,
                account: account.ncKitAccount,
                options: options,
                requestHandler: requestHandler,
                taskHandler: taskHandler,
                progressHandler: progressHandler
            ) { account, response, nkError in
                let allHeaderFields = response?.response?.allHeaderFields
                let ocId = self.nkCommonInstance.findHeader("oc-fileid", allHeaderFields: allHeaderFields)
                let etag = self.nkCommonInstance.normalizedETag(self.nkCommonInstance.findHeader("oc-etag", allHeaderFields: allHeaderFields))
                let date = self.nkCommonInstance.findHeader("date", allHeaderFields: allHeaderFields)?.parsedDate(using: "EEE, dd MMM y HH:mm:ss zzz")

                // The size the server stored equals the bytes we sent, i.e. the local file's size.
                // Do NOT read it from the response's `Content-Length`: a successful Nextcloud/SabreDAV
                // PUT is `201 Created` with an empty body (`Content-Length: 0`), so that header is the
                // response body length, never the stored-file size. This mirrors the chunked path,
                // which likewise reports the local total on success.
                var size: Int64 = 0

                if nkError == .success {
                    size = (try? FileManager.default.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? 0
                }

                continuation.resume(returning: (
                    account,
                    ocId,
                    etag,
                    date as NSDate?,
                    size,
                    response?.response,
                    nkError
                ))
            }
        }
    }

    public func chunkedUpload(
        localPath: String,
        remotePath: String,
        remoteChunkStoreFolderName: String = UUID().uuidString,
        chunkSize: Int,
        remainingChunks: [RemoteFileChunk],
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        currentNumChunksUpdateHandler _: @escaping (_ num: Int) -> Void = { _ in },
        chunkCounter _: @escaping (_ counter: Int) -> Void = { _ in },
        log: any FileProviderLogging,
        chunkUploadStartHandler: @escaping (_ filesChunk: [RemoteFileChunk]) -> Void = { _ in },
        requestHandler: @escaping (_ request: UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (_ task: URLSessionTask) -> Void = { _ in },
        progressHandler: @escaping (Progress) -> Void = { _ in },
        chunkUploadCompleteHandler: @escaping (_ fileChunk: RemoteFileChunk) -> Void = { _ in }
    ) async -> (account: String, file: NKFile?, chunksDirectory: URL?, nkError: NKError) {
        let logger = FileProviderLogger(category: "NextcloudKit+RemoteInterface", log: log)

        guard let remotePathComponents = chunkedUploadRemotePathComponents(from: remotePath) else {
            return ("", nil, nil, .urlError)
        }
        let chunksOutputDirectoryUrl =
            FileManager.default.temporaryDirectory.appendingPathComponent(remoteChunkStoreFolderName)

        guard let nkSession = nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount) else {
            logger.error("No NextcloudKit session for the account. Cannot upload in chunks.")
            return ("", nil, nil, .urlError)
        }

        let serverUrl = remotePathComponents.serverUrl
        let chunkFolderUrl = nkSession.urlBase + "/" + nkSession.dav + "/uploads/" + nkSession.userId + "/"
            + remoteChunkStoreFolderName
        let destinationUrl = NKDav.homeURLString(urlBase: nkSession.urlBase, userId: nkSession.userId)
            + serverUrl.replacingOccurrences(
                of: NKDav.homeURLStringNoSlash(urlBase: nkSession.urlBase, userId: nkSession.userId), with: ""
            )
            + "/" + remotePathComponents.destinationFileName

        logger.info(
            """
            Beginning streaming chunked upload of: \(localPath)
                chunkFolderUrl: \(chunkFolderUrl)
                destinationUrl: \(destinationUrl)
                chunksDirectory: \(chunksOutputDirectoryUrl.path)
                date: \(modificationDate?.debugDescription ?? "")
                creationDate: \(creationDate?.debugDescription ?? "")
                remainingChunks: \(remainingChunks.count)
                chunkSize: \(chunkSize)
            """
        )

        // Writes one chunk at a time instead of copying the whole file first (StreamingChunkedUpload.swift).
        let (file, nkError) = await streamChunkedUpload(
            localPath: localPath,
            chunkFolderUrl: chunkFolderUrl,
            destinationUrl: destinationUrl,
            chunkSize: chunkSize,
            remainingChunks: remainingChunks.toNcKitChunks(),
            chunksDirectory: chunksOutputDirectoryUrl,
            creationDate: creationDate,
            modificationDate: modificationDate,
            options: options,
            transport: NextcloudKitChunkUploadTransport(kit: self, account: account.ncKitAccount),
            logger: logger,
            chunkUploadStartHandler: { chunks in
                chunkUploadStartHandler(
                    RemoteFileChunk.fromNcKitChunks(chunks, remoteChunkStoreFolderName: remoteChunkStoreFolderName)
                )
            },
            chunkUploadCompleteHandler: { chunk in
                chunkUploadCompleteHandler(
                    RemoteFileChunk(ncKitChunk: chunk, remoteChunkStoreFolderName: remoteChunkStoreFolderName)
                )
            },
            requestHandler: requestHandler,
            taskHandler: taskHandler,
            progressHandler: { totalBytes, uploadedBytes in
                let currentProgress = Progress(totalUnitCount: totalBytes)
                currentProgress.completedUnitCount = uploadedBytes
                progressHandler(currentProgress)
            }
        )

        return (account.ncKitAccount, file, chunksOutputDirectoryUrl, nkError)
    }

    public func removeLocalChunks(remoteChunkStoreFolderName: String) throws {
        let chunksDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(remoteChunkStoreFolderName, isDirectory: true)

        try removeChunksDirectory(at: chunksDirectory)
    }

    public func move(
        remotePathSource: String,
        remotePathDestination: String,
        overwrite: Bool,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        await withCheckedContinuation { continuation in
            moveFileOrFolder(
                serverUrlFileNameSource: remotePathSource,
                serverUrlFileNameDestination: remotePathDestination,
                overwrite: overwrite,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, data, error in
                continuation.resume(returning: (account, data?.data, error))
            }
        }
    }

    public func enumerate(
        remotePath: String,
        depth: EnumerateDepth,
        showHiddenFiles: Bool = false,
        includeHiddenFiles: [String] = [],
        requestBody: Data? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (
        account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError
    ) {
        await withCheckedContinuation { continuation in
            readFileOrFolder(
                serverUrlFileName: remotePath,
                depth: depth.rawValue,
                showHiddenFiles: showHiddenFiles,
                includeHiddenFiles: includeHiddenFiles,
                requestBody: requestBody,
                account: account.ncKitAccount,
                options: options,
                taskHandler: taskHandler
            ) { account, files, data, error in
                continuation.resume(returning: (account, files ?? [], data, error))
            }
        }
    }

    public func delete(
        remotePath: String,
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        await withCheckedContinuation { continuation in
            deleteFileOrFolder(
                serverUrlFileName: remotePath, account: account.ncKitAccount
            ) { account, response, error in
                continuation.resume(returning: (account, response?.response, error))
            }
        }
    }

    public func lockUnlockFile(serverUrlFileName: String, type: NKLockType?, shouldLock: Bool, account: Account, options: NKRequestOptions, taskHandler: @escaping (URLSessionTask) -> Void) async throws -> NKLock? {
        try await lockUnlockFile(serverUrlFileName: serverUrlFileName, type: type, shouldLock: shouldLock, account: account.ncKitAccount, options: options, taskHandler: taskHandler)
    }

    public func restoreFromTrash(
        filename: String,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (_ task: URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        let trashFileUrl = account.trashUrl + "/" + filename
        let recoverFileUrl = account.trashRestoreUrl + "/" + filename

        return await move(
            remotePathSource: trashFileUrl,
            remotePathDestination: recoverFileUrl,
            overwrite: true,
            account: account,
            options: options,
            taskHandler: taskHandler
        )
    }

    public func downloadThumbnail(
        url: URL,
        account: Account,
        options: NKRequestOptions,
        taskHandler: @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        await withCheckedContinuation { continuation in
            downloadPreview(
                url: url, account: account.ncKitAccount, options: options, taskHandler: taskHandler
            ) { account, data, error in
                continuation.resume(returning: (account, data?.data, error))
            }
        }
    }

    public func fetchCapabilities(
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (_ task: URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError) {
        let ncKitAccount = account.ncKitAccount
        await RetrievedCapabilitiesActor.shared.setOngoingFetch(
            forAccount: ncKitAccount, ongoing: true
        )
        let result = await withCheckedContinuation { continuation in
            getCapabilities(account: account.ncKitAccount, options: options, taskHandler: taskHandler) { account, capabilities, responseData, error in
                let capabilities: Capabilities? = {
                    guard let realData = responseData?.data else { return nil }
                    return Capabilities(data: realData)
                }()
                continuation.resume(returning: (account, capabilities, responseData?.data, error))
            }
        }
        await RetrievedCapabilitiesActor.shared.setOngoingFetch(
            forAccount: ncKitAccount, ongoing: false
        )
        if let capabilities = result.1 {
            await RetrievedCapabilitiesActor.shared.setCapabilities(
                forAccount: account.ncKitAccount, capabilities: capabilities
            )
        }
        return result
    }

    public func tryAuthenticationAttempt(
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (_ task: URLSessionTask) -> Void = { _ in }
    ) async -> AuthenticationAttemptResultState {
        // Test by trying to fetch user profile
        let (_, _, _, error) =
            await enumerate(remotePath: account.davFilesUrl + "/", depth: .target, account: account)

        if error != .success {
            nkLog(error: "Error in auth check: \(error.errorDescription)")
        }

        if error == .success {
            return .success
        } else if error.isCouldntConnectError {
            return .connectionError
        } else {
            return .authenticationError
        }
    }
}

/// The server requests of a streaming chunked upload, done with NextcloudKit.
struct NextcloudKitChunkUploadTransport: ChunkUploadTransport {
    let kit: NextcloudKit
    let account: String

    func ensureChunkFolder(
        at url: String, startFresh: Bool, options: NKRequestOptions
    ) async -> (created: Bool, error: NKError) {
        if startFresh {
            let deleteError = await kit.deleteFileOrFolderAsync(serverUrlFileName: url, account: account, options: options).error
            guard deleteError == .success || deleteError.errorCode == 404 else {
                return (false, deleteError)
            }
        } else {
            let readError = await kit.readFileOrFolderAsync(
                serverUrlFileName: url, depth: "0", account: account, options: options
            ).error

            guard readError.errorCode == 404 else {
                return (false, readError)
            }
        }

        let createError = await kit.createFolderAsync(serverUrlFileName: url, account: account, options: options).error
        return (createError == .success, createError)
    }

    func uploadChunk(
        from localPath: String,
        to url: String,
        options: NKRequestOptions,
        requestHandler: @escaping (UploadRequest) -> Void,
        taskHandler: @escaping (URLSessionTask) -> Void,
        progressHandler: @escaping (_ bytesSent: Int64) -> Void
    ) async -> NKError {
        await kit.uploadAsync(
            serverUrlFileName: url,
            fileNameLocalPath: localPath,
            account: account,
            options: options,
            requestHandler: requestHandler,
            taskHandler: taskHandler,
            progressHandler: { progress in progressHandler(progress.completedUnitCount) }
        ).error
    }

    func assembleChunks(
        from sourceUrl: String,
        to destinationUrl: String,
        fileSize: Int64,
        options: NKRequestOptions
    ) async -> (file: NKFile?, error: NKError) {
        let result = await kit.moveFileOrFolderAsync(
            serverUrlFileNameSource: sourceUrl,
            serverUrlFileNameDestination: destinationUrl,
            // NextcloudKit sets the `Overwrite` header itself, from this parameter.
            overwrite: options.customHeader?["Overwrite"] != "F",
            account: account,
            options: options
        )

        guard result.error == .success else {
            return (nil, result.error)
        }

        // A successful assembly MOVE returns the new file's OC-FileID and OC-ETag, like a PUT does.
        let common = kit.nkCommonInstance
        let headers = result.responseData?.response?.allHeaderFields
        guard let ocId = common.findHeader("oc-fileid", allHeaderFields: headers) else {
            return (nil, .success)
        }

        let etag = common.normalizedETag(
            common.findHeader("oc-etag", allHeaderFields: headers) ?? common.findHeader("etag", allHeaderFields: headers)
        ) ?? ""
        let date = common.findHeader("date", allHeaderFields: headers)?
            .parsedDate(using: "EEE, dd MMM y HH:mm:ss zzz") ?? Date()
        let separator = destinationUrl.lastIndex(of: "/") ?? destinationUrl.endIndex
        let fileName = separator < destinationUrl.endIndex
            ? String(destinationUrl[destinationUrl.index(after: separator)...])
            : destinationUrl

        let file = NKFile(
            account: account,
            date: date,
            etag: etag,
            fileName: fileName,
            ocId: ocId,
            size: fileSize,
            serverUrl: String(destinationUrl[..<separator])
        )
        return (file, .success)
    }

    func readFile(at url: String, options: NKRequestOptions) async -> (file: NKFile?, error: NKError) {
        let result = await kit.readFileOrFolderAsync(serverUrlFileName: url, depth: "0", account: account, options: options)
        return (result.files?.first, result.error)
    }

    func listChunks(in folderUrl: String, options: NKRequestOptions) async -> [String: Int64]? {
        // NextcloudKit's file list takes sizes from `oc:size`, which chunk files in the uploads folder do not have
        // (all sizes came back wrong in P23). Ask for `getcontentlength` and read the reply here.
        let body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:getcontentlength/><d:resourcetype/></d:prop></d:propfind>
        """
        let result = await kit.readFileOrFolderAsync(
            serverUrlFileName: folderUrl, depth: "1", requestBody: body.data(using: .utf8), account: account, options: options
        )
        guard result.error == .success, let data = result.responseData?.data else {
            return nil
        }
        return ChunkListingParser.parse(data)
    }
}

/// Reads chunk names and sizes from a PROPFIND reply (`d:href` + `d:getcontentlength`). Folders are skipped.
final class ChunkListingParser: NSObject, XMLParserDelegate {
    private var chunks: [String: Int64] = [:]
    private var href = ""
    private var length: Int64?
    private var isCollection = false
    private var text = ""

    static func parse(_ data: Data) -> [String: Int64]? {
        let delegate = ChunkListingParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        return parser.parse() ? delegate.chunks : nil
    }

    func parser(
        _: XMLParser, didStartElement elementName: String, namespaceURI _: String?, qualifiedName _: String?,
        attributes _: [String: String] = [:]
    ) {
        text = ""
        switch elementName {
        case "response":
            href = ""
            length = nil
            isCollection = false
        case "collection":
            isCollection = true
        default:
            break
        }
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_: XMLParser, didEndElement elementName: String, namespaceURI _: String?, qualifiedName _: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "href":
            href = value
        case "getcontentlength":
            if let size = Int64(value) {
                length = size
            }
        case "response":
            let trimmed = href.hasSuffix("/") ? String(href.dropLast()) : href
            let name = (trimmed as NSString).lastPathComponent.removingPercentEncoding ?? ""
            if !isCollection, !name.isEmpty, let length {
                chunks[name] = length
            }
        default:
            break
        }
        text = ""
    }
}
