//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
import FileProvider
import Foundation
import NextcloudKit
import UniformTypeIdentifiers

///
/// Apps in folder mode.
///
/// The system hands an app (`.app`) to the file provider as an ordinary folder: the folder is created first and each
/// file inside it on its own, never the app as a whole. So an app is synced like any folder, file by file, and only
/// what WebDAV cannot keep is added: the executable bit and symbolic links. They are recorded in the app's
/// ``BundleManifest`` (`.nc-bundle.json` in the app's server folder, ``BundleManifest/layout`` `"folder"`).
///
/// - Symbolic links inside an app are not uploaded. They exist as database rows (``ItemMetadata/symlinkTarget``) and
///   as entries of the manifest, and a folder listing inside an app presents them again as symbolic link items.
/// - Executable files are marked ``ItemMetadata/isExecutable`` and presented with `.userExecutable`.
/// - Any other package the system sends the same way, as it does for some copies, is synced like an app, see
///   ``RealmPlainFolderPackage``.
/// - The manifest is rebuilt from the database a few seconds after the last change inside the app, see
///   ``FolderModeManifestWriter``, and is never shown in a folder listing.
///
public extension BundleSync {
    static let folderLayout = "folder"

    ///
    /// Whether a folder of this name is an app the system presents as a plain folder.
    ///
    static func isFolderModeAppName(_ name: String) -> Bool {
        let fileExtension = (name as NSString).pathExtension
        guard !fileExtension.isEmpty, let type = UTType(filenameExtension: fileExtension, conformingTo: .directory) else {
            return false
        }
        return type.conforms(to: .applicationBundle)
    }

    ///
    /// Whether the system holds a folder of this name as a package although its type is only a bundle, as for a
    /// `.framework`. While bundles sync it is presented as a package: presented as a folder, every reply about it is
    /// refused ("itemKindMismatch") and it is listed file by file, without its links.
    ///
    static func isPackageOfBundleTypeOnly(folderNamed name: String) -> Bool {
        let fileExtension = (name as NSString).pathExtension
        guard !fileExtension.isEmpty, let type = UTType(filenameExtension: fileExtension, conformingTo: .directory) else {
            return false
        }
        return type.conforms(to: .bundle) && !type.conforms(to: .package)
    }

    ///
    /// Whether a folder of this name is presented as a package by its name alone. Apps are left out: they are
    /// presented as plain folders, see ``isFolderModeAppName(_:)``.
    ///
    static func isPackageName(_ name: String) -> Bool {
        let fileExtension = (name as NSString).pathExtension
        guard !fileExtension.isEmpty, let type = UTType(filenameExtension: fileExtension, conformingTo: .directory) else {
            return false
        }
        return !type.conforms(to: .applicationBundle) && (type.conforms(to: .package) || type.conforms(to: .bundle))
    }

    ///
    /// Whether the system holds a server folder of this name as a package, as ``Item/contentType`` presents it. The
    /// system never lists what is inside a package, so nothing in there is part of its working set.
    ///
    /// - Parameters:
    ///   - isAppHeldAsPackage: Asked only for an app while apps sync folder by folder, see
    ///     ``FilesDatabaseManager/isAppHeldAsPackage(ocId:)``.
    ///   - isServerBundle: Asked only for a folder whose type is not a package while bundles sync: whether the server
    ///     folder carries the ``BundleMark``, see ``FilesDatabaseManager/isServerBundle(ocId:)``.
    ///   - isHeldAsPlainFolder: Asked only for a package by name while bundles sync, see
    ///     ``FilesDatabaseManager/isPackageHeldAsPlainFolder(ocId:)``.
    ///
    static func isPresentedAsPackage(folderNamed name: String, isAppHeldAsPackage: () -> Bool, isServerBundle: () -> Bool, isHeldAsPlainFolder: () -> Bool) -> Bool {
        let fileExtension = (name as NSString).pathExtension
        guard !fileExtension.isEmpty,
              let type = UTType(filenameExtension: fileExtension, conformingTo: .directory),
              type.conforms(to: .package) || (isEnabled && isPackageOfBundleTypeOnly(folderNamed: name))
        else {
            return isEnabled && !isFolderModeAppName(name) && isServerBundle()
        }

        if isEnabled, type.conforms(to: .applicationBundle) {
            return isAppHeldAsPackage()
        }

        return !(isEnabled && isHeldAsPlainFolder())
    }

