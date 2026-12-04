//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import Foundation
import NextcloudKit

///
/// Copies made on the server (WebDAV `COPY`) for the Finder actions "Copy on Server", "Paste Here on Server" and
/// "Duplicate on Server".
///
/// A copy made with Finder's own Copy/Paste or Duplicate goes through this Mac: File Provider gives the extension no way
/// to tell that a new item is a copy, so an online-only original is downloaded first and the copy is then uploaded.
/// These actions ask the server to copy instead, so nothing is downloaded or uploaded, whatever the size.
///
/// Naming follows Finder: Duplicate creates "name copy.ext", "name copy 2.ext", …; Paste keeps the name and, when it is
/// taken, creates "name 2.ext", "name 3.ext", … (Finder's "Keep Both"). A name counts as taken when it exists on the
/// server (the copy is sent with `Overwrite: F`, so the server answers 412) or when a known item in the folder has the
/// same name ignoring case and Unicode normalisation, because the Mac could not show both.
///
public enum ServerCopy {
    public enum NamingStyle: Sendable {
        /// "name copy.ext", "name copy 2.ext", … (Finder's Duplicate).
        case duplicate
        /// "name.ext", then "name 2.ext", "name 3.ext", … (Finder's Paste with "Keep Both").
        case keepBoth
    }

    ///
    /// An item to copy, identified by its current location on the server.
    ///
    public struct Source: Sendable, Equatable {
        public var remotePath: String
        public var fileName: String
        public var directory: Bool

        public init(remotePath: String, fileName: String, directory: Bool) {
            self.remotePath = remotePath
            self.fileName = fileName
            self.directory = directory
        }

        init(metadata: SendableItemMetadata) {
            self.init(remotePath: metadata.remotePath(), fileName: metadata.fileName, directory: metadata.directory)
        }
    }

    ///
    /// One copy to make: `source` into the folder at `destinationServerUrl`.
    ///
    public struct Request: Sendable, Equatable {
        public var source: Source
        public var destinationServerUrl: String

        public init(source: Source, destinationServerUrl: String) {
            self.source = source
            self.destinationServerUrl = destinationServerUrl
        }
    }

    public struct Outcome: Sendable {
        /// The remote path of each copy that was made.
        public var createdRemotePaths: [String] = []
        /// The folders that received at least one copy.
        public var changedServerUrls: Set<String> = []
        /// Each source that could not be copied, with the reason.
        public var failures: [(fileName: String, error: ServerCopyError)] = []

        ///
        /// One error for the whole action, or `nil` when every copy was made.
        ///
        public var error: ServerCopyError? {
            guard let first = failures.first else {
                return nil
            }

            guard failures.count > 1 else {
                return first.error
            }

            return .several(fileNames: failures.map(\.fileName), firstReason: first.error.localizedDescription)
        }
    }

    /// After this many taken names the copy gives up instead of sending requests endlessly.
    static let maximumNameAttempts = 100

    /// The server copies a folder within one request, which can take long for big folders.
    static let requestTimeout: TimeInterval = 60 * 60

    ///
    /// Whether the item can be copied on the server: it exists there, outside the trash, and is not end-to-end encrypted
    /// (the server cannot make a usable copy of encrypted contents).
    ///
    static func canCopy(_ metadata: SendableItemMetadata) -> Bool {
        let syntheticContainers = [NSFileProviderItemIdentifier.rootContainer.rawValue, NSFileProviderItemIdentifier.trashContainer.rawValue]

        return !syntheticContainers.contains(metadata.ocId)
            && !metadata.isLockFileOfLocalOrigin
            && metadata.uploaded
            && !metadata.deleted
            && !metadata.isTrashed
            && !metadata.e2eEncrypted
    }

    ///
    /// Whether copies can be pasted into the item: a writable folder outside the trash that is not end-to-end encrypted.
    ///
    static func canPaste(into item: Item) -> Bool {
        item.itemIdentifier != .trashContainer
            && item.metadata.directory
            && !item.metadata.isTrashed
            && !item.metadata.e2eEncrypted
            && item.capabilities.contains(.allowsWriting)
    }

    ///
    /// Whether "Paste Here on Server" is offered on the item. A folder receives the copies itself; a file stands for the
    /// folder it is in, like Finder's Paste, which pastes into the open folder whatever is right-clicked. Whether that
    /// folder is writable is checked when the action runs.
    ///
    static func offersPaste(on item: Item) -> Bool {
        if item.metadata.directory {
            return canPaste(into: item)
        }

        return item.parentItemIdentifier != .trashContainer
            && !item.metadata.isTrashed
            && !item.metadata.e2eEncrypted
            && !item.metadata.isLockFileOfLocalOrigin
    }

