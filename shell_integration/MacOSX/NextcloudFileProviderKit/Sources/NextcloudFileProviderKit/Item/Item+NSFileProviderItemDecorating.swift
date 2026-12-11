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

        return decorations.isEmpty ? nil : decorations
    }
}
