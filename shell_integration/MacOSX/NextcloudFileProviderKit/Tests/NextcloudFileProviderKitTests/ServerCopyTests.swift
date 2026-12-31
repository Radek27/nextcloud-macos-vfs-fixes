//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import TestInterface
import Testing

///
/// "Copy on Server", "Paste Here on Server" and "Duplicate on Server": naming, conflicts, failures and the clipboard.
///
@Suite("Server-side copy", .serialized)
struct ServerCopyTests {
    private let account = Account(user: "copyUser", id: "copyUserId", serverUrl: "https://copy.invalid", password: "password")
    private let rootItem: MockRemoteItem
    private let remoteInterface: MockRemoteInterface
    private let dbManager: FilesDatabaseManager
    private let logger = FileProviderLogger(category: "ServerCopyTests", log: FileProviderLogMock())

    init() throws {
        rootItem = MockRemoteItem.rootItem(account: account)
        remoteInterface = MockRemoteInterface(account: account, rootItem: rootItem)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        dbManager = FilesDatabaseManager(
            account: account,
            databaseDirectory: directory,
            fileProviderDomainIdentifier: NSFileProviderDomainIdentifier(UUID().uuidString),
            log: FileProviderLogMock()
        )
    }

    // MARK: - Helpers

    @discardableResult
    private func addRemote(_ name: String, in parent: MockRemoteItem? = nil, directory: Bool = false, data: String? = nil) -> MockRemoteItem {
        let parent = parent ?? rootItem
        let item = MockRemoteItem(
            identifier: UUID().uuidString,
            name: name,
            remotePath: parent.remotePath + "/" + name,
            directory: directory,
            data: data.map { Data($0.utf8) },
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        item.parent = parent
        parent.children.append(item)
        return item
    }

    private func childNames(of item: MockRemoteItem) -> [String] {
        item.children.map(\.name).sorted()
    }

    private func source(_ item: MockRemoteItem) -> ServerCopy.Source {
        ServerCopy.Source(remotePath: item.remotePath, fileName: item.name, directory: item.directory)
    }

    private func perform(_ requests: [ServerCopy.Request], style: ServerCopy.NamingStyle) async -> ServerCopy.Outcome {
        await ServerCopy.perform(requests, style: style, account: account, remoteInterface: remoteInterface, dbManager: dbManager, logger: logger)
    }

    // MARK: - Naming

    @Test(arguments: [
        ("photo.jpg", false, 0, "photo copy.jpg"),
        ("photo.jpg", false, 1, "photo copy 2.jpg"),
        ("archive.tar.gz", false, 0, "archive.tar copy.gz"),
        ("Docs.v2", true, 0, "Docs.v2 copy"),
        (".bashrc", false, 0, ".bashrc copy"),
        ("ends with dot.", false, 0, "ends with dot. copy"),
        ("README", false, 2, "README copy 3"),
    ])
    func duplicateNamesFollowFinder(name: String, isDirectory: Bool, attempt: Int, expected: String) {
        #expect(ServerCopy.candidateName(for: name, isDirectory: isDirectory, style: .duplicate, attempt: attempt) == expected)
    }

    @Test(arguments: [
        ("photo.jpg", false, 0, "photo.jpg"),
        ("photo.jpg", false, 1, "photo 2.jpg"),
        ("photo.jpg", false, 2, "photo 3.jpg"),
        ("Folder.app", true, 1, "Folder.app 2"),
    ])
    func pasteNamesFollowFinderKeepBoth(name: String, isDirectory: Bool, attempt: Int, expected: String) {
        #expect(ServerCopy.candidateName(for: name, isDirectory: isDirectory, style: .keepBoth, attempt: attempt) == expected)
    }

    // MARK: - Copies on the server

    @Test func duplicatePicksTheNextFreeNameOnTheServer() async {
        let file = addRemote("report.txt", data: "contents")
        addRemote("report copy.txt")
        let request = ServerCopy.Request(source: source(file), destinationServerUrl: account.davFilesUrl)

        let outcome = await perform([request], style: .duplicate)

        #expect(outcome.error == nil)
        #expect(outcome.createdRemotePaths == [account.davFilesUrl + "/report copy 2.txt"])
        #expect(outcome.changedServerUrls == [account.davFilesUrl])
        #expect(childNames(of: rootItem) == ["report copy 2.txt", "report copy.txt", "report.txt"])
        #expect(rootItem.children.first { $0.name == "report copy 2.txt" }?.data == Data("contents".utf8))
    }

    @Test func pasteKeepsTheNameAndThenNumbersFurtherCopies() async {
        let file = addRemote("plan.pdf")
        let target = addRemote("Target", directory: true)
        let request = ServerCopy.Request(source: source(file), destinationServerUrl: target.remotePath)

        let first = await perform([request], style: .keepBoth)
        let second = await perform([request], style: .keepBoth)

        #expect(first.error == nil && second.error == nil)
        #expect(childNames(of: target) == ["plan 2.pdf", "plan.pdf"])
        #expect(childNames(of: rootItem) == ["Target", "plan.pdf"], "The original stays where it was.")
    }

    @Test func folderCopyIncludesItsContents() async {
        let folder = addRemote("Photos", directory: true)
        let album = addRemote("2026", in: folder, directory: true)
        addRemote("a.jpg", in: album)
        let request = ServerCopy.Request(source: source(folder), destinationServerUrl: account.davFilesUrl)

        let outcome = await perform([request], style: .duplicate)

        #expect(outcome.error == nil)
        let copy = rootItem.children.first { $0.name == "Photos copy" }
        #expect(copy?.children.first?.name == "2026")
        #expect(copy?.children.first?.children.first?.name == "a.jpg")
        #expect(copy?.children.first?.children.first?.remotePath == account.davFilesUrl + "/Photos copy/2026/a.jpg")
    }

    @Test func nameThatDiffersOnlyInCaseFromAKnownItemIsSkipped() async {
        // The server has no "Report.txt" in Target, but the Mac knows one there; the Mac could not show both.
        let file = addRemote("report.txt")
        let target = addRemote("Target", directory: true)
        var known = SendableItemMetadata(ocId: "known", fileName: "Report.txt", account: account)
        known.serverUrl = target.remotePath
        dbManager.addItemMetadata(known)
        let request = ServerCopy.Request(source: source(file), destinationServerUrl: target.remotePath)

        let outcome = await perform([request], style: .keepBoth)

        #expect(outcome.error == nil)
        #expect(childNames(of: target) == ["report 2.txt"])
    }

    @Test func folderIsNotCopiedIntoItselfOrItsSubfolder() async {
        let folder = addRemote("Projects", directory: true)
        let subfolder = addRemote("Old", in: folder, directory: true)

        for destination in [folder.remotePath, subfolder.remotePath] {
            let outcome = await perform([ServerCopy.Request(source: source(folder), destinationServerUrl: destination)], style: .keepBoth)
            #expect(outcome.error == .intoItself(fileName: "Projects"))
        }

        #expect(childNames(of: folder) == ["Old"])
        #expect(subfolder.children.isEmpty)
    }

    @Test func folderWhoseNameOnlyStartsLikeTheSourceIsAValidDestination() async {
        let folder = addRemote("Projects", directory: true)
        let sibling = addRemote("Projects 2026", directory: true)

        let outcome = await perform([ServerCopy.Request(source: source(folder), destinationServerUrl: sibling.remotePath)], style: .keepBoth)

        #expect(outcome.error == nil)
        #expect(childNames(of: sibling) == ["Projects"])
    }

    @Test func missingSourceFailsWithoutStoppingTheOthers() async {
        let kept = addRemote("kept.txt")
        let gone = ServerCopy.Source(remotePath: account.davFilesUrl + "/gone.txt", fileName: "gone.txt", directory: false)
        let requests = [
            ServerCopy.Request(source: gone, destinationServerUrl: account.davFilesUrl),
            ServerCopy.Request(source: source(kept), destinationServerUrl: account.davFilesUrl),
        ]

        let outcome = await perform(requests, style: .duplicate)

        #expect(outcome.error == .sourceMissing(fileName: "gone.txt"))
        #expect(outcome.createdRemotePaths == [account.davFilesUrl + "/kept copy.txt"])
    }

    @Test func severalFailuresAreReportedTogether() async {
        let missing = ["a.txt", "b.txt"].map {
            ServerCopy.Request(
                source: ServerCopy.Source(remotePath: account.davFilesUrl + "/" + $0, fileName: $0, directory: false),
                destinationServerUrl: account.davFilesUrl
            )
        }

        let outcome = await perform(missing, style: .duplicate)

        guard case let .several(fileNames, _) = outcome.error else {
            Issue.record("Expected one error naming both items, got \(String(describing: outcome.error)).")
            return
        }

        #expect(fileNames == ["a.txt", "b.txt"])
        #expect(outcome.changedServerUrls.isEmpty)
    }

    @Test func serverErrorIsReported() async {
        let file = addRemote("file.txt")
        let request = ServerCopy.Request(source: source(file), destinationServerUrl: account.davFilesUrl + "/does-not-exist")

        let outcome = await perform([request], style: .keepBoth)

        guard case .server = outcome.error else {
            Issue.record("Expected a server error, got \(String(describing: outcome.error)).")
            return
        }
    }

    @Test func givesUpAfterTheMaximumNumberOfTakenNames() async {
        let file = addRemote("busy.txt")

        for attempt in 0 ..< ServerCopy.maximumNameAttempts {
            addRemote(ServerCopy.candidateName(for: "busy.txt", isDirectory: false, style: .duplicate, attempt: attempt))
        }

        let outcome = await perform([ServerCopy.Request(source: source(file), destinationServerUrl: account.davFilesUrl)], style: .duplicate)

        #expect(outcome.error == .noFreeName(fileName: "busy.txt"))
    }

    // MARK: - Clipboard

    @Test func clipboardSurvivesASaveAndLoad() throws {
        let store = try TemporaryDefaults()
        defer { store.remove() }
        let defaults = store.defaults
        let clipboard = ServerCopyClipboard(
            domainIdentifier: "domain",
            entries: [.init(ocId: "1", remotePath: account.davFilesUrl + "/a", fileName: "a", directory: true)]
        )

        #expect(ServerCopyClipboard.load(from: defaults) == nil)
        try clipboard.save(to: defaults)
        #expect(ServerCopyClipboard.load(from: defaults) == clipboard)
    }

    @Test func pasteUsesTheItemsCurrentLocation() {
        // Copied from the root, then moved into "Archive" before pasting.
        var moved = SendableItemMetadata(ocId: "moved", fileName: "renamed.txt", account: account)
        moved.serverUrl = account.davFilesUrl + "/Archive"
        dbManager.addItemMetadata(moved)
        let clipboard = ServerCopyClipboard(domainIdentifier: "domain", entries: [
            .init(ocId: "moved", remotePath: account.davFilesUrl + "/old.txt", fileName: "old.txt", directory: false),
            .init(ocId: "unknown", remotePath: account.davFilesUrl + "/other.txt", fileName: "other.txt", directory: false),
        ])

        let requests = clipboard.requests(pastingInto: account.davFilesUrl + "/Target", dbManager: dbManager)

        #expect(requests.map(\.source.remotePath) == [account.davFilesUrl + "/Archive/renamed.txt", account.davFilesUrl + "/other.txt"])
        #expect(requests.map(\.source.fileName) == ["renamed.txt", "other.txt"])
        #expect(requests.allSatisfy { $0.destinationServerUrl == account.davFilesUrl + "/Target" })
    }

    // MARK: - Which items offer the actions

    @Test func onlyItemsThatExistOnTheServerCanBeCopied() {
        var file = SendableItemMetadata(ocId: "file", fileName: "file.txt", account: account)
        file.uploaded = true
        #expect(ServerCopy.canCopy(file))

        var notUploaded = file
        notUploaded.uploaded = false
        var encrypted = file
        encrypted.e2eEncrypted = true
        var lockFile = file
        lockFile.isLockFileOfLocalOrigin = true
        var root = file
        root.ocId = NSFileProviderItemIdentifier.rootContainer.rawValue

        for metadata in [notUploaded, encrypted, lockFile, root] {
            #expect(!ServerCopy.canCopy(metadata))
        }
    }

    @Test func onlyWritableFoldersAcceptAPaste() {
        func item(directory: Bool, permissions: String) -> Item {
            var metadata = SendableItemMetadata(ocId: UUID().uuidString, fileName: "x", account: account)
            metadata.directory = directory
            metadata.permissions = permissions
            return Item(metadata: metadata, parentItemIdentifier: .rootContainer, account: account, remoteInterface: remoteInterface, dbManager: dbManager)
        }

        #expect(ServerCopy.canPaste(into: item(directory: true, permissions: "RGDNVCK")))
        #expect(!ServerCopy.canPaste(into: item(directory: true, permissions: "RGD")), "No permission to add items.")
        #expect(!ServerCopy.canPaste(into: item(directory: false, permissions: "RGDNVW")))
    }

    /// Right-clicking a file offers Paste for its folder, like Finder; a folder offers it only when writable.
    @Test func pasteIsOfferedOnFilesForTheirFolder() {
        func item(directory: Bool, permissions: String = "RGDNVW", parent: NSFileProviderItemIdentifier = .rootContainer, configure: (inout SendableItemMetadata) -> Void = { _ in }) -> Item {
            var metadata = SendableItemMetadata(ocId: UUID().uuidString, fileName: "x", account: account)
            metadata.directory = directory
            metadata.permissions = permissions
            configure(&metadata)
            return Item(metadata: metadata, parentItemIdentifier: parent, account: account, remoteInterface: remoteInterface, dbManager: dbManager)
        }

        #expect(ServerCopy.offersPaste(on: item(directory: false)))
        #expect(ServerCopy.offersPaste(on: item(directory: false, permissions: "RG")), "The folder's permissions are checked when pasting.")
        #expect(ServerCopy.offersPaste(on: item(directory: true, permissions: "RGDNVCK")))
        #expect(!ServerCopy.offersPaste(on: item(directory: true, permissions: "RGD")))
        #expect(!ServerCopy.offersPaste(on: item(directory: false, parent: .trashContainer)))
        #expect(!ServerCopy.offersPaste(on: item(directory: false) { $0.e2eEncrypted = true }))
        #expect(!ServerCopy.offersPaste(on: item(directory: false) { $0.isLockFileOfLocalOrigin = true }))
    }

    // MARK: - Refreshing Finder

    @Test func onlyListedFoldersNeedReporting() {
        var listed = SendableItemMetadata(ocId: "listed", fileName: "Listed", account: account)
        listed.directory = true
        listed.visitedDirectory = true
        var unlisted = SendableItemMetadata(ocId: "unlisted", fileName: "Unlisted", account: account)
        unlisted.directory = true
        dbManager.addItemMetadata(listed)
        dbManager.addItemMetadata(unlisted)

        #expect(dbManager.serverCopyVisitedFolderOcId(atRemotePath: account.davFilesUrl + "/Listed", account: account) == "listed")
        #expect(dbManager.serverCopyVisitedFolderOcId(atRemotePath: account.davFilesUrl + "/Unlisted", account: account) == nil)
        #expect(dbManager.serverCopyVisitedFolderOcId(atRemotePath: account.davFilesUrl + "/Missing", account: account) == nil)
    }
}
