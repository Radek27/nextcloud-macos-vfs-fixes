/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

import Style

import "../../tray"

// Actions for one file in the "On this Mac" list
AutoSizingMenu {
    id: root

    property var downloadedModel: null
    property int row: -1
    // Apps for "Open With"; set right before the menu opens
    property var openWithApps: []
    // Whether the server file id is known; set right before the menu opens
    property bool hasServerLink: false

    function iconUrl(name) {
        return "image://svgimage-custom-color/" + name + "/" + palette.windowText
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Open")
        icon.source: root.iconUrl("file-open.svg")
        onTriggered: root.downloadedModel.openFile(root.row)
    }

    OpenWithMenu {
        apps: root.openWithApps
        onAppChosen: appPath => root.downloadedModel.openFileWith(root.row, appPath)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Show in Finder")
        icon.source: root.iconUrl("files.svg")
        onTriggered: root.downloadedModel.showInFinder(root.row)
    }

    MenuSeparator {}

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Share …")
        icon.source: root.iconUrl("share.svg")
        onTriggered: root.downloadedModel.shareFile(root.row)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Copy link")
        icon.source: root.iconUrl("copy.svg")
        enabled: root.hasServerLink
        onTriggered: root.downloadedModel.copyLink(root.row)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Show on Nextcloud")
        icon.source: root.iconUrl("external.svg")
        enabled: root.hasServerLink
        onTriggered: root.downloadedModel.showOnServer(root.row)
    }

    MenuSeparator {}

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("File activity and versions")
        icon.source: root.iconUrl("file-clock-outline.svg")
        enabled: root.hasServerLink
        onTriggered: root.downloadedModel.showFileHistory(root.row)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Remove download")
        icon.source: root.iconUrl("delete.svg")
        onTriggered: root.downloadedModel.removeDownload(root.row)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Copy local path")
        icon.source: root.iconUrl("copy.svg")
        onTriggered: root.downloadedModel.copyLocalPath(root.row)
    }
}
