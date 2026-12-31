//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import Alamofire
@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import Testing

extension BlockSyncTests {
    enum ProgressOperation: CaseIterable {
        case createFolder, moveFolder, lookUpMissingItem
    }

    ///
    /// Finder can go on showing the progress of an operation which ended without completing it.
    ///
    @Test("The progress of an operation without file data is complete when it ends", arguments: ProgressOperation.allCases, [true, false])
    func progressIsCompleteWhenOperationEnds(operation: ProgressOperation, serverAnswers: Bool) async throws {
        let host = "\(UUID().uuidString.lowercased()).example.invalid"
        let account = Account(user: "login", id: "user-id", serverUrl: "https://" + host, password: "test")
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Progress test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FilesDatabaseManager(account: account, databaseDirectory: directory, fileProviderDomainIdentifier: domain.identifier, log: FileProviderLogMock())
        let remote = NextcloudKit()
        let provider = FileProviderExtension(domain: domain, ncKit: remote)
        defer { provider.invalidate() }
        provider.ncAccount = account
        provider.dbManager = manager
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())

        var folder = SendableItemMetadata(ocId: "folder", fileName: "Old", account: account)
        folder.directory = true
        folder.contentType = "public.folder"
        folder.serverUrl = account.davFilesUrl
        folder.etag = "etag"
        folder.uploaded = true
        try manager.insertForTesting(folder)

        let body = Data("""
        <?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/remote.php/dav/files/user-id/New/</d:href><d:propstat><d:prop><d:getetag>"etag"</d:getetag><d:resourcetype><d:collection/></d:resourcetype><oc:id>created</oc:id><oc:fileid>1</oc:fileid><oc:permissions>RGDNVCK</oc:permissions></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
        """.utf8)
        let capabilities = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100,"message":"OK"},"data":{"version":{"string":"32.0.5","minor":0,"micro":5,"major":32},"capabilities":{}}}}"#.utf8)
        let capabilitiesURL = try #require(URL(string: account.serverUrl + "/ocs/v1.php/cloud/capabilities"))
        let newURL = try #require(URL(string: account.davFilesUrl + "/New"))
        let oldURL = try #require(URL(string: account.davFilesUrl + "/Old"))
        MockHTTPURLProtocol.setResponse(for: capabilitiesURL, statusCode: 200, body: capabilities)
        MockHTTPURLProtocol.setResponse(for: newURL, statusCode: serverAnswers ? 207 : 503, body: serverAnswers ? body : Data())
        MockHTTPURLProtocol.setResponse(for: oldURL, statusCode: serverAnswers ? 201 : 503, body: Data())
        defer {
            for url in [capabilitiesURL, newURL, oldURL] {
                MockHTTPURLProtocol.removeResponse(for: url)
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        let session = NKSession(
            nkCommonInstance: remote.nkCommonInstance,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id,
            password: account.password,
            account: account.ncKitAccount,
            userAgent: "FileProvider-test",
            groupIdentifier: "",
            httpMaximumConnectionsPerHost: 1,
            httpMaximumConnectionsPerHostInDownload: 1,
            httpMaximumConnectionsPerHostInUpload: 1,
            sessionDataOverride: Alamofire.Session(configuration: configuration)
        )
        remote.nkCommonInstance.nksessions = SynchronizedNKSessionArray([session])

        let request = NSFileProviderRequest()
        var progress: Progress?
        let error: (any Error)? = await withCheckedContinuation { continuation in
            switch operation {
                case .createFolder:
                    let item = MockFileProviderItem(identifier: .init("template"), filename: "New", isUploaded: true, contentType: .folder)
                    progress = provider.createItem(basedOn: item, fields: [], contents: nil, request: request) { _, _, _, error in
                        continuation.resume(returning: error)
                    }
                case .moveFolder:
                    let item = MockFileProviderItem(identifier: .init("folder"), filename: "New", isUploaded: true, contentType: .folder)
                    progress = provider.modifyItem(item, baseVersion: NSFileProviderItemVersion(), changedFields: [.filename], contents: nil, request: request) { _, _, _, error in
                        continuation.resume(returning: error)
                    }
                case .lookUpMissingItem:
                    progress = provider.item(for: .init("missing"), request: request) { _, error in
                        continuation.resume(returning: error)
                    }
            }
        }

        #expect((error == nil) == (serverAnswers && operation != .lookUpMissingItem), "\(String(describing: error))")
        if operation == .moveFolder {
            #expect(MockHTTPURLProtocol.requests(for: oldURL).map(\.httpMethod) == ["MOVE"])
        }
        #expect(progress?.isFinished == true)
        #expect(progress?.fractionCompleted == 1)
    }
}
