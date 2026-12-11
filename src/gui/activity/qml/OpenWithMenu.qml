/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

import Style

import "../../tray"

// "Open With" submenu like Finder's: the default app first, then the other apps that can open the file, then "Other…".
// Set apps right before the parent menu opens.
AutoSizingMenu {
    id: root

    // Maps with name, path and isDefault, as given by openWithApps()
    property var apps: []

    // appPath is empty for "Other…"
    signal appChosen(string appPath)

    title: qsTr("Open With")
    enabled: apps.length > 0

    Instantiator {
        model: root.apps

        delegate: MenuItem {
            required property var modelData

            spacing: Style.standardSpacing
            text: modelData.isDefault ? qsTr("%1 (default)").arg(modelData.name) : modelData.name
            icon.source: "image://appicon/" + encodeURIComponent(modelData.path)
            icon.color: "transparent"
            icon.width: Style.smallIconSize
            icon.height: Style.smallIconSize
            onTriggered: root.appChosen(modelData.path)
        }

        onObjectAdded: (index, object) => root.insertItem(index, object)
        onObjectRemoved: (index, object) => root.removeItem(object)
    }

    MenuSeparator {}

    MenuItem {
        spacing: Style.standardSpacing
        text: qsTr("Other …")
        onTriggered: root.appChosen("")
    }
}
