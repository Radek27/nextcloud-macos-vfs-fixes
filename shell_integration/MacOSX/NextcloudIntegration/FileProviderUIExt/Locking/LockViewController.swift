//
//  LockViewController.swift
//  FileProviderUIExt
//
//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later
//

import AppKit
import FileProvider
import NextcloudCapabilitiesKit
import NextcloudFileProviderKit
import NextcloudKit
import OSLog
import QuickLookThumbnailing

class LockViewController: NSViewController {
    let itemIdentifiers: [NSFileProviderItemIdentifier]
    let locking: Bool
    let log: any FileProviderLogging
    let logger: FileProviderLogger
    let serviceResolver: ServiceResolver

    @IBOutlet weak var fileNameIcon: NSImageView!
    @IBOutlet weak var fileNameLabel: NSTextField!
    @IBOutlet weak var descriptionLabel: NSTextField!
    @IBOutlet weak var closeButton: NSButton!
    @IBOutlet weak var loadingIndicator: NSProgressIndicator!
    @IBOutlet weak var warnImage: NSImageView!

    /// The web interface page of the file, offered when the server refuses to unlock it.
    private var browserUrl: URL?

    public override var nibName: NSNib.Name? {
        return NSNib.Name(self.className)
    }

    var actionViewController: DocumentActionViewController! {
        return parent as? DocumentActionViewController
    }

    init(_ itemIdentifiers: [NSFileProviderItemIdentifier], locking: Bool, serviceResolver: ServiceResolver, log: any FileProviderLogging) {
        self.itemIdentifiers = itemIdentifiers
        self.locking = locking
        self.log = log
        self.logger = FileProviderLogger(category: "LockViewController", log: log)
        self.serviceResolver = serviceResolver

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        guard let firstItem = itemIdentifiers.first else {
            logger.error("called without items")
            closeAction(self)
            return
        }

        logger.info("Locking \(self.locking ? "enabled" : "disabled") for items: \(firstItem.rawValue)")

        Task {
            await processItemIdentifier(firstItem)
        }

        closeButton.setAccessibilityTitle(String(localized: "Close"))

        // A refused unlock explains who holds the lock, which needs more than one line.
        descriptionLabel.usesSingleLineMode = false
        descriptionLabel.lineBreakMode = .byWordWrapping
        descriptionLabel.maximumNumberOfLines = 0
        descriptionLabel.preferredMaxLayoutWidth = descriptionLabel.frame.width
    }

    @IBAction func closeAction(_ sender: Any) {
        actionViewController.extensionContext.completeRequest()
    }

    private func stopIndicatingLoading() {
        loadingIndicator.stopAnimation(self)
        loadingIndicator.isHidden = true
        warnImage.isHidden = false
    }

    private func presentError(_ error: String) {
        logger.error("Presenting error: \(error)")
        descriptionLabel.stringValue = error
        warnImage.contentTintColor = .systemRed
        stopIndicatingLoading()
    }

