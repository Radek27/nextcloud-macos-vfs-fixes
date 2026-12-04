//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import NextcloudFileProviderKit
import NextcloudKit

///
/// WebDAV `COPY` on the mocked item tree, answering like the server: 404 for a missing source, 409 for a missing
/// destination folder, 412 when `overwrite` is off and the destination name is taken. Copies get new identifiers.
///
public extension MockRemoteInterface {
    func copy(
        remotePathSource: String,
        remotePathDestination: String,
        overwrite: Bool,
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @Sendable @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, data: Data?, error: NKError) {
        guard let source = item(remotePath: remotePathSource, account: account.ncKitAccount) else {
            return (account.ncKitAccount, nil, NKError(statusCode: 404, fallbackDescription: "Not found"))
        }

        guard let destinationParent = parentItem(path: remotePathDestination, account: account),
              let destinationName = try? name(from: remotePathDestination)
        else {
            return (account.ncKitAccount, nil, NKError(statusCode: 409, fallbackDescription: "Conflict"))
        }

        if destinationParent.children.contains(where: { $0.name == destinationName }) {
            guard overwrite else {
                return (account.ncKitAccount, nil, NKError(statusCode: 412, fallbackDescription: "Precondition failed"))
            }

            destinationParent.children.removeAll { $0.name == destinationName }
        }

        let copy = deepCopy(of: source, named: destinationName, at: destinationParent.remotePath + "/" + destinationName)
        copy.parent = destinationParent
        destinationParent.children.append(copy)

        return (account.ncKitAccount, nil, .success)
    }

    private func deepCopy(of item: MockRemoteItem, named name: String, at remotePath: String) -> MockRemoteItem {
        let copy = MockRemoteItem(
            identifier: randomIdentifier(),
            name: name,
            remotePath: remotePath,
            directory: item.directory,
            data: item.data,
            account: item.account,
            username: item.username,
            userId: item.userId,
            serverUrl: item.serverUrl
        )

        for child in item.children {
            let childCopy = deepCopy(of: child, named: child.name, at: remotePath + "/" + child.name)
            childCopy.parent = copy
            copy.children.append(childCopy)
        }

        return copy
    }
}
