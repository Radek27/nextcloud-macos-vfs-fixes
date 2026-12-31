//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import FileProvider
import UniformTypeIdentifiers

final class MockFileProviderItem: NSObject, NSFileProviderItemProtocol {
    var itemIdentifier: NSFileProviderItemIdentifier
    var filename: String
    var isUploaded: Bool
    var contentType: UTType

    init(identifier: NSFileProviderItemIdentifier, filename: String, isUploaded: Bool, contentType: UTType = .item) {
        itemIdentifier = identifier
        self.filename = filename
        self.isUploaded = isUploaded
        self.contentType = contentType
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        .rootContainer
    }

    var capabilities: NSFileProviderItemCapabilities {
        []
    }
}
