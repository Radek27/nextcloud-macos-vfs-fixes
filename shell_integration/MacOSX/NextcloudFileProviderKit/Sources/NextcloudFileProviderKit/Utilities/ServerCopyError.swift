//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Why a server-side copy action failed, worded for the alert Finder shows.
///
public enum ServerCopyError: LocalizedError, Equatable, Sendable {
    case clipboardEmpty
    case clipboardFromOtherAccount
    case notAFolder
    case intoItself(fileName: String)
    case sourceMissing(fileName: String)
    case noFreeName(fileName: String)
    case server(reason: String)
    case several(fileNames: [String], firstReason: String)

    public var errorDescription: String? {
        switch self {
            case .clipboardEmpty:
                String(localized: "Nothing to paste. First choose “Copy on Server” on the items to copy.")
            case .clipboardFromOtherAccount:
                String(localized: "The items were copied from another account. Server-side copies only work within one account.")
            case .notAFolder:
                String(localized: "Choose one folder you are allowed to add items to, or items inside it.")
            case let .intoItself(fileName):
                String(localized: "“\(fileName)” cannot be copied into itself.")
            case let .sourceMissing(fileName):
                String(localized: "“\(fileName)” no longer exists on the server.")
            case let .noFreeName(fileName):
                String(localized: "Could not find a free name for the copy of “\(fileName)”.")
            case let .server(reason):
                String(localized: "The server could not copy the item: \(reason)")
            case let .several(fileNames, firstReason):
                String(localized: "\(fileNames.count) items could not be copied (\(fileNames.prefix(3).joined(separator: ", "))). First error: \(firstReason)")
        }
    }
}
