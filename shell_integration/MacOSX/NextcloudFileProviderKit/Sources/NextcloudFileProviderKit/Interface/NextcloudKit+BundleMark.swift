//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: GPL-2.0-or-later

import Alamofire
import Foundation
import NextcloudKit

///
/// ``RemoteInterface/markAsBundle(remotePath:account:options:)`` for the real server.
///
extension NextcloudKit {
    public func markAsBundle(remotePath: String, account: Account, options: NKRequestOptions) async -> NKError {
        guard let nkSession = nkCommonInstance.nksessions.session(forAccount: account.ncKitAccount),
              let url = remotePath.encodedToUrl,
              let headers = nkCommonInstance.getStandardHeaders(account: account.ncKitAccount, options: options, contentType: "application/xml", accept: "application/xml"),
              var request = try? URLRequest(url: url, method: HTTPMethod(rawValue: "PROPPATCH"), headers: headers)
        else {
            return .urlError
        }
        request.httpBody = BundleMark.proppatchBody
        request.timeoutInterval = options.timeout

        let response = await nkSession.sessionData.request(request).validate(statusCode: 200 ..< 300).serializingData().response
        if let error = response.error {
            return NKError(error: error, afResponse: response, responseData: response.data)
        }
        // A multi-status reply is a success only if the property was set.
        guard let data = response.data, String(decoding: data, as: UTF8.self).contains(" 200 ") else {
            return .invalidResponseError
        }
        return .success
    }
}
