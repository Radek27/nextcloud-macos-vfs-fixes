//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

@testable import NextcloudFileProviderKit
import XCTest

final class BundleManifestTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("BundleManifestTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A small app-like bundle with what WebDAV loses: a symlink, an executable and an extended attribute.
    static func makeBundle(at root: URL) throws {
        let fm = FileManager.default
        let versionA = root.appendingPathComponent("Contents/Frameworks/Kit.framework/Versions/A")
        try fm.createDirectory(at: versionA, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: versionA.appendingPathComponent("Kit"))
        chmod(versionA.appendingPathComponent("Kit").path, 0o755)
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("Contents/Frameworks/Kit.framework/Versions/Current").path, withDestinationPath: "A")
        let plist = root.appendingPathComponent("Contents/Info.plist")
        try Data("<plist/>".utf8).write(to: plist)
        let value = Data("signature".utf8)
        _ = value.withUnsafeBytes { setxattr(plist.path, "com.apple.cs.CodeSignature", $0.baseAddress, value.count, 0, 0) }
        try fm.createDirectory(at: root.appendingPathComponent("Contents/Empty"), withIntermediateDirectories: true)
    }

    /// Copy only folders and file contents, the way the bundle comes back from the server.
    static func copyDataOnly(from source: URL, to destination: URL, manifest: BundleManifest) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for (path, entry) in manifest.entries.sorted(by: { $0.key < $1.key }) where path != "." {
            switch entry.type {
                case .dir:
                    try fm.createDirectory(at: destination.appendingPathComponent(path), withIntermediateDirectories: true)
                case .file:
                    try Data(contentsOf: source.appendingPathComponent(path)).write(to: destination.appendingPathComponent(path))
                case .link:
                    continue
            }
        }
    }

    func testScanRecordsWhatWebDAVLoses() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)

        let manifest = try BundleManifest.scan(bundle)

        XCTAssertEqual(manifest.entries["Contents/Frameworks/Kit.framework/Versions/Current"]?.type, .link)
        XCTAssertEqual(manifest.entries["Contents/Frameworks/Kit.framework/Versions/Current"]?.target, "A")
        XCTAssertEqual(manifest.entries["Contents/Frameworks/Kit.framework/Versions/A/Kit"]?.mode, 0o755)
        XCTAssertEqual(manifest.entries["Contents/Info.plist"]?.xattrs?["com.apple.cs.CodeSignature"], Data("signature".utf8))
        XCTAssertEqual(manifest.entries["Contents/Empty"]?.type, .dir)
        XCTAssertEqual(manifest.entries["."]?.type, .dir)
        XCTAssertNotNil(manifest.entries["Contents/Info.plist"]?.sha256)
    }

    func testEncodingRoundTrip() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)
        let manifest = try BundleManifest.scan(bundle)

        XCTAssertEqual(try BundleManifest.decode(manifest.encoded()), manifest)
    }

    func testApplyRestoresDataOnlyCopy() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)
        let manifest = try BundleManifest.scan(bundle)

        let restored = directory.appendingPathComponent("Restored.app")
        try Self.copyDataOnly(from: bundle, to: restored, manifest: manifest)
        XCTAssertNotEqual(try BundleManifest.scan(restored), manifest)

        let problems = manifest.apply(to: restored)

        XCTAssertEqual(problems, [])
        XCTAssertEqual(try BundleManifest.scan(restored), manifest)
    }

    func testApplyReportsMissingAndChangedFiles() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)
        let manifest = try BundleManifest.scan(bundle)
        let restored = directory.appendingPathComponent("Restored.app")
        try Self.copyDataOnly(from: bundle, to: restored, manifest: manifest)
        try FileManager.default.removeItem(at: restored.appendingPathComponent("Contents/Frameworks/Kit.framework/Versions/A/Kit"))
        try Data("edited on the web".utf8).write(to: restored.appendingPathComponent("Contents/Info.plist"))

        let problems = manifest.apply(to: restored)

        XCTAssertEqual(Set(problems), ["missing: Contents/Frameworks/Kit.framework/Versions/A/Kit", "changed: Contents/Info.plist"])
    }

    func testChangesForNewBundleUploadEverything() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)
        let manifest = try BundleManifest.scan(bundle)

        let changes = BundleManifest.changes(from: BundleManifest(entries: [:]), to: manifest)

        XCTAssertEqual(changes.deletions, [])
        XCTAssertEqual(changes.uploads, ["Contents/Frameworks/Kit.framework/Versions/A/Kit", "Contents/Info.plist"])
        XCTAssertEqual(changes.folders.first, "Contents")
        XCTAssertTrue(changes.folders.contains("Contents/Empty"))
        XCTAssertLessThan(changes.folders.firstIndex(of: "Contents/Frameworks")!, changes.folders.firstIndex(of: "Contents/Frameworks/Kit.framework")!)
    }

    func testChangesSendOnlyWhatChanged() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)
        let old = try BundleManifest.scan(bundle)

        try Data("<plist>new</plist>".utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("Contents/Frameworks"))
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try Data("icon".utf8).write(to: bundle.appendingPathComponent("Contents/Resources/icon.png"))
        let new = try BundleManifest.scan(bundle, reusingChecksumsFrom: old)

        let changes = BundleManifest.changes(from: old, to: new)

        XCTAssertEqual(changes.deletions, ["Contents/Frameworks"])
        XCTAssertEqual(changes.folders, ["Contents/Resources"])
        XCTAssertEqual(changes.uploads, ["Contents/Info.plist", "Contents/Resources/icon.png"])
    }

    func testChangesReplaceFileThatBecameFolder() {
        let old = BundleManifest(entries: [".": .init(type: .dir, mode: 0o755), "x": .init(type: .file, mode: 0o644, size: 1, sha256: "a")])
        let new = BundleManifest(entries: [".": .init(type: .dir, mode: 0o755), "x": .init(type: .dir, mode: 0o755)])

        let changes = BundleManifest.changes(from: old, to: new)

        XCTAssertEqual(changes.deletions, ["x"])
        XCTAssertEqual(changes.folders, ["x"])
    }

    func testScanReusesChecksumOfUnchangedFile() throws {
        let bundle = directory.appendingPathComponent("Test.app")
        try Self.makeBundle(at: bundle)
        var previous = try BundleManifest.scan(bundle)
        previous.entries["Contents/Info.plist"]?.sha256 = "known"

        let manifest = try BundleManifest.scan(bundle, reusingChecksumsFrom: previous)

        XCTAssertEqual(manifest.entries["Contents/Info.plist"]?.sha256, "known")
    }

    func testPerMacAttributesAreSkipped() throws {
        let file = directory.appendingPathComponent("f")
        try Data().write(to: file)
        let value = Data("q".utf8)
        _ = value.withUnsafeBytes { setxattr(file.path, "com.apple.quarantine", $0.baseAddress, value.count, 0, 0) }

        XCTAssertNil(BundleManifest.extendedAttributes(atPath: file.path)["com.apple.quarantine"])
    }

    private static func finderInfo(flags: UInt16) -> Data {
        var info = Data(count: 32)
        info[8] = UInt8(flags >> 8)
        info[9] = UInt8(flags & 0xFF)
        return info
    }

    private static func set(_ name: String, _ value: Data, on url: URL) {
        _ = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, value.count, 0, 0) }
    }

    func testMarkersTheFileProviderAddsAreSkipped() throws {
        // Inside the synced folder the system marks every package folder as a bundle and adds its own attributes.
        let marked = directory.appendingPathComponent("Marked.xpc")
        try FileManager.default.createDirectory(at: marked, withIntermediateDirectories: true)
        Self.set("com.apple.fileprovider.fpfs#P", Data([1, 0, 0, 0]), on: marked)
        Self.set("com.apple.FinderInfo", Self.finderInfo(flags: 0x2000), on: marked)
        XCTAssertEqual(BundleManifest.extendedAttributes(atPath: marked.path), [:])

        // Finder information that says more than "bundle", such as a custom icon, travels with the bundle.
        let custom = directory.appendingPathComponent("Custom.xpc")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        Self.set("com.apple.FinderInfo", Self.finderInfo(flags: 0x2400), on: custom)
        XCTAssertNotNil(BundleManifest.extendedAttributes(atPath: custom.path)["com.apple.FinderInfo"])
    }

    func testMarkersInAnOlderManifestAreNotRestored() throws {
        let root = directory.appendingPathComponent("Old.framework")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manifest = BundleManifest(entries: ["." : .init(type: .dir, mode: 0o755, xattrs: ["com.apple.fileprovider.fpfs#P": Data([1, 0, 0, 0]), "com.apple.FinderInfo": Self.finderInfo(flags: 0x2000)])])

        XCTAssertEqual(manifest.apply(to: root), [])
        XCTAssertEqual(BundleManifest.extendedAttributes(atPath: root.path), [:])
        XCTAssertEqual(getxattr(root.path, "com.apple.fileprovider.fpfs#P", nil, 0, 0, XATTR_NOFOLLOW), -1)
    }
}
