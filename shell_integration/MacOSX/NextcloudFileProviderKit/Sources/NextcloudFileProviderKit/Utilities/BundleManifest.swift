//  SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import CryptoKit
import Darwin
import Foundation

///
/// What a macOS bundle (package) holds beyond the file data that WebDAV keeps.
///
/// A bundle is stored on the server as a plain folder. WebDAV keeps folders and file contents only, so symbolic links,
/// permission bits (the executable bit), extended attributes (detached code signatures, Finder tags) and file flags
/// would be lost and the bundle would come back broken (codesign fails, apps do not launch). This manifest is stored
/// as ``fileName`` in the bundle's server folder and records them, so a download can rebuild the bundle exactly.
/// It also lists a SHA-256 of every file, so an update uploads only the files that changed.
///
/// The manifest exists only on the server; it must never be left inside the local bundle, because an extra file
/// breaks the bundle's code seal.
///
/// Paths are relative to the bundle root, separated by `/`; the bundle root itself is `"."`.
///
public struct BundleManifest: Codable, Equatable, Sendable {
    public static let fileName = ".nc-bundle.json"

    ///
    /// Part of the name of the hidden server folder a new bundle is uploaded into before it is moved into place.
    ///
    public static let uploadFolderMarker = ".nc-upload-"

    ///
    /// Extended attributes that are per Mac or per download and must not travel with the bundle.
    ///
    static let skippedAttributes: Set<String> = ["com.apple.quarantine", "com.apple.provenance", "com.apple.lastuseddate#PS", "com.apple.macl"]
    static let skippedAttributePrefixes = ["com.apple.metadata:kMDLabel_", "com.apple.fileprovider."]

    public enum Kind: String, Codable, Sendable {
        case file
        case dir
        case link
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var type: Kind
        public var mode: UInt16
        public var flags: UInt32?
        /// Encoded as base64 strings in JSON.
        public var xattrs: [String: Data]?
        /// Symbolic link target, for `.link`.
        public var target: String?
        public var size: Int64?
        public var sha256: String?
        /// Modification time in seconds since 1970, for `.file`.
        public var mtime: Double?

        public init(type: Kind, mode: UInt16, flags: UInt32? = nil, xattrs: [String: Data]? = nil, target: String? = nil, size: Int64? = nil, sha256: String? = nil, mtime: Double? = nil) {
            self.type = type
            self.mode = mode
            self.flags = flags
            self.xattrs = xattrs
            self.target = target
            self.size = size
            self.sha256 = sha256
            self.mtime = mtime
        }
    }

    public var version: Int = 1
    ///
    /// How the bundle is stored: `nil` for a package uploaded as a whole, ``BundleSync/folderLayout`` for an app the
    /// system syncs file by file. A folder-mode manifest lists only the app, its links and its executable files.
    ///
    public var layout: String?
    public var entries: [String: Entry]

    public init(entries: [String: Entry]) {
        self.entries = entries
    }

    // MARK: - Encoding

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> BundleManifest {
        try JSONDecoder().decode(BundleManifest.self, from: data)
    }

    /// Tells this version of the manifest from others.
    var fingerprint: String? {
        (try? encoded()).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
    }

    ///
    /// Whether both describe the same folders, files and links. Attributes, flags and dates are left out, as they can
    /// differ without an edit.
    ///
    func hasSameContent(as other: BundleManifest) -> Bool {
        entries.count == other.entries.count && entries.allSatisfy { path, entry in
            guard let otherEntry = other.entries[path] else {
                return false
            }
            return entry.type == otherEntry.type && entry.sha256 == otherEntry.sha256 && entry.target == otherEntry.target
        }
    }

    /// When a file of the bundle was last changed.
    var newestFileDate: Date? {
        entries.values.compactMap(\.mtime).max().map { Date(timeIntervalSince1970: $0) }
    }

    // MARK: - Scanning a local bundle

