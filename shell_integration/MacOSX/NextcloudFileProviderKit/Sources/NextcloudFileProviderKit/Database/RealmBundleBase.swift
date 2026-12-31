//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import RealmSwift

///
/// Which versions of a bundle's ``BundleManifest`` on the server this Mac's copy of the bundle is based on.
///
/// The etag of a bundle's folder changes with everything in it, also when no content changed. These fingerprints (see
/// ``BundleManifest/fingerprint``) tell whether a new etag means that somebody else changed the bundle.
///
final class RealmBundleBase: Object {
    @Persisted(primaryKey: true) var ocId = ""
    /// The manifest this Mac uploaded last.
    @Persisted var uploaded: String?
    /// A manifest whose upload was started: the server may hold it although no answer arrived.
    @Persisted var pending: String?
    /// The manifest of the version downloaded last. It counts only for changes based on ``downloadedVersion``, as the
    /// system may discard a download.
    @Persisted var downloaded: String?
    @Persisted var downloadedVersion: String?

    convenience init(ocId: String) {
        self.init()
        self.ocId = ocId
    }
}
