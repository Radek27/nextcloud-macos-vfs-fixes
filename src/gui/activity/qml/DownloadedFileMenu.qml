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

    function iconUrl(name) {
        return "image://svgimage-custom-color/" + name + "/" + palette.windowText
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Open")
        icon.source: root.iconUrl("file-open.svg")
        onTriggered: root.downloadedModel.openFile(root.row)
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
        text: qsTr("Remove download")
        icon.source: root.iconUrl("delete.svg")
        onTriggered: root.downloadedModel.removeDownload(root.row)
    }
}