    ///
    /// Record everything below `root`.
    ///
    /// - Parameter previous: An earlier manifest of the same bundle. A file whose size and modification time match its
    ///   entry there keeps that entry's checksum instead of being read again, which keeps a small edit in a large
    ///   bundle cheap.
    ///
    public static func scan(_ root: URL, reusingChecksumsFrom previous: BundleManifest? = nil) throws -> BundleManifest {
        var entries = [String: Entry]()
        let rootPath = root.path
        entries["."] = try entry(atPath: rootPath, previous: nil)

        var pending = [""]
        while let relativeDirectory = pending.popLast() {
            let directoryPath = relativeDirectory.isEmpty ? rootPath : rootPath + "/" + relativeDirectory
            for name in try FileManager.default.contentsOfDirectory(atPath: directoryPath) {
                let relativePath = relativeDirectory.isEmpty ? name : relativeDirectory + "/" + name
                let entry = try entry(atPath: rootPath + "/" + relativePath, previous: previous?.entries[relativePath])
                entries[relativePath] = entry
                if entry.type == .dir {
                    pending.append(relativePath)
                }
            }
        }

        return BundleManifest(entries: entries)
    }

    private static func entry(atPath path: String, previous: Entry?) throws -> Entry {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let mode = UInt16(info.st_mode) & 0o7777
        let flags = info.st_flags == 0 ? nil : info.st_flags
        let attributes = extendedAttributes(atPath: path)
        let xattrs = attributes.isEmpty ? nil : attributes

        switch info.st_mode & S_IFMT {
            case S_IFLNK:
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: path)
                return Entry(type: .link, mode: mode, flags: flags, xattrs: xattrs, target: target)
            case S_IFDIR:
                return Entry(type: .dir, mode: mode, flags: flags, xattrs: xattrs)
            case S_IFREG:
                let size = Int64(info.st_size)
                let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
                let checksum: String = if let previous, previous.type == .file, previous.size == size, previous.mtime == mtime, let known = previous.sha256 {
                    known
                } else {
                    try sha256(ofFileAtPath: path)
                }
                return Entry(type: .file, mode: mode, flags: flags, xattrs: xattrs, size: size, sha256: checksum, mtime: mtime)
            default:
                // Sockets, pipes and devices cannot be stored; a bundle should never hold them.
                throw POSIXError(.ENOTSUP)
        }
    }

    static func sha256(ofFileAtPath path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try handle.read(upToCount: 1 << 20), !block.isEmpty {
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func extendedAttributes(atPath path: String) -> [String: Data] {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else {
            return [:]
        }
        var nameBuffer = [CChar](repeating: 0, count: size)
        let listed = listxattr(path, &nameBuffer, size, XATTR_NOFOLLOW)
        guard listed > 0 else {
            return [:]
        }

        var result = [String: Data]()
        let names = nameBuffer[0 ..< listed].split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        for name in names where !isSkipped(attribute: name) {
            let valueSize = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard valueSize >= 0 else {
                continue
            }
            var value = Data(count: valueSize)
            let read = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, valueSize, 0, XATTR_NOFOLLOW) }
            if read >= 0, !isSkipped(attribute: name, value: value.prefix(read)) {
                result[name] = value.prefix(read)
            }
        }
        return result
    }

    static func isSkipped(attribute name: String) -> Bool {
        skippedAttributes.contains(name) || skippedAttributePrefixes.contains { name.hasPrefix($0) }
    }

    ///
    /// Inside the synced folder the system marks every package folder as a bundle (the `kHasBundle` Finder flag).
    /// Finder information that says nothing else is that mark, not part of the bundle.
    ///
    static func isSkipped(attribute name: String, value: Data) -> Bool {
        if isSkipped(attribute: name) {
            return true
        }
        guard name == "com.apple.FinderInfo" else {
            return false
        }
        let hasBundleFlag: UInt8 = 0x20
        return value.enumerated().allSatisfy { index, byte in byte == 0 || (index == 8 && byte == hasBundleFlag) }
    }

    // MARK: - Restoring a downloaded bundle

    ///
    /// Rebuild what WebDAV lost in a bundle whose folders and files were downloaded to `root`.
    ///
    /// Creates the symbolic links and sets extended attributes, permission bits, flags and modification times.
    /// Missing files and files whose checksum differs (e.g. edited on another client) are kept as they are and reported.
    ///
    /// - Returns: Descriptions of what did not match, empty when the bundle was rebuilt exactly.
    ///
    @discardableResult
    public func apply(to root: URL) -> [String] {
        var problems = [String]()
        let rootPath = root.path
        let fileManager = FileManager.default

        func path(_ relativePath: String) -> String {
            relativePath == "." ? rootPath : rootPath + "/" + relativePath
        }

        // Shallow first, so a link's parent folder exists.
        for (relativePath, entry) in entries.sorted(by: { $0.key.depth < $1.key.depth }) {
            let itemPath = path(relativePath)
            switch entry.type {
                case .dir:
                    if !fileManager.fileExists(atPath: itemPath) {
                        try? fileManager.createDirectory(atPath: itemPath, withIntermediateDirectories: true)
                    }
                case .link:
                    guard let target = entry.target else {
                        problems.append("link without target: \(relativePath)")
                        continue
                    }
                    if (try? fileManager.attributesOfItem(atPath: itemPath)) != nil || (try? fileManager.destinationOfSymbolicLink(atPath: itemPath)) != nil {
                        try? fileManager.removeItem(atPath: itemPath)
                    }
                    do {
                        try fileManager.createSymbolicLink(atPath: itemPath, withDestinationPath: target)
                    } catch {
                        problems.append("could not create link \(relativePath): \(error.localizedDescription)")
                    }
                case .file:
                    guard fileManager.fileExists(atPath: itemPath) else {
                        problems.append("missing: \(relativePath)")
                        continue
                    }
                    if let expected = entry.sha256, (try? Self.sha256(ofFileAtPath: itemPath)) != expected {
                        problems.append("changed: \(relativePath)")
                    }
            }

            // Manifests written before these attributes were skipped may still hold them.
            for (name, value) in entry.xattrs ?? [:] where !Self.isSkipped(attribute: name, value: value) {
                let result = value.withUnsafeBytes { setxattr(itemPath, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
                if result != 0 {
                    problems.append("could not set \(name) on \(relativePath)")
                }
            }
        }

        // Modes, times and flags last and deepest first, so a read-only or immutable folder blocks nothing above.
        for (relativePath, entry) in entries.sorted(by: { $0.key.depth > $1.key.depth }) where entry.type != .link {
            let itemPath = path(relativePath)
            guard fileManager.fileExists(atPath: itemPath) else {
                continue
            }
            if entry.type == .file, let mtime = entry.mtime {
                var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: Int(mtime.rounded(.down)), tv_nsec: Int((mtime - mtime.rounded(.down)) * 1_000_000_000))]
                utimensat(AT_FDCWD, itemPath, &times, 0)
            }
            if chmod(itemPath, mode_t(entry.mode)) != 0 {
                problems.append("could not set permissions on \(relativePath)")
            }
            if let flags = entry.flags, chflags(itemPath, flags) != 0 {
                problems.append("could not set flags on \(relativePath)")
            }
        }

        return problems
    }

    // MARK: - Updating a bundle on the server

    ///
    /// The server operations that turn a bundle stored as `old` into `new`.
    ///
    public struct Changes: Equatable, Sendable {
        /// Paths to delete on the server, topmost only (deleting a folder deletes what is in it).
        public var deletions: [String] = []
        /// Folders to create, parents before children.
        public var folders: [String] = []
        /// Files to upload.
        public var uploads: [String] = []

        public var isEmpty: Bool {
            deletions.isEmpty && folders.isEmpty && uploads.isEmpty
        }
    }

    ///
    /// - Parameter old: What the server holds, or `nil` when unknown (no manifest): then every file is uploaded and
    ///   nothing deleted.
    ///
    public static func changes(from old: BundleManifest?, to new: BundleManifest) -> Changes {
        var changes = Changes()
        let oldEntries = old?.entries ?? [:]

        // Links exist only in the manifest; anything else on the server whose path is gone or changed type goes.
        let removed = oldEntries.filter { path, entry in
            path != "." && entry.type != .link && new.entries[path]?.type != entry.type
        }.keys.sorted { $0.depth < $1.depth }
        for path in removed where !changes.deletions.contains(where: { path.hasPrefix($0 + "/") }) {
            changes.deletions.append(path)
        }

        for (path, entry) in new.entries where path != "." {
            switch entry.type {
                case .dir:
                    if oldEntries[path]?.type != .dir || old == nil {
                        changes.folders.append(path)
                    }
                case .file:
                    if let previous = oldEntries[path], previous.type == .file, previous.sha256 == entry.sha256 {
                        continue
                    }
                    changes.uploads.append(path)
                case .link:
                    continue
            }
        }
        changes.folders.sort { $0.depth == $1.depth ? $0 < $1 : $0.depth < $1.depth }
        changes.uploads.sort()
        return changes
    }
}

private extension String {
    var depth: Int {
        self == "." ? 0 : split(separator: "/").count
    }
}
