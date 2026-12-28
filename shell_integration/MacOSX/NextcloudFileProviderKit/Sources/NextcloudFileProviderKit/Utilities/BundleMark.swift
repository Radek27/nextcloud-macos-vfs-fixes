//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Foundation
import NextcloudKit

///
/// A WebDAV property on the server folder of a bundle, set next to its ``BundleManifest``.
///
/// A folder listing shows a folder but not what is inside it, so without this mark a Mac learns that a folder is a
/// bundle only once it lists the bundle itself. The system has then already taken the folder as a plain one. With the
/// mark, the listing of the parent tells it: the folder is presented as a package (``Item/contentType``) even when no
/// installed app declares its extension, and the system gives it the bundle bit, which copies out of the synced folder
/// keep.
///
/// The server keeps the property when the folder is moved or renamed, but not on a copy made on the server. A listing
/// that shows the manifest of an unmarked bundle marks it again.
///
public enum BundleMark {
    static let namespace = "http://nextcloud.org/ns/desktop-bundle"
    static let propertyName = "bundle"

    ///
    /// The body of a folder listing that asks for the mark next to everything NextcloudKit reads.
    ///
    static let propfindBody: Data? = {
        let body = NKDataFileXML(nkCommonInstance: NextcloudKit.shared.nkCommonInstance).getRequestBodyFile(createProperties: nil)
        guard let end = body.range(of: "</d:prop>", options: .backwards) else {
            return nil
        }
        return body.replacingCharacters(in: end, with: "<b:\(propertyName) xmlns:b=\"\(namespace)\"/></d:prop>").data(using: .utf8)
    }()

    ///
    /// The body that sets the mark on a folder.
    ///
    static let proppatchBody = Data("""
    <?xml version="1.0" encoding="UTF-8"?>
    <d:propertyupdate xmlns:d="DAV:" xmlns:b="\(namespace)"><d:set><d:prop><b:\(propertyName)>1</b:\(propertyName)></d:prop></d:set></d:propertyupdate>
    """.utf8)

    ///
    /// The items of a listing reply by identifier (`oc:id`), each with whether it carries the mark.
    ///
    static func marks(in data: Data) -> [String: Bool] {
        let delegate = BundleMarkParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()
        return delegate.marks
    }
}

/// Reads `oc:id` and the bundle mark of each response of a PROPFIND reply.
private final class BundleMarkParser: NSObject, XMLParserDelegate {
    private static let ownCloudNamespace = "http://owncloud.org/ns"

    var marks: [String: Bool] = [:]
    private var ocId = ""
    private var marked = false
    private var text = ""

    func parser(_: XMLParser, didStartElement elementName: String, namespaceURI _: String?, qualifiedName _: String?, attributes _: [String: String] = [:]) {
        text = ""
        if elementName == "response" {
            ocId = ""
            marked = false
        }
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName _: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (elementName, namespaceURI) {
        case ("id", Self.ownCloudNamespace):
            ocId = value
        case (BundleMark.propertyName, BundleMark.namespace):
            marked = value == "1"
        case ("response", _):
            if !ocId.isEmpty {
                marks[ocId] = marked
            }
        default:
            break
        }
        text = ""
    }
}