    ///
    /// The name as the Mac compares it: Unicode-normalised and case-insensitive.
    ///
    static func comparableName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    ///
    /// The name to try for a copy, Finder style. `attempt` 0 is the first choice.
    ///
    static func candidateName(for name: String, isDirectory: Bool, style: NamingStyle, attempt: Int) -> String {
        let (base, pathExtension) = splitExtension(of: name, isDirectory: isDirectory)
        let suffix = switch style {
            case .duplicate:
                attempt == 0 ? " copy" : " copy \(attempt + 1)"
            case .keepBoth:
                attempt == 0 ? "" : " \(attempt + 1)"
        }

        return base + suffix + pathExtension
    }

    ///
    /// Split "photo.jpg" into ("photo", ".jpg"). Folders, names starting with a dot (".bashrc") and names ending with a
    /// dot keep the whole name as the base.
    ///
    static func splitExtension(of name: String, isDirectory: Bool) -> (base: String, pathExtension: String) {
        guard !isDirectory,
              let dot = name.lastIndex(of: "."),
              dot != name.startIndex,
              name.index(after: dot) != name.endIndex
        else {
            return (name, "")
        }

        return (String(name[..<dot]), String(name[dot...]))
    }

    ///
    /// Make the copies one after another. A failed copy does not stop the others.
    ///
    public static func perform(
        _ requests: [Request],
        style: NamingStyle,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        logger: FileProviderLogger,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> Outcome {
        var outcome = Outcome()

        for request in requests {
            do {
                let remotePath = try await copy(
                    request,
                    style: style,
                    account: account,
                    remoteInterface: remoteInterface,
                    dbManager: dbManager,
                    logger: logger,
                    taskHandler: taskHandler
                )
                outcome.createdRemotePaths.append(remotePath)
                outcome.changedServerUrls.insert(request.destinationServerUrl)
            } catch let error as ServerCopyError {
                logger.error("Server-side copy failed.", [.url: request.source.remotePath, .error: error.localizedDescription])
                outcome.failures.append((request.source.fileName, error))
            } catch {
                logger.error("Server-side copy failed.", [.url: request.source.remotePath, .error: error.localizedDescription])
                outcome.failures.append((request.source.fileName, .server(reason: error.localizedDescription)))
            }
        }

        return outcome
    }

    ///
    /// Copy one item and return the remote path of the copy.
    ///
    static func copy(
        _ request: Request,
        style: NamingStyle,
        account: Account,
        remoteInterface: RemoteInterface,
        dbManager: FilesDatabaseManager,
        logger: FileProviderLogger,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async throws -> String {
        let source = request.source
        let destinationServerUrl = request.destinationServerUrl
        let normalisedSource = source.remotePath.precomposedStringWithCanonicalMapping
        let normalisedDestination = destinationServerUrl.precomposedStringWithCanonicalMapping

        // A folder cannot be copied into itself or one of its own subfolders.
        if source.directory,
           normalisedDestination == normalisedSource || normalisedDestination.hasPrefix(normalisedSource + "/")
        {
            throw ServerCopyError.intoItself(fileName: source.fileName)
        }

        let takenNames = dbManager.serverCopyTakenNames(inServerUrl: destinationServerUrl)

        for attempt in 0 ..< maximumNameAttempts {
            let name = candidateName(for: source.fileName, isDirectory: source.directory, style: style, attempt: attempt)

            guard !takenNames.contains(comparableName(name)) else {
                continue
            }

            let destination = destinationServerUrl + "/" + name
            logger.info("Asking the server to copy an item.", [.url: source.remotePath, .name: name])

            let (_, _, error) = await remoteInterface.copy(
                remotePathSource: source.remotePath,
                remotePathDestination: destination,
                overwrite: false,
                account: account,
                options: NKRequestOptions(timeout: requestTimeout),
                taskHandler: taskHandler
            )

            if error == .success {
                logger.info("The server copied the item.", [.url: destination])
                return destination
            }

            if error.isPreconditionFailedError {
                logger.info("The name is already taken on the server, trying the next one.", [.url: destination])
                continue
            }

            if error.isNotFoundError {
                throw ServerCopyError.sourceMissing(fileName: source.fileName)
            }

            throw ServerCopyError.server(reason: error.errorDescription)
        }

        throw ServerCopyError.noFreeName(fileName: source.fileName)
    }
}