    ///
    /// The server path of the outermost app, or package held as a plain folder, that `remotePath` is or is inside of,
    /// or `nil`.
    ///
    static func folderModeAppRoot(of remotePath: String, account: Account, dbManager: FilesDatabaseManager) -> String? {
        let filesUrl = account.davFilesUrl
        guard remotePath.hasPrefix(filesUrl + "/") else {
            return nil
        }
        var root = filesUrl
        for component in remotePath.dropFirst(filesUrl.count + 1).split(separator: "/", omittingEmptySubsequences: true) {
            root += "/" + component
            if isFolderModeAppName(String(component)) {
                return root
            }
            if isPackageName(String(component)),
               let ocId = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: root)?.ocId,
               dbManager.isPackageHeldAsPlainFolder(ocId: ocId)
            {
                return root
            }
        }
        return nil
    }

    ///
    /// The item identifier of the outermost app, or package held as a plain folder, that `remotePath` is or is inside
    /// of, or `nil`. An app the system holds as a package is uploaded as a whole and is left out.
    ///
    static func folderModeAppIdentifier(of remotePath: String, account: Account, dbManager: FilesDatabaseManager) -> String? {
        guard isEnabled,
              let root = folderModeAppRoot(of: remotePath, account: account, dbManager: dbManager),
              let ocId = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: root)?.ocId,
              !dbManager.isAppHeldAsPackage(ocId: ocId)
        else {
            return nil
        }
        return ocId
    }

    ///
    /// The path of `remotePath` relative to the app at `appRoot`, as used in the manifest; `"."` for the app itself.
    ///
    static func manifestPath(of remotePath: String, inAppRoot appRoot: String) -> String? {
        if remotePath == appRoot {
            return "."
        }
        guard remotePath.hasPrefix(appRoot + "/") else {
            return nil
        }
        return String(remotePath.dropFirst(appRoot.count + 1))
    }

    ///
    /// An identifier for a symbolic link that exists only in an app's manifest. It is derived from the link's place, so
    /// every listing presents a link under the same identifier.
    ///
    static func linkOcId(remotePath: String) -> String {
        // Hashed in one Unicode form, so "č" typed composed or decomposed gives the same identifier.
        let digest = SHA256.hash(data: Data(remotePath.precomposedStringWithCanonicalMapping.utf8)).map { String(format: "%02x", $0) }.joined()
        return "nc-link-" + digest.prefix(32)
    }

    ///
    /// The etag given to a symbolic link item. It changes with the target, so a changed link is reported as updated.
    ///
    static func linkEtag(target: String) -> String {
        "link-" + SHA256.hash(data: Data(target.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
    }

    ///
    /// A database row for a symbolic link inside an app.
    ///
    static func linkMetadata(ocId: String, fileName: String, target: String, serverUrl: String, date: Date, uploaded: Bool, account: Account) -> SendableItemMetadata {
        SendableItemMetadata(
            ocId: ocId,
            account: account.ncKitAccount,
            classFile: "",
            contentType: UTType.symbolicLink.identifier,
            creationDate: date,
            date: date,
            directory: false,
            e2eEncrypted: false,
            etag: linkEtag(target: target),
            fileId: "",
            fileName: fileName,
            fileNameView: fileName,
            ownerId: "",
            ownerDisplayName: "",
            path: "",
            serverUrl: serverUrl,
            size: 0,
            downloaded: true,
            uploaded: uploaded,
            urlBase: account.serverUrl,
            user: account.username,
            userId: account.id
        )
    }

    ///
    /// The manifest of a folder-mode app, rebuilt from the database rows of the items inside it.
    ///
    /// Only what a plain folder sync loses is recorded: the app itself, symbolic links and executable files. Rows of
    /// folders that were never listed say nothing about their contents, so for those the entries of `serverManifest`
    /// are kept.
    ///
    static func folderModeManifest(appRoot: String, rows: [SendableItemMetadata], rootRow: SendableItemMetadata?, serverManifest: BundleManifest?) -> BundleManifest {
        var known = [String: SendableItemMetadata]()
        for row in rows where !row.deleted && !row.isLockFileOfLocalOrigin && row.fileName != BundleManifest.fileName {
            guard let path = manifestPath(of: row.serverUrl + "/" + row.fileName, inAppRoot: appRoot) else {
                continue
            }
            // Links live only here; other items count once the server has them.
            guard row.symlinkTarget != nil || row.uploaded || row.directory else {
                continue
            }
            known[path] = row
        }

        // Folders whose children the database knows completely.
        var listed = Set<String>()
        if rootRow?.visitedDirectory ?? true {
            listed.insert(".")
        }
        for (path, row) in known where row.directory && row.visitedDirectory {
            listed.insert(path)
        }

        func parent(_ path: String) -> String {
            let components = path.split(separator: "/")
            return components.count <= 1 ? "." : components.dropLast().joined(separator: "/")
        }

        // A server entry stays unless the database knows its folder, or knows that a folder above it is gone.
        func keeps(_ path: String) -> Bool {
            if listed.contains(parent(path)) {
                return false
            }
            var current = parent(path)
            while current != "." {
                let up = parent(current)
                if listed.contains(up), known[current] == nil {
                    return false
                }
                current = up
            }
            return true
        }

        var entries = [String: BundleManifest.Entry]()
        for (path, entry) in serverManifest?.entries ?? [:] where path != "." && keeps(path) {
            entries[path] = entry
        }
        for (path, row) in known {
            if let target = row.symlinkTarget {
                entries[path] = BundleManifest.Entry(type: .link, mode: 0o755, target: target)
            } else if !row.directory, row.isExecutable {
                entries[path] = BundleManifest.Entry(type: .file, mode: 0o755)
            }
        }
        entries["."] = BundleManifest.Entry(type: .dir, mode: 0o755)

        var manifest = BundleManifest(entries: entries)
        manifest.layout = folderLayout
        return manifest
    }
}

// MARK: - Listing

///
/// What a folder listing inside a folder-mode app needs from the app's manifest.
///
struct FolderModeListing: Sendable {
    let appRoot: String
    let manifest: BundleManifest?
    ///
    /// Set when the manifest could not be read: such a listing must fail, as without the links it would delete them.
    ///
    var readError: NKError?

    ///
    /// - Returns: `nil` when `remotePath` is not inside an app.
    ///
    static func load(for remotePath: String, account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager) async -> FolderModeListing? {
        guard let appRoot = BundleSync.folderModeAppRoot(of: remotePath, account: account, dbManager: dbManager) else {
            return nil
        }
        var (manifest, error) = await FolderModeManifestCache.shared.read(appRoot: appRoot, account: account, remoteInterface: remoteInterface)
        guard error == .success else {
            return FolderModeListing(appRoot: appRoot, manifest: nil, readError: error)
        }
        if await FolderModeManifestWriter.shared.isPending(appRoot: appRoot) {
            // Local changes not written yet win, so a link just renamed or deleted here does not come back.
            let rows = dbManager.itemMetadatas(account: account.ncKitAccount, underServerUrl: appRoot)
            let rootRow = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: appRoot)
            manifest = BundleSync.folderModeManifest(appRoot: appRoot, rows: rows, rootRow: rootRow, serverManifest: manifest)
        }
        return FolderModeListing(appRoot: appRoot, manifest: manifest)
    }

    ///
    /// Leave out the manifest itself: inside the local app an extra file breaks the code seal.
    ///
    func filter(_ files: [NKFile]) -> [NKFile] {
        files.filter { !($0.fileName == BundleManifest.fileName && $0.serverUrl == appRoot) }
    }

    func decorate(_ metadata: inout SendableItemMetadata) {
        guard !metadata.directory, let path = BundleSync.manifestPath(of: metadata.serverUrl + "/" + metadata.fileName, inAppRoot: appRoot) else {
            return
        }
        if let entry = manifest?.entries[path], entry.type == .file {
            metadata.isExecutable = entry.mode & 0o111 != 0
        } else {
            metadata.isExecutable = false
        }
    }

    ///
    /// The symbolic links the manifest records directly inside `folder`, as rows. A link already in the database keeps
    /// its identifier, so a link renamed here is not presented as a new one.
    ///
    func links(in folder: String, folderDate: Date, account: Account, dbManager: FilesDatabaseManager) -> [SendableItemMetadata] {
        guard let manifest, let folderPath = BundleSync.manifestPath(of: folder, inAppRoot: appRoot) else {
            return []
        }
        let prefix = folderPath == "." ? "" : folderPath + "/"
        var links = [SendableItemMetadata]()
        for (path, entry) in manifest.entries where entry.type == .link {
            guard let target = entry.target, path.hasPrefix(prefix) else {
                continue
            }
            let name = String(path.dropFirst(prefix.count))
            guard !name.isEmpty, !name.contains("/") else {
                continue
            }
            let remotePath = folder + "/" + name
            let existing = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: remotePath)
            let ocId = existing.flatMap { $0.symlinkTarget != nil && !$0.deleted ? $0.ocId : nil } ?? BundleSync.linkOcId(remotePath: remotePath)
            var link = BundleSync.linkMetadata(ocId: ocId, fileName: name, target: target, serverUrl: folder, date: folderDate, uploaded: true, account: account)
            link.symlinkTarget = target
            if let existing, existing.ocId == ocId {
                link.keepDownloaded = existing.keepDownloaded
                link.date = existing.date
                link.creationDate = existing.creationDate
            }
            links.append(link)
        }
        return links.sorted { $0.fileName < $1.fileName }
    }
}

