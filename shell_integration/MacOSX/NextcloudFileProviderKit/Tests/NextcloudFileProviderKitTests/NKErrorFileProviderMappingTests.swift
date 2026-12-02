//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@preconcurrency import FileProvider
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudKit
import Testing

///
/// Coverage for how server and network errors are reported to the file provider framework, which decides whether the system retries an operation.
///
@Suite("Mapping of NextcloudKit errors to file provider errors")
struct NKErrorFileProviderMappingTests {
    private func error(_ code: Int) -> NKError {
        NKError(errorCode: code, errorDescription: "HTTP \(code)")
    }

    @Test("Temporary server conditions report the server as unreachable", arguments: [500, 502, 503, 504, 408, 429])
    func temporaryServerConditionsAreRetried(code: Int) {
        #expect(error(code).fileProviderError?.code == .serverUnreachable)
    }

    @Test("Other mappings are unchanged", arguments: [
        (404, NSFileProviderError.Code.noSuchItem),
        (401, .notAuthenticated),
        (507, .insufficientQuota),
        (405, .filenameCollision),
        (400, .cannotSynchronize),
        (413, .cannotSynchronize)
    ])
    func otherMappingsAreUnchanged(code: Int, expected: NSFileProviderError.Code) {
        #expect(error(code).fileProviderError?.code == expected)
    }

    @Test("A locked item is reported as a transient error outside the file provider domain")
    func lockedItemIsTransient() throws {
        let identifier = NSFileProviderItemIdentifier("item")
        let reported = try #require(error(423).fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: identifier) as NSError?)

        #expect(reported.domain == NSCocoaErrorDomain)
        #expect(reported.code == NSFileWriteUnknownError)
    }

    @Test("Errors other than a lock keep their file provider error")
    func otherErrorsHaveNoTransientError() throws {
        #expect(error(500).transientItemError == nil)
        #expect(error(404).transientItemError == nil)

        let identifier = NSFileProviderItemIdentifier("item")
        let reported = try #require(error(500).fileProviderError(handlingNoSuchItemErrorUsingItemIdentifier: identifier) as NSError?)
        #expect(reported.domain == NSFileProviderErrorDomain)
        #expect(reported.code == NSFileProviderError.Code.serverUnreachable.rawValue)
    }
}
