/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

import Style

import "../../tray"

// File actions for one row of the activity window
AutoSizingMenu {
    id: root

    property var activityModel: null
    property int activityIndex: -1
    property int objectIndex: -1 // one file of an activity about several files, -1 for the activity itself
    property string fileName: ""
    property bool hasLocalFile: false
    property bool hasServerLink: false
    property bool isDeleted: false // the server link goes to the deleted files (trash bin)
    // "unknown" for File Provider files, "" otherwise; set right before the menu opens
    property string downloadState: ""
    // Apps for "Open With"; set right before the menu opens
    property var openWithApps: []

    readonly property string fileManagerName: Qt.platform.os === "osx" ? qsTr("Show in Finder") : qsTr("Show in file manager")

    function iconUrl(name) {
        return "image://svgimage-custom-color/" + name + "/" + palette.windowText
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Open")
        icon.source: root.iconUrl("file-open.svg")
        enabled: root.hasLocalFile
        onTriggered: root.activityModel.openActivityFile(root.activityIndex, root.objectIndex)
    }

    OpenWithMenu {
        apps: root.openWithApps
        onAppChosen: appPath => root.activityModel.openActivityFileWith(root.activityIndex, root.objectIndex, appPath)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: root.fileManagerName
        icon.source: root.iconUrl("files.svg")
        enabled: root.hasLocalFile
        onTriggered: root.activityModel.showActivityInFileManager(root.activityIndex, root.objectIndex)
    }

    MenuSeparator {}

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Share …")
        icon.source: root.iconUrl("share.svg")
        enabled: root.hasLocalFile
        onTriggered: root.activityModel.shareActivityFile(root.activityIndex, root.objectIndex)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Copy link")
        icon.source: root.iconUrl("copy.svg")
        enabled: root.hasServerLink
        onTriggered: root.activityModel.copyActivityLink(root.activityIndex, root.objectIndex)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: root.isDeleted ? qsTr("Show in deleted files") : qsTr("Show on Nextcloud")
        icon.source: root.iconUrl("external.svg")
        enabled: root.hasServerLink
        onTriggered: root.activityModel.openActivityInBrowser(root.activityIndex, root.objectIndex)
    }

    MenuSeparator {}

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("File activity and versions")
        icon.source: root.iconUrl("file-clock-outline.svg")
        enabled: !root.isDeleted && (root.hasLocalFile || root.hasServerLink)
        onTriggered: root.activityModel.showActivityFileHistory(root.activityIndex, root.objectIndex)
    }

    // File Provider files: the state is not looked up (that blocks), so both are offered
    MenuItem {
        spacing: Style.standardSpacing
        visible: root.downloadState !== ""
        height: visible ? implicitHeight : 0
        text: qsTr("Download now")
        icon.source: root.iconUrl("sync-arrow.svg")
        onTriggered: root.activityModel.downloadActivityFile(root.activityIndex, root.objectIndex)
    }

    MenuItem {
        spacing: Style.standardSpacing
        visible: root.downloadState !== ""
        height: visible ? implicitHeight : 0
        text: qsTr("Remove download")
        icon.source: root.iconUrl("delete.svg")
        onTriggered: root.activityModel.removeActivityFileDownload(root.activityIndex, root.objectIndex)
    }

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Copy local path")
        icon.source: root.iconUrl("copy.svg")
        enabled: root.hasLocalFile
        onTriggered: root.activityModel.copyActivityLocalPath(root.activityIndex, root.objectIndex)
    }
}