///
/// Manifests of folder-mode apps, read from the server at most every few seconds per app.
///
actor FolderModeManifestCache {
    static let shared = FolderModeManifestCache()

    private struct Cached {
        var manifest: BundleManifest?
        var read: ContinuousClock.Instant
    }

    private var cache = [String: Cached]()
    private let lifetime: Duration = .seconds(15)

    func read(appRoot: String, account: Account, remoteInterface: RemoteInterface) async -> (BundleManifest?, NKError) {
        if let cached = cache[appRoot], ContinuousClock.now - cached.read < lifetime {
            return (cached.manifest, .success)
        }
        let (manifest, error) = await BundleSync.readManifest(at: appRoot, account: account, remoteInterface: remoteInterface)
        if error == .success {
            cache[appRoot] = Cached(manifest: manifest, read: .now)
        }
        return (manifest, error)
    }

    func store(_ manifest: BundleManifest?, appRoot: String) {
        cache[appRoot] = Cached(manifest: manifest, read: .now)
    }

    func forget(appRoot: String) {
        cache[appRoot] = nil
    }

    func forgetAll() {
        cache.removeAll()
    }
}

// MARK: - Writing

///
/// Writes the manifest of a folder-mode app a few seconds after the last change inside it, so copying an app in writes
/// it a few times rather than once per file.
///
actor FolderModeManifestWriter {
    static let shared = FolderModeManifestWriter()

    nonisolated(unsafe) static var delay: Duration = .seconds(4)

    private struct Request {
        let account: Account
        let remoteInterface: RemoteInterface
        let dbManager: FilesDatabaseManager
        let log: any FileProviderLogging
    }

    private var waiting = [String: (task: Task<Void, Never>, request: Request)]()
    private var writing = Set<String>()
    private var dirty = [String: Request]()

    func schedule(appRoot: String, account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, log: any FileProviderLogging) {
        schedule(appRoot: appRoot, request: Request(account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log))
    }

    private func schedule(appRoot: String, request: Request) {
        guard !writing.contains(appRoot) else {
            dirty[appRoot] = request
            return
        }
        waiting[appRoot]?.task.cancel()
        let task = Task {
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled else {
                return
            }
            await self.run(appRoot: appRoot)
        }
        waiting[appRoot] = (task, request)
    }

    func isPending(appRoot: String) -> Bool {
        waiting[appRoot] != nil || writing.contains(appRoot) || dirty[appRoot] != nil
    }

    ///
    /// Write at once every manifest that is waiting, for tests.
    ///
    func flush() async {
        while let appRoot = waiting.keys.first {
            waiting[appRoot]?.task.cancel()
            await run(appRoot: appRoot)
        }
    }

    private func run(appRoot: String) async {
        guard let request = waiting.removeValue(forKey: appRoot)?.request else {
            return
        }
        writing.insert(appRoot)
        _ = await BundleSync.writeFolderModeManifest(appRoot: appRoot, account: request.account, remoteInterface: request.remoteInterface, dbManager: request.dbManager, log: request.log)
        writing.remove(appRoot)
        if let next = dirty.removeValue(forKey: appRoot) {
            schedule(appRoot: appRoot, request: next)
        }
    }
}

