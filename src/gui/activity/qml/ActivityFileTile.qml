/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import Qt5Compat.GraphicalEffects

import Style

// Icon for an activity row: the server preview for pictures, otherwise a coloured tile with the
// file extension, a folder tile, or a round icon for messages and problems.
Item {
    id: root

    property string fileName: ""
    property var thumbnail: undefined   // thumbnail map from ActivityListModel, may be undefined
    property string iconSource: ""      // model.icon (without colour suffix)
    property string category: ""        // model.category
    property int objectCount: 1
    property color accentColor: Style.accentColor

    readonly property string extension: {
        const dot = fileName.lastIndexOf(".")
        return dot > 0 && dot < fileName.length - 1 ? fileName.substring(dot + 1).toLowerCase() : ""
    }
    // The server sends folders with a folder mime type icon
    readonly property bool isFolder: thumbnail !== undefined
                                     && (thumbnail.mimeType === "httpd/unix-directory" || String(thumbnail.source).indexOf("/filetypes/folder") !== -1)
    // Picture previews and Talk avatars come from the server; mime type icons are replaced by tiles
    readonly property bool hasRealPreview: thumbnail !== undefined && !thumbnail.isMimeTypeIcon
    readonly property bool isAvatar: thumbnail !== undefined && thumbnail.isUserAvatar === true
    readonly property bool isRound: category === "message" || category === "issue"
    readonly property bool isFileTile: !hasRealPreview && !isRound && fileName !== ""

    // Tile colours by kind of file
    readonly property color pdfColor: "#e5483b"
    readonly property color textDocumentColor: "#2b6ee0"
    readonly property color spreadsheetColor: "#1f9d55"
    readonly property color presentationColor: "#f08a24"
    readonly property color imageColor: "#d9488b"
    readonly property color videoColor: "#8e44ad"
    readonly property color audioColor: "#e0457b"
    readonly property color archiveColor: "#8e8e93"
    readonly property color codeColor: "#5b6b7f"
    readonly property color folderColor: "#3d9be9"
    readonly property color otherColor: "#7d8a99"
    readonly property color issueColor: "#f59e0b"
    readonly property int tileLabelMaxLength: 4
    readonly property real tileRadiusFactor: 0.18

    readonly property color tileColor: {
        if (isFolder) return folderColor
        switch (extension) {
        case "pdf": return pdfColor
        case "doc": case "docx": case "odt": case "rtf": case "pages": return textDocumentColor
        case "xls": case "xlsx": case "ods": case "csv": case "numbers": return spreadsheetColor
        case "ppt": case "pptx": case "odp": case "key": return presentationColor
        case "jpg": case "jpeg": case "png": case "heic": case "gif": case "webp": case "svg": case "tif": case "tiff": case "raw": case "dng": return imageColor
        case "mp4": case "mov": case "mkv": case "avi": case "m4v": case "webm": return videoColor
        case "mp3": case "wav": case "flac": case "m4a": case "aac": case "ogg": return audioColor
        case "zip": case "rar": case "7z": case "tar": case "gz": case "dmg": case "pkg": case "iso": return archiveColor
        case "json": case "txt": case "md": case "js": case "ts": case "py": case "swift": case "cpp": case "h": case "html":
        case "css": case "xml": case "sh": case "yml": case "yaml": case "log": case "bin": return codeColor
        default: return otherColor
        }
    }

    // Real preview, rounded
    Item {
        anchors.fill: parent
        visible: root.hasRealPreview

        Image {
            id: previewImage
            anchors.fill: parent
            source: root.hasRealPreview ? root.thumbnail.source : ""
            fillMode: Image.PreserveAspectCrop
            sourceSize.width: Style.activityTileSourceSize
            sourceSize.height: Style.activityTileSourceSize
            visible: false
            cache: true
        }

        Rectangle {
            id: previewMask
            anchors.fill: parent
            radius: root.isAvatar ? width / 2 : width * root.tileRadiusFactor
            visible: false
        }

        OpacityMask {
            anchors.fill: parent
            source: previewImage
            maskSource: previewMask
        }
    }

    // Coloured tile with the extension, or a folder
    Rectangle {
        anchors.fill: parent
        visible: root.isFileTile
        radius: width * root.tileRadiusFactor
        color: root.tileColor

        // A second card behind it hints that the row stands for several files
        Rectangle {
            z: -1
            visible: root.objectCount > 1
            anchors.fill: parent
            anchors.leftMargin: parent.width * 0.12
            anchors.topMargin: -parent.height * 0.12
            anchors.rightMargin: -parent.width * 0.12
            anchors.bottomMargin: parent.height * 0.12
            radius: parent.radius
            color: Qt.darker(root.tileColor, 1.35)
        }

        Image {
            anchors.centerIn: parent
            width: parent.width * 0.55
            height: width
            visible: root.isFolder
            source: "image://svgimage-custom-color/folder.svg/white"
            sourceSize.width: Style.activityTileSourceSize
            sourceSize.height: Style.activityTileSourceSize
            mipmap: true
        }

        Text {
            anchors.centerIn: parent
            visible: !root.isFolder
            text: root.extension !== "" ? root.extension.substring(0, root.tileLabelMaxLength).toUpperCase() : "•••"
            color: "white"
            font.pixelSize: Math.max(7, parent.height * 0.28)
            font.weight: Font.Bold
        }
    }

    // Round icon for messages, problems and anything without a file
    Rectangle {
        anchors.fill: parent
        visible: !root.hasRealPreview && !root.isFileTile
        radius: width / 2
        color: root.category === "issue" ? root.issueColor : root.accentColor

        Image {
            anchors.centerIn: parent
            width: parent.width * 0.55
            height: width
            source: root.iconSource !== "" ? root.iconSource + "/white" : ""
            sourceSize.width: Style.activityTileSourceSize
            sourceSize.height: Style.activityTileSourceSize
            fillMode: Image.PreserveAspectFit
            mipmap: true
        }
    }
}
