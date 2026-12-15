/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Style
import com.nextcloud.desktopclient
import "../../tray"

// "On this Mac": the files that are downloaded, of this account or of all File Provider accounts
ColumnLayout {
    id: root

    required property DownloadedItemsModel downloadedModel
    property color accentColor: Style.accentColor

    spacing: Style.smallSpacing

    RowLayout {
        Layout.fillWidth: true
        Layout.leftMargin: Style.standardSpacing
        spacing: Style.smallSpacing

        EnforcedPlainTextLabel {
            Layout.fillWidth: true
            text: {
                if (root.downloadedModel.fileCount === 1) {
                    //: %1 is a size such as "2.4 MB"
                    return qsTr("%1 downloaded on this Mac, 1 file").arg(root.downloadedModel.totalText)
                }
                //: %1 is a size such as "2.4 GB", %2 is the number of files (0 or more than 1)
                return qsTr("%1 downloaded on this Mac, %2 files").arg(root.downloadedModel.totalText).arg(root.downloadedModel.fileCount)
            }
            font.weight: Font.Medium
            elide: Text.ElideRight
        }

        BusyIndicator {
            Layout.preferredWidth: Style.activityListButtonIconSize
            Layout.preferredHeight: Style.activityListButtonIconSize
            running: root.downloadedModel.loading
            visible: running
        }

        // Scope: one segment per choice
        Repeater {
            model: [
                { allAccounts: true, label: qsTr("All accounts") },
                { allAccounts: false, label: qsTr("This account") },
            ]

            delegate: Button {
                id: scopeButton
                required property var modelData

                readonly property bool selected: root.downloadedModel.allAccounts === modelData.allAccounts

                visible: root.downloadedModel.accountCount > 1
                text: modelData.label
                checkable: true
                checked: selected
                font.pixelSize: Style.subLinePixelSize
                topPadding: Style.extraSmallSpacing
                bottomPadding: Style.extraSmallSpacing
                leftPadding: Style.standardSpacing
                rightPadding: Style.standardSpacing
                Accessible.name: text
                onClicked: root.downloadedModel.allAccounts = modelData.allAccounts

                background: Rectangle {
                    radius: height / 2
                    color: scopeButton.selected ? root.accentColor
                                                : Qt.rgba(palette.text.r, palette.text.g, palette.text.b, scopeButton.hovered ? 0.14 : 0.07)
                }

                contentItem: Text {
                    text: scopeButton.text
                    font: scopeButton.font
                    color: scopeButton.selected ? "white" : palette.buttonText
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                }
            }
        }

        Button {
            id: sortButton
            objectName: "sortButton"

            readonly property var keyLabels: [
                { key: DownloadedItemsModel.SortBySize, label: qsTr("Size") },
                { key: DownloadedItemsModel.SortByName, label: qsTr("Name") },
                { key: DownloadedItemsModel.SortByModified, label: qsTr("Date changed") },
            ]
            readonly property string currentLabel: keyLabels.find(entry => entry.key === root.downloadedModel.sortKey)?.label ?? ""

            flat: true
            //: %1 is what the list is sorted by: "Size", "Name" or "Date changed"
            text: qsTr("Sort: %1").arg(currentLabel)
            Accessible.name: text
            onClicked: sortMenu.visible ? sortMenu.close() : sortMenu.popup(sortButton, 0, sortButton.height)

            AutoSizingMenu {
                id: sortMenu
                objectName: "sortMenu"

                Repeater {
                    model: sortButton.keyLabels

                    delegate: MenuItem {
                        required property var modelData

                        text: modelData.label
                        checkable: true
                        checked: root.downloadedModel.sortKey === modelData.key
                        onTriggered: root.downloadedModel.sortKey = modelData.key
                    }
                }
            }
        }

        Button {
            objectName: "sortDirectionButton"
            flat: true
            text: {
                const ascending = root.downloadedModel.sortAscending
                switch (root.downloadedModel.sortKey) {
                case DownloadedItemsModel.SortByName:
                    return ascending ? qsTr("A to Z") : qsTr("Z to A")
                case DownloadedItemsModel.SortByModified:
                    return ascending ? qsTr("Oldest first") : qsTr("Newest first")
                default:
                    return ascending ? qsTr("Smallest first") : qsTr("Largest first")
                }
            }
            //: %1 is the current direction, such as "Largest first" or "A to Z"
            Accessible.name: qsTr("Sort direction: %1").arg(text)
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Reverse the order")
            onClicked: root.downloadedModel.sortAscending = !root.downloadedModel.sortAscending
        }

        Button {
            flat: true
            enabled: !root.downloadedModel.loading
            text: qsTr("Refresh")
            Accessible.name: qsTr("Refresh the list of downloaded files")
            onClicked: root.downloadedModel.refresh()
        }
    }

    EnforcedPlainTextLabel {
        Layout.fillWidth: true
        Layout.leftMargin: Style.standardSpacing
        visible: text !== ""
        text: root.downloadedModel.errorText
        wrapMode: Text.Wrap
        font.pixelSize: Style.subLinePixelSize
        color: Style.errorBoxBackgroundColor
    }

    ListView {
        id: fileList
        objectName: "downloadedFileList"

        Layout.fillWidth: true
        Layout.fillHeight: true
        clip: true
        activeFocusOnTab: true
        model: root.downloadedModel
        spacing: 0
        ScrollBar.vertical: ScrollBar {}

        // ListView forces section delegates visible, so sections are switched
        // off here instead of hiding the header.
        section.property: root.downloadedModel.allAccounts && root.downloadedModel.accountCount > 1 ? "accountSection" : ""
        section.criteria: ViewSection.FullString
        section.delegate: EnforcedPlainTextLabel {
            required property string section

            width: fileList.width
            height: implicitHeight + Style.standardSpacing
            leftPadding: Style.standardSpacing
            topPadding: Style.smallSpacing
            text: section.toUpperCase()
            font.pixelSize: Style.subLinePixelSize
            font.weight: Font.DemiBold
            color: palette.placeholderText
            elide: Text.ElideRight
        }

        delegate: TimelineFileRow {
            id: fileRow

            required property int index
            required property string fileName
            required property string parentPath
            required property string sizeText
            required property string modifiedText

            width: fileList.width
            title: fileName
            subtitle: [sizeText, parentPath, modifiedText].filter(part => part !== "").join(" · ")
            // Only when the name is shortened; otherwise the tooltip repeats what is already shown
            tooltipText: titleTruncated ? fileName : ""
            tileFileName: fileName
            category: "file"
            accentColor: root.accentColor
            showMoreButton: true
            menuOpen: fileMenu.visible && fileMenu.row === index

            // Opens on double-click, like in Finder
            onDoubleClicked: root.downloadedModel.openFile(index)
            onMenuRequested: (anchor, x, y) => {
                fileMenu.row = index
                fileMenu.openWithApps = root.downloadedModel.openWithApps(index)
                fileMenu.hasServerLink = root.downloadedModel.hasServerLink(index)
                // Right-align with the "more" button so the menu stays inside the window
                fileMenu.popup(anchor, anchor === fileRow.moreButton ? anchor.width - fileMenu.width : x, y)
            }
        }

        EnforcedPlainTextLabel {
            anchors.centerIn: parent
            width: parent.width - 2 * Style.standardSpacing
            visible: fileList.count === 0 && !root.downloadedModel.loading
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            text: root.downloadedModel.searchText !== "" ? qsTr("No downloaded file matches the search.")
                                                         : qsTr("Nothing is downloaded. Files are downloaded from the server when you open them.")
            color: palette.placeholderText
        }
    }

    DownloadedFileMenu {
        id: fileMenu
        objectName: "downloadedFileMenu"
        downloadedModel: root.downloadedModel
    }
}
