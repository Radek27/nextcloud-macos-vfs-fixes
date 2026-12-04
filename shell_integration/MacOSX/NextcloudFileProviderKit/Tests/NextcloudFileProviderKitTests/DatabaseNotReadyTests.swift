//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing
import UniformTypeIdentifiers

///
/// Coverage for requests which arrive after the account is known but before its database is open.
///
/// Opening a large database takes long enough that the system sends many requests meanwhile. They must be refused with an error the system retries once the setup reports `.notAuthenticated` as resolved, not with `.cannotSynchronize`, which it does not retry until the item changes again.
///
@Suite("Requests before the database is open", .serialized)
struct DatabaseNotReadyTests {
    init() {
        UserDefaults.standard.removeObject(forKey: "blockSync")
    }

    ///
    /// An extension whose account is set up but whose database is not open yet.
    ///
    private func makeExtension() -> FileProviderExtension {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(UUID().uuidString), displayName: "Test")
        let provider = FileProviderExtension(domain: domain)
        provider.ncAccount = Account(user: "user", id: "user", serverUrl: "https://example.invalid", password: "test")
        provider.ignoredFiles = IgnoredFilesMatcher(ignoreList: [], log: FileProviderLogMock())
        return provider
    }

    private final class StubItem: NSObject, NSFileProviderItem {
        var itemIdentifier: NSFileProviderItemIdentifier {
            NSFileProviderItemIdentifier("stub")
        }

        var parentItemIdentifier: NSFileProviderItemIdentifier {
            .rootContainer
        }

        var filename: String {
            "stub.txt"
        }

        var contentType: UTType {
            .plainText
        }
    }

    @Test("Creating an item is refused as not yet authenticated")
    func createItem() async {
        let provider = makeExtension()
        defer { provider.invalidate() }

        let error = await withCheckedContinuation { continuation in
            _ = provider.createItem(basedOn: StubItem(), fields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Modifying an item is refused as not yet authenticated")
    func modifyItem() async {
        let provider = makeExtension()
        defer { provider.invalidate() }

        let error = await withCheckedContinuation { continuation in
            _ = provider.modifyItem(StubItem(), baseVersion: NSFileProviderItemVersion(), changedFields: [], contents: nil, request: NSFileProviderRequest()) { _, _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Deleting an item is refused as not yet authenticated")
    func deleteItem() async {
        let provider = makeExtension()
        defer { provider.invalidate() }

        let error = await withCheckedContinuation { continuation in
            _ = provider.deleteItem(identifier: NSFileProviderItemIdentifier("stub"), baseVersion: NSFileProviderItemVersion(), request: NSFileProviderRequest()) { error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Fetching contents is refused as not yet authenticated")
    func fetchContents() async {
        let provider = makeExtension()
        defer { provider.invalidate() }

        let error = await withCheckedContinuation { continuation in
            _ = provider.fetchContents(for: NSFileProviderItemIdentifier("stub"), version: nil, request: NSFileProviderRequest()) { _, _, error in
                continuation.resume(returning: error)
            }
        }

        #expect((error as? NSFileProviderError)?.code == .notAuthenticated)
    }

    @Test("Providing the working-set enumerator is refused as not yet authenticated")
    func workingSetEnumerator() {
        let provider = makeExtension()
        defer { provider.invalidate() }

        #expect {
            _ = try provider.enumerator(for: .workingSet, request: NSFileProviderRequest())
        } throws: { error in
            (error as? NSFileProviderError)?.code == .notAuthenticated
        }
    }
}
