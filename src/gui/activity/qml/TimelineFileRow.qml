/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Style
import "../../tray"

// One visual row of the activity window: tile, title, small subtitle and buttons on the right.
// Used for whole activities and, in compact form, for the files listed under a folded row.
ItemDelegate {
    id: root

    property string title: ""
    property string subtitle: ""
    property string tooltipText: ""
    property bool compact: false          // file listed under a folded row
    property bool unread: false
    property bool needsAttention: false
    property color accentColor: Style.accentColor

    // Tile
    property string tileFileName: ""
    property var thumbnail: undefined
    property string iconSource: ""
    property string category: ""
    property int objectCount: 1
    property string changeKind: ""

    // "show ▾" / "hide ▴" after the subtitle; empty for no toggle
    property string toggleText: ""
    property bool showMoreButton: false
    property bool showDeleteButton: false
    property bool showDismissButton: false
    property bool menuOpen: false

    readonly property alias moreButton: moreButton
    /// True when the title doesn't fit and is shown shortened with "…"
    readonly property bool titleTruncated: titleLabel.truncated
    // Extra content below the subtitle, e.g. Accept/Decline buttons
    default property alias extraContent: textColumn.data

    signal menuRequested(Item anchor, real x, real y)
    signal toggleRequested()
    signal deleteRequested()
    signal dismissRequested()

    // Badge per kind of change, drawn in the text colour so it shows in light and dark mode
    readonly property string badgeIcon: {
        switch (changeKind) {
        case "created": return "image://svgimage-custom-color/add.svg/" + palette.text
        case "edited":
        case "renamed": return "image://svgimage-custom-color/edit.svg/" + palette.text
        case "deleted": return "image://svgimage-custom-color/delete.svg/" + palette.text
        case "moved": return "image://svgimage-custom-color/arrow-right.svg/" + palette.text
        case "restored": return "image://svgimage-custom-color/backup.svg/" + palette.text
        case "shared": return "image://svgimage-custom-color/share.svg/" + palette.text
        case "commented": return "image://svgimage-custom-color/comment.svg/" + palette.text
        case "tagged": return "image://svgimage-custom-color/label.svg/" + palette.text
        default: return ""
        }
    }

    hoverEnabled: true
    padding: 0
    topPadding: compact ? Style.extraSmallSpacing : Style.smallSpacing
    bottomPadding: topPadding
    leftPadding: (compact ? Style.activityTileSize + Style.standardSpacing : 0) + Style.standardSpacing
    rightPadding: Style.smallSpacing

    Accessible.role: Accessible.ListItem
    Accessible.name: subtitle !== "" ? title + ", " + subtitle : title
    // Files open on double-click (like Finder); the press action and Return do both, so they still open a file
    Accessible.onPressAction: {
        root.clicked()
        root.doubleClicked()
    }
    Keys.onReturnPressed: root.doubleClicked()
    Keys.onEnterPressed: root.doubleClicked()
    // A click selects the row (focus ring) instead of opening the file
    focusPolicy: Qt.StrongFocus

    // Native tooltip: the in-window one was drawn half transparent over the rows
    ToolTip {
        popupType: Qt.platform.os === "windows" ? Popup.Item : Popup.Native
        visible: root.hovered && root.tooltipText !== "" && !moreButton.hovered
        delay: Qt.styleHints.mousePressAndHoldInterval
        text: root.tooltipText
    }

    background: Rectangle {
        radius: Style.mediumRoundedButtonRadius
        color: root.hovered || root.activeFocus ? palette.alternateBase
                                                : root.needsAttention ? Style.activityAttentionTint : "transparent"
        border.width: root.activeFocus ? Style.normalBorderWidth : 0
        border.color: palette.highlight
    }

    TapHandler {
        acceptedButtons: Qt.RightButton
        onTapped: eventPoint => root.menuRequested(root, eventPoint.position.x, eventPoint.position.y)
    }

    contentItem: RowLayout {
        spacing: Style.standardSpacing

        // Unread marker, drawn in the left padding
        Rectangle {
            Layout.preferredWidth: Style.activityUnreadDotSize
            Layout.preferredHeight: Style.activityUnreadDotSize
            Layout.alignment: Qt.AlignVCenter
            Layout.leftMargin: -Style.standardSpacing + Style.extraSmallSpacing
            Layout.rightMargin: -Style.standardSpacing + Style.activityUnreadDotSize
            radius: width / 2
            color: root.accentColor
            opacity: root.unread ? 1 : 0
        }

        // File tile or preview with a small badge saying what happened
        Item {
            readonly property int size: root.compact ? Style.activityTileChildSize : Style.activityTileSize

            Layout.preferredWidth: size
            Layout.preferredHeight: size
            Layout.alignment: Qt.AlignVCenter

            ActivityFileTile {
                anchors.fill: parent
                fileName: root.tileFileName
                thumbnail: root.thumbnail
                iconSource: root.iconSource
                category: root.category
                objectCount: root.objectCount
                accentColor: root.accentColor
            }

            Rectangle {
                visible: !root.compact && root.badgeIcon !== ""
                width: parent.width * 0.5
                height: width
                radius: width / 2
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.rightMargin: -width * 0.3
                anchors.bottomMargin: -width * 0.3
                color: palette.window
                border.width: Style.normalBorderWidth
                border.color: Style.wizardRowBorder

                Image {
                    anchors.centerIn: parent
                    width: parent.width * 0.6
                    height: width
                    source: root.badgeIcon
                    fillMode: Image.PreserveAspectFit
                    sourceSize.width: Style.activityTileSourceSize / 2
                    sourceSize.height: Style.activityTileSourceSize / 2
                    mipmap: true
                }
            }
        }

        ColumnLayout {
            id: textColumn
            Layout.fillWidth: true
            Layout.alignment: Qt.AlignVCenter
            spacing: Style.extraSmallSpacing

            EnforcedPlainTextLabel {
                id: titleLabel
                Layout.fillWidth: true
                text: root.title
                elide: Text.ElideMiddle
                maximumLineCount: 1
                font.pixelSize: root.compact ? Style.subLinePixelSize : Style.topLinePixelSize
                font.weight: root.compact ? Font.Normal : Font.Medium
                color: palette.text
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Style.smallSpacing
                visible: subtitleLabel.text !== "" || toggleLabel.visible

                EnforcedPlainTextLabel {
                    id: subtitleLabel
                    Layout.fillWidth: !toggleLabel.visible
                    Layout.maximumWidth: parent.width - (toggleLabel.visible ? toggleLabel.implicitWidth + Style.smallSpacing : 0)
                    text: root.subtitle
                    elide: Text.ElideRight
                    wrapMode: root.category === "message" ? Text.Wrap : Text.NoWrap
                    maximumLineCount: root.category === "message" ? 2 : 1
                    font.pixelSize: Style.subLinePixelSize
                    color: palette.placeholderText
                    visible: text !== ""
                }

                EnforcedPlainTextLabel {
                    id: toggleLabel
                    visible: root.toggleText !== ""
                    text: root.toggleText
                    font.pixelSize: Style.subLinePixelSize
                    color: root.accentColor

                    // MouseArea (not TapHandler) so the row's own click does not toggle a second time
                    MouseArea {
                        anchors.fill: parent
                        anchors.margins: -Style.extraSmallSpacing
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.toggleRequested()
                    }
                }

                Item {
                    Layout.fillWidth: toggleLabel.visible
                }
            }
        }

        Button {
            id: moreButton
            Layout.alignment: Qt.AlignVCenter
            Layout.preferredWidth: Style.activityListButtonWidth
            Layout.preferredHeight: root.compact ? Style.activityTileChildSize : Style.activityListButtonHeight
            visible: root.showMoreButton
            opacity: root.hovered || root.activeFocus || root.menuOpen ? 1 : Style.activityRowIdleButtonOpacity
            flat: true
            display: Button.IconOnly
            icon.source: "image://svgimage-custom-color/more.svg/" + palette.buttonText
            icon.width: Style.activityListButtonIconSize
            icon.height: Style.activityListButtonIconSize
            Accessible.name: qsTr("More actions")
            onClicked: root.menuRequested(moreButton, 0, moreButton.height)
        }

        Button {
            Layout.alignment: Qt.AlignVCenter
            Layout.preferredWidth: Style.activityListButtonWidth
            Layout.preferredHeight: Style.activityListButtonHeight
            visible: root.showDeleteButton
            flat: true
            display: Button.IconOnly
            icon.source: "image://svgimage-custom-color/delete.svg/" + (hovered ? Style.errorBoxBackgroundColor : palette.buttonText)
            icon.width: Style.activityListButtonIconSize
            icon.height: Style.activityListButtonIconSize
            Accessible.name: qsTr("Delete")
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Delete")
            onClicked: root.deleteRequested()
        }

        Button {
            Layout.alignment: Qt.AlignVCenter
            Layout.preferredWidth: Style.activityListButtonWidth
            Layout.preferredHeight: Style.activityListButtonHeight
            visible: root.showDismissButton
            flat: true
            display: Button.IconOnly
            icon.source: "image://svgimage-custom-color/clear.svg/" + palette.buttonText
            icon.width: Style.activityListButtonIconSize
            icon.height: Style.activityListButtonIconSize
            Accessible.name: qsTr("Dismiss")
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Dismiss")
            onClicked: root.dismissRequested()
        }
    }
}
