//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
@testable import NextcloudFileProviderKit
import Testing

@Suite("The bundle mark on server folders")
struct BundleMarkTests {
    @Test("A listing asks for the mark next to the identifier")
    func listingAsksForMark() throws {
        let body = try String(decoding: #require(BundleMark.propfindBody), as: UTF8.self)
        #expect(body.contains("<b:bundle xmlns:b=\"http://nextcloud.org/ns/desktop-bundle\"/>"))
        #expect(body.contains("<id xmlns=\"http://owncloud.org/ns\"/>"))
    }

    @Test("Marks are read from a reply, whatever prefixes the server uses")
    func marksFromReply() {
        // As Nextcloud answers: a set mark under the server's own prefix, a missing one as an empty element in a 404
        // propstat.
        let reply = """
        <?xml version="1.0"?>
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:x1="http://nextcloud.org/ns/desktop-bundle">
         <d:response>
          <d:href>/remote.php/dav/files/user/Folder/</d:href>
          <d:propstat><d:prop><oc:id>00000001</oc:id></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
          <d:propstat><d:prop><x1:bundle/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
         </d:response>
         <d:response>
          <d:href>/remote.php/dav/files/user/Folder/Sample.zzqx/</d:href>
          <d:propstat><d:prop><oc:id>00000002</oc:id><x1:bundle>1</x1:bundle></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
         </d:response>
         <d:response>
          <d:href>/remote.php/dav/files/user/Folder/bundle</d:href>
          <d:propstat><d:prop><oc:id>00000003</oc:id><d:displayname>bundle</d:displayname></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
         </d:response>
        </d:multistatus>
        """
        #expect(BundleMark.marks(in: Data(reply.utf8)) == ["00000001": false, "00000002": true, "00000003": false])
    }

    @Test("A reply without identifiers gives no marks")
    func emptyReply() {
        #expect(BundleMark.marks(in: Data()).isEmpty)
    }

    @Test("Setting the mark sends the property with the value 1")
    func proppatchBody() {
        let body = String(decoding: BundleMark.proppatchBody, as: UTF8.self)
        #expect(body.contains("<d:set><d:prop><b:bundle>1</b:bundle></d:prop></d:set>"))
        #expect(body.contains("xmlns:b=\"http://nextcloud.org/ns/desktop-bundle\""))
    }
}