    private func presentSuccess(_ message: String) {
        descriptionLabel.stringValue = message
        warnImage.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: String(localized: "Checkmark in a circle"))
        warnImage.contentTintColor = .systemGreen
        stopIndicatingLoading()
    }

    /// Explains a refused unlock with the lock details the server sent back.
    private func refusedUnlockDescription(lock: NKLock?) -> String {
        let explanation = String(localized: "Only the person holding the lock or the owner of the file can unlock it. You can check the file in the browser.")

        guard let lock else {
            return String(localized: "The server refused to unlock this file because someone else holds the lock.") + " " + explanation
        }

        let expiry: String
        if let expiryDate = lock.expiryDate {
            // %@ is the date and time the lock runs out.
            expiry = String(format: String(localized: "The lock expires %@."), expiryDate.formatted(date: .abbreviated, time: .shortened))
        } else {
            expiry = String(localized: "The lock does not expire.")
        }

        return lockHolderDescription(lock) + " " + expiry + " " + explanation
    }

    /// One sentence naming who held `lock`, through what, and since when.
    private func lockHolderDescription(_ lock: NKLock) -> String {
        var holder: String
        switch lock.ownerType {
        case .app:
            let editor = lock.ownerEditor.flatMap { $0.isEmpty ? nil : $0 } ?? lock.owner
            // %1$@ is the lock owner's display name, %2$@ the id of the server app holding the lock, e.g. "richdocuments".
            holder = String(format: String(localized: "Lock held by %1$@ in the app \"%2$@\""), lock.ownerDisplayName, editor)
        case .token:
            // %@ is the lock owner's display name.
            holder = String(format: String(localized: "Lock held by %@ from a desktop or mobile client"), lock.ownerDisplayName)
        default:
            // %@ is the lock owner's display name.
            holder = String(format: String(localized: "Lock held by %@"), lock.ownerDisplayName)
        }

        if let time = lock.time {
            // %@ is the date and time the lock was taken.
            holder += " " + String(format: String(localized: "since %@"), time.formatted(date: .abbreviated, time: .shortened))
        }

        return holder + "."
    }

    /// Adds a button below the message that opens the file in the web interface, where the lock can be inspected.
    private func offerOpenInBrowser(serverUrl: String, fileId: String) {
        guard !fileId.isEmpty, let url = URL(string: serverUrl + "/index.php/f/" + fileId), let stackView = descriptionLabel.superview as? NSStackView else {
            return
        }

        browserUrl = url
        let button = NSButton(title: String(localized: "Open in Browser"), target: self, action: #selector(openInBrowserAction(_:)))
        button.bezelStyle = .rounded
        stackView.addArrangedSubview(button)
    }

    @objc private func openInBrowserAction(_ sender: NSButton) {
        guard let browserUrl else {
            return
        }

        NSWorkspace.shared.open(browserUrl)
        closeAction(sender)
    }

    private func fetchCapabilities(account: Account, kit: NextcloudKit) async -> Capabilities? {
        return await withCheckedContinuation { continuation in
            kit.getCapabilities(account: account.ncKitAccount) { account, _, data, error in
                guard error == .success, let capabilitiesJson = data?.data else {
                    self.presentError("Failed to fetch server capabilities: \(error.errorDescription)")
                    continuation.resume(returning: nil)
                    return
                }

                self.logger.info("Successfully retrieved server share capabilities.")
                continuation.resume(returning: Capabilities(data: capabilitiesJson))
            }
        }
    }

    private func processItemIdentifier(_ itemIdentifier: NSFileProviderItemIdentifier) async {
        guard let manager = NSFileProviderManager(for: actionViewController.domain) else {
            fatalError("Failed to initialize file provider manager for domain with identifier \"\(actionViewController.domain.identifier)\"!")
        }

        do {
            let itemUrl = try await manager.getUserVisibleURL(for: itemIdentifier)

            guard itemUrl.startAccessingSecurityScopedResource() else {
                logger.error("Could not access scoped resource for item url!")
                return
            }

            await updateFileDetailsDisplay(itemUrl: itemUrl)
            await lockOrUnlockFile(localItemUrl: itemUrl)
            itemUrl.stopAccessingSecurityScopedResource()
        } catch let error {
            let errorString = "Error processing item: \(error)"
            logger.error("\(errorString)")
            fileNameLabel.stringValue = String(localized: "Could not lock unknown item…")
            descriptionLabel.stringValue = error.localizedDescription
        }
    }

    private func updateFileDetailsDisplay(itemUrl: URL) async {
        fileNameLabel.stringValue = locking ? String(format: String(localized: "Locking file \"%@\"…"), itemUrl.lastPathComponent) : String(format: String(localized: "Unlocking file \"%@\"…"), itemUrl.lastPathComponent)

        let request = QLThumbnailGenerator.Request(
            fileAt: itemUrl,
            size: CGSize(width: 48, height: 48),
            scale: 1.0,
            representationTypes: .icon
        )

        let generator = QLThumbnailGenerator.shared

        let fileThumbnail = await withCheckedContinuation { continuation in
            generator.generateRepresentations(for: request) { thumbnail, type, error in
                if thumbnail == nil || error != nil {
                    self.logger.error("Could not get thumbnail.", [.error: error])
                }
                continuation.resume(returning: thumbnail)
            }
        }

        fileNameIcon.image = fileThumbnail?.nsImage ?? NSImage(systemSymbolName: "doc", accessibilityDescription: String(localized: "Document symbol"))
    }

    private func lockOrUnlockFile(localItemUrl: URL) async {
        descriptionLabel.stringValue = "Fetching file details…"

        var itemIdentifier: NSFileProviderItemIdentifier?

        do {
            (itemIdentifier, _) = try await NSFileProviderManager.identifierForUserVisibleFile(at: localItemUrl)
        } catch {
            self.presentError("No item with identifier: \(error.localizedDescription)")
            return
        }

        guard let itemIdentifier else {
            self.presentError("Failed to get identifier for file at \(localItemUrl.path)!")
            return
        }

        do {
            let connection = try await serviceResolver.getService(at: localItemUrl)

            guard let serverPath = await connection.itemServerPath(identifier: itemIdentifier),
                  let credentials = await connection.credentials() as? Dictionary<String, String>,
                  let account = Account(dictionary: credentials),
                  !account.password.isEmpty
            else {
                presentError("Failed to get details from File Provider Extension.")
                return
            }

            let serverPathString = serverPath as String
            let kit = NextcloudKit.shared

            kit.appendSession(
                account: account,
                userAgent: "Nextcloud-macOS/FileProviderUIExt"
            )

            guard let capabilities = await fetchCapabilities(account: account, kit: kit), capabilities.files?.locking != nil else {
                presentError("Server does not have the ability to lock files.")
                return
            }

            guard let itemMetadata = await fetchItemMetadata(itemRelativePath: serverPathString, account: account, kit: kit) else {
                presentError("Could not get item metadata.")
                return
            }

            // Run lock state checks
            if locking {
                guard itemMetadata.lock == false else {
                    presentError("File is already locked.")
                    return
                }
            } else {
                guard itemMetadata.lock == true else {
                    presentError("File is already unlocked.")
                    return
                }
            }

            descriptionLabel.stringValue = locking ? String(localized: "Communicating with server, locking file…") : String(localized: "Communicating with server, unlocking file…")

            let serverUrlFileName = itemMetadata.serverUrl + "/" + itemMetadata.fileName

            logger.info("About to \(self.locking ? "lock" : "unlock")...", [.item: itemIdentifier, .name: itemMetadata.fileName, .url: serverUrlFileName])

            do {
                let _ = try await kit.lockUnlockFile(serverUrlFileName: serverUrlFileName, shouldLock: locking, account: account.ncKitAccount)
                logger.info(locking ? "Successfully locked file." : "Successfully unlocked file.", [.item: itemIdentifier, .name: itemMetadata.fileName, .url: serverUrlFileName])
                var message = String(format: self.locking ? String(localized: "File \"%@\" locked!") : String(localized: "File \"%@\" unlocked!"), itemMetadata.fileName)
                if !locking, let previousLock = NKLock(lockedFile: itemMetadata) {
                    message += " " + lockHolderDescription(previousLock)
                }
                presentSuccess(message)
            } catch {
                guard !locking else {
                    presentError("Could not lock file: \(error.localizedDescription)")
                    return
                }

                switch UnlockOutcome(unlockError: error as? NKError) {
                case .unlocked, .alreadyUnlocked:
                    logger.info("File was not locked on the server any more.", [.item: itemIdentifier, .name: itemMetadata.fileName])
                    presentSuccess(String(format: String(localized: "File \"%@\" is not locked on the server any more."), itemMetadata.fileName))
                case let .refused(lock):
                    logger.info("Server refused to remove the lock.", [.item: itemIdentifier, .name: itemMetadata.fileName])
                    presentError(refusedUnlockDescription(lock: lock))
                    offerOpenInBrowser(serverUrl: account.serverUrl, fileId: itemMetadata.fileId)
                    return
                case let .failed(description):
                    presentError(String(format: String(localized: "Could not unlock file: %@"), description))
                    return
                }
            }

            if let manager = NSFileProviderManager(for: actionViewController.domain) {
                do {
                    try await manager.signalEnumerator(for: .workingSet)
                    logger.info("Signalled enumerator for item.", [.item: NSFileProviderItemIdentifier.workingSet])
                } catch let error {
                    logger.error("Signaling enumerator for item failed.", [.error: error, .item: NSFileProviderItemIdentifier.workingSet])
                    presentError("Could not signal lock state change in file provider item. Changes may take a while to be reflected on your Mac.")
                }
            }
        } catch let error {
            presentError("Could not lock file: \(error).")
        }
    }
}
