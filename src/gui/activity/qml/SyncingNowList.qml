/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Style
import "../../tray"

// The files of the account that are uploading or downloading right now, one row each with a small bar.
// Shown above the status bar of the Activities window while the File Provider extension reports transfers.
ColumnLayout {
    id: root

    /// SyncFileTransfersModel: fileName, folder, upload, fraction, detail
    property var transfersModel: null
    property color accentColor: Style.accentColor

    readonly property int count: transfersModel ? transfersModel.count : 0

    visible: count > 0
    spacing: Style.smallSpacing

    EnforcedPlainTextLabel {
        Layout.fillWidth: true
        Layout.leftMargin: Style.trayHorizontalMargin
        Layout.rightMargin: Style.trayHorizontalMargin
        Layout.topMargin: Style.smallSpacing
        text: qsTr("Syncing now")
        font.pixelSize: Style.subLinePixelSize
        font.bold: true
        Accessible.role: Accessible.Heading
    }

    ListView {
        id: transfersList
        objectName: "syncingNowList"

        Layout.fillWidth: true
        Layout.preferredHeight: contentHeight > 0
                                ? Math.min(contentHeight, (contentHeight / Math.max(count, 1)) * Style.syncingNowMaximumVisibleRows)
                                : 0
        Layout.bottomMargin: Style.smallSpacing
        Layout.rightMargin: Style.trayHorizontalMargin
        clip: true
        interactive: count > Style.syncingNowMaximumVisibleRows
        spacing: Style.smallSpacing
        model: root.transfersModel
        ScrollBar.vertical: ScrollBar {
            id: transfersScrollBar
            policy: transfersList.interactive ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        }

        delegate: RowLayout {
            id: transferRow

            required property string fileName
            required property string folder
            required property bool upload
            required property real fraction
            required property string detail

            // Leave room for the scroll bar, so it doesn't cover the sizes on the right.
            width: ListView.view.width - (transfersList.interactive ? transfersScrollBar.width : 0)
            spacing: Style.smallSpacing
            Accessible.role: Accessible.ListItem
            Accessible.name: {
                //: Screen-reader name of a row in the "Syncing now" list. %1 = file name, %2 = bytes moved, for example "34 MB of 100 MB".
                const uploading = qsTr("Uploading %1, %2")
                //: Screen-reader name of a row in the "Syncing now" list. %1 = file name, %2 = bytes moved, for example "34 MB of 100 MB".
                const downloading = qsTr("Downloading %1, %2")
                return (upload ? uploading : downloading).arg(fileName).arg(detail)
            }

            EnforcedPlainTextLabel {
                Layout.leftMargin: Style.trayHorizontalMargin
                Layout.alignment: Qt.AlignTop
                text: transferRow.upload ? "↑" : "↓"
                font.pixelSize: Style.subLinePixelSize
                color: palette.placeholderText
                Accessible.ignored: true
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Style.smallSpacing

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Style.smallSpacing

                    EnforcedPlainTextLabel {
                        objectName: "syncingNowFileName"
                        Layout.fillWidth: true
                        text: transferRow.folder !== "" ? transferRow.fileName + "  —  " + transferRow.folder : transferRow.fileName
                        font.pixelSize: Style.subLinePixelSize
                        elide: Text.ElideMiddle
                        Accessible.ignored: true
                    }

                    EnforcedPlainTextLabel {
                        objectName: "syncingNowDetail"
                        text: transferRow.detail
                        font.pixelSize: Style.subLinePixelSize
                        color: palette.placeholderText
                        Accessible.ignored: true
                    }
                }

                NCProgressBar {
                    Layout.fillWidth: true
                    Layout.preferredHeight: Style.syncingNowProgressBarHeight
                    from: 0
                    to: 1
                    value: Math.max(transferRow.fraction, 0)
                    indeterminate: transferRow.fraction < 0
                    fillColor: root.accentColor
                    Accessible.ignored: true
                }
            }
        }
    }
}
