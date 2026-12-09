/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

import Style
import "../../tray"

// Actions for a notification (message) in the activity window
AutoSizingMenu {
    id: root

    property var activityModel: null
    property int activityIndex: -1
    property string fileName: ""
    property bool hasLocalFile: false
    property bool hasLink: false
    property bool deletable: false

    function iconUrl(name, color) {
        return "image://svgimage-custom-color/" + name + "/" + (color !== undefined ? color : palette.windowText)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Open in browser")
        icon.source: root.iconUrl("external.svg")
        enabled: root.hasLink
        onTriggered: root.activityModel.openActivityInBrowser(root.activityIndex)
    }

    MenuItem {
        spacing: Style.standardSpacing
        visible: root.hasLocalFile && root.fileName !== ""
        height: visible ? implicitHeight : 0
        //: %1 is the name of the file the message is about, e.g. "Report.pdf"
        text: qsTr("Open %1").arg(root.fileName)
        icon.source: root.iconUrl("file-open.svg")
        onTriggered: root.activityModel.openActivityFile(root.activityIndex)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Copy text")
        icon.source: root.iconUrl("copy.svg")
        onTriggered: root.activityModel.copyActivityText(root.activityIndex)
    }

    MenuSeparator {
        visible: root.deletable
        height: visible ? implicitHeight : 0
    }

    MenuItem {
        spacing: Style.standardSpacing
        visible: root.deletable
        height: visible ? implicitHeight : 0
        text: qsTr("Delete")
        icon.source: root.iconUrl("delete.svg", Style.errorBoxBackgroundColor)
        onTriggered: root.activityModel.deleteMessage(root.activityIndex)
    }
}
