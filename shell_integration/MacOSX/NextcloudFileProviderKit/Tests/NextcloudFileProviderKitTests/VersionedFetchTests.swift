//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
@testable import NextcloudKit
import Testing

///
/// macOS asks for a certain version when it downloads a file which has a resource fork.
///
extension BlockSyncTests {
    enum RequestedVersion: CaseIterable {
        case none, current, currentAfterRename, notKnownYet, older
    }

    @Test(arguments: RequestedVersion.allCases)
    func fetchOfAVersionIsRefusedOnlyWhenItIsNotTheCurrentOne(requested: RequestedVersion) async throws {
        let account = Account(user: UUID().uuidString, id: "id", serverUrl: "https://\(UUID().uuidString.lowercased()).example.invalid", password: "password")
        let domain = NSFileProviderDomain(identifier: .init(UUID().uuidString), displayName: "Version test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FilesDatabaseManager(account: account, databaseDirectory: directory, fileProviderDomainIdentifier: domain.identifier, log: FileProviderLogMock())
        let provider = FileProviderExtension(domain: domain, ncKit: NextcloudKit())
        defer { provider.invalidate() }
        provider.ncAccount = account
        provider.dbManager = manager

        // A link is made on this Mac, so the fetch succeeds without a server.
        var row = SendableItemMetadata(ocId: UUID().uuidString, fileName: "link", account: account)
        row.etag = "new"
        row.symlinkTarget = "target"
        try manager.insertForTesting(row)
        let current = Data("new".utf8)
        let version: NSFileProviderItemVersion? = switch requested {
            case .none: nil
            case .current: NSFileProviderItemVersion(contentVersion: current, metadataVersion: Data("new|".utf8))
            case .currentAfterRename: NSFileProviderItemVersion(contentVersion: current, metadataVersion: Data("other".utf8))
            case .notKnownYet: NSFileProviderItemVersion(contentVersion: NSFileProviderItemVersion.beforeFirstSyncComponent, metadataVersion: NSFileProviderItemVersion.beforeFirstSyncComponent)
            case .older: NSFileProviderItemVersion(contentVersion: Data("old".utf8), metadataVersion: Data("old|".utf8))
        }

        let (url, error): (URL?, NSError?) = await withCheckedContinuation { continuation in
            _ = provider.fetchContents(for: .init(row.ocId), version: version, request: NSFileProviderRequest()) { url, _, error in
                continuation.resume(returning: (url, error as NSError?))
            }
        }
        defer { url.map { try? FileManager.default.removeItem(at: $0) } }

        if requested == .older {
            #expect(url == nil)
            #expect(error?.domain == NSFileProviderErrorDomain)
            #expect(error?.code == NSFileProviderError.versionNoLongerAvailable.rawValue)
        } else {
            #expect(error == nil)
            #expect(url != nil)
        }
    }
}
