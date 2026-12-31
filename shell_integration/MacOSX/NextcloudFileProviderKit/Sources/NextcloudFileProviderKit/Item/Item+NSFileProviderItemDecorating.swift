//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import FileProvider

extension Item: NSFileProviderItemDecorating {
    ///
    /// Finder overlay badges declared by the extension's Info.plist.
    ///
    public var decorations: [NSFileProviderItemDecorationIdentifier]? {
        guard let identifier = Bundle.main.bundleIdentifier else {
            return nil
        }

        var decorations = [NSFileProviderItemDecorationIdentifier]()

        if metadata.keepDownloaded {
            decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).keep-downloaded"))
        }

        // A server lock that keeps this client from writing the file, so Finder shows why it is read-only.
        if metadata.lock, !metadata.directory, !lockStateAllowsModifications {
            decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).locked"))
        }

        // Finder shows no progress on a bundle whose files are uploaded one by one.
        // There is one badge per step of the progress, and one without progress.
        if let bundleUploadStatus {
            let step = bundleUploadStatus.percent.map { "-\($0)" } ?? ""
            decorations.append(NSFileProviderItemDecorationIdentifier(rawValue: "\(identifier).uploading\(step)"))
        }

        return decorations.isEmpty ? nil : decorations
    }
}