public extension BundleSync {
    ///
    /// Note a change inside a folder-mode app: its manifest is written a few seconds later.
    ///
    static func noteFolderModeChange(at remotePath: String, account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, log: any FileProviderLogging) async {
        guard let appRoot = folderModeAppRoot(of: remotePath, account: account, dbManager: dbManager), appRoot != remotePath else {
            return
        }
        await FolderModeManifestWriter.shared.schedule(appRoot: appRoot, account: account, remoteInterface: remoteInterface, dbManager: dbManager, log: log)
    }

    ///
    /// Rebuild the manifest of the app at `appRoot` from the database and upload it if it changed. Links written to it
    /// count as uploaded afterwards.
    ///
    @discardableResult
    static func writeFolderModeManifest(appRoot: String, account: Account, remoteInterface: RemoteInterface, dbManager: FilesDatabaseManager, log: any FileProviderLogging) async -> NKError {
        let logger = FileProviderLogger(category: "BundleSync", log: log)

        let (serverManifest, readError) = await FolderModeManifestCache.shared.read(appRoot: appRoot, account: account, remoteInterface: remoteInterface)
        guard readError == .success else {
            logger.error("Could not read the manifest of an app before writing it.", [.url: appRoot, .error: readError])
            return readError
        }

        let rows = dbManager.itemMetadatas(account: account.ncKitAccount, underServerUrl: appRoot)
        let rootRow = dbManager.itemMetadata(account: account.ncKitAccount, locatedAtRemoteUrl: appRoot)
        let manifest = folderModeManifest(appRoot: appRoot, rows: rows, rootRow: rootRow, serverManifest: serverManifest)

        if manifest != serverManifest {
            let manifestURL = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: manifestURL) }
            do {
                try manifest.encoded().write(to: manifestURL)
            } catch {
                return NKError(errorCode: NSURLErrorCannotWriteToFile, errorDescription: error.localizedDescription)
            }
            let (_, _, _, _, _, _, uploadError) = await remoteInterface.upload(remotePath: appRoot + "/" + BundleManifest.fileName, localPath: manifestURL.path, creationDate: nil, modificationDate: nil, account: account, options: .init(), requestHandler: { _ in }, taskHandler: { _ in }, progressHandler: { _ in })
            guard uploadError == .success else {
                logger.error("Could not upload the manifest of an app.", [.url: appRoot, .error: uploadError])
                await FolderModeManifestCache.shared.forget(appRoot: appRoot)
                return uploadError
            }
            let links = manifest.entries.values.filter { $0.type == .link }.count
            let executables = manifest.entries.values.filter { $0.type == .file }.count
            logger.info("Wrote the manifest of an app: \(links) links, \(executables) executable files.", [.url: appRoot])
        }
        await FolderModeManifestCache.shared.store(manifest, appRoot: appRoot)

        for var row in rows where row.symlinkTarget != nil && !row.uploaded && !row.deleted {
            guard let path = manifestPath(of: row.serverUrl + "/" + row.fileName, inAppRoot: appRoot), manifest.entries[path]?.target == row.symlinkTarget else {
                continue
            }
            row.uploaded = true
            row.status = Status.normal.rawValue
            dbManager.addItemMetadata(row)
        }
        return .success
    }
}
