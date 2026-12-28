/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Style
import com.nextcloud.desktopclient
import "../.."

WizardStyledWindow {
    id: root

    property var account: null
    property var activityUser: null
    property var activityModel: null
    property var syncStatusModel: null
    readonly property string headline: qsTr("Activities")
    // The "On this Mac" list of downloaded files replaces the activity list while its chip is selected
    property bool showOnThisMac: false
    readonly property bool onThisMacAvailable: root.activityUser !== null && root.activityUser.hasFileProvider === true
    readonly property alias downloadedModel: downloadedModel

    title: ""
    width: Style.activitiesWindowWidth
    height: Style.activitiesWindowHeight
    minimumWidth: Style.wizardStandaloneWindowMinimumWidth
    minimumHeight: Style.wizardStandaloneWindowMinimumHeight

    function resetActivityList() {
        activityList.positionAtTop()
        activityList.sortedModel.refreshTimes()
        newActivitiesButtonLoader.active = false
    }

    DownloadedItemsModel {
        id: downloadedModel
        currentAccountId: root.account ? root.account.id : ""
    }

    Shortcut {
        sequences: [StandardKey.Cancel]
        onActivated: root.close()
    }

    Component.onCompleted: resetActivityList()

    onVisibleChanged: {
        if (visible) {
            resetActivityList()
        }
    }

    onActiveChanged: {
        if (active) {
            // Keep the scroll position: switching to Finder and back must not lose the place in older pages
            activityList.sortedModel.refreshTimes()
            // The downloaded files may have changed while the window was in the background
            if (showOnThisMac) {
                downloadedModel.refresh()
            }
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.leftMargin: Style.wizardWindowMargin
        anchors.rightMargin: Style.wizardWindowMargin
        anchors.topMargin: Style.wizardWindowTopMargin
        anchors.bottomMargin: Style.wizardWindowMargin
        spacing: Style.wizardSectionSpacing

        WindowAccountHeader {
            Layout.fillWidth: true
            title: root.headline
            user: root.account
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: Style.normalBorderWidth
            color: Style.wizardRowBorder
        }

        // Search and actions
        RowLayout {
            Layout.fillWidth: true
            spacing: Style.smallSpacing

            TextField {
                id: searchField
                objectName: "searchField"
                Layout.fillWidth: true
                placeholderText: root.showOnThisMac ? qsTr("Search downloaded files") : qsTr("Search activities")
                leftPadding: searchIcon.width + Style.standardSpacing * 1.5
                selectByMouse: true
                Accessible.name: placeholderText
                onTextChanged: searchDebounce.restart()
                Keys.onEscapePressed: event => {
                    if (text !== "") {
                        text = ""
                        event.accepted = true
                    } else {
                        event.accepted = false
                    }
                }

                Image {
                    id: searchIcon
                    anchors.left: parent.left
                    anchors.leftMargin: Style.standardSpacing
                    anchors.verticalCenter: parent.verticalCenter
                    width: Style.activityListButtonIconSize
                    height: width
                    source: "image://svgimage-custom-color/search.svg/" + palette.placeholderText
                    sourceSize.width: 32
                    sourceSize.height: 32
                }

                Timer {
                    id: searchDebounce
                    interval: 200
                    onTriggered: {
                        activityList.sortedModel.searchText = searchField.text.trim()
                        downloadedModel.searchText = searchField.text.trim()
                    }
                }
            }

            Button {
                flat: true
                visible: !root.showOnThisMac && activityList.sortedModel.unreadMessageCount > 0
                text: qsTr("Mark all read")
                font.pixelSize: Style.subLinePixelSize
                Accessible.name: qsTr("Mark all messages as read")
                onClicked: if (root.activityModel) root.activityModel.markAllRead()
            }

            // Group similar file changes ("4 files") or list every file as its own row
            Button {
                id: groupingButton
                objectName: "groupingButton"
                readonly property color accent: root.account ? root.account.accentColor : Style.accentColor
                visible: !root.showOnThisMac
                flat: true
                checkable: true
                checked: activityList.sortedModel.grouping
                display: Button.IconOnly
                icon.source: "image://svgimage-custom-color/activity-group.svg/" + (checked ? accent : palette.buttonText)
                icon.width: Style.activityListButtonIconSize
                icon.height: Style.activityListButtonIconSize
                Accessible.name: qsTr("Group similar changes")
                Accessible.checkable: true
                Accessible.checked: checked
                ToolTip.visible: hovered
                ToolTip.text: checked ? qsTr("Similar changes are grouped. Click to show every file.")
                                      : qsTr("Every file is shown. Click to group similar changes.")
                onToggled: activityList.sortedModel.grouping = checked

                background: Rectangle {
                    radius: Style.slightlyRoundedButtonRadius
                    color: groupingButton.checked ? Qt.rgba(groupingButton.accent.r, groupingButton.accent.g, groupingButton.accent.b, 0.18)
                                                  : Qt.rgba(palette.text.r, palette.text.g, palette.text.b, groupingButton.hovered ? 0.1 : 0)
                }
            }

            Button {
                flat: true
                display: Button.IconOnly
                icon.source: "image://svgimage-custom-color/external.svg/" + palette.buttonText
                icon.width: Style.activityListButtonIconSize
                icon.height: Style.activityListButtonIconSize
                Accessible.name: qsTr("Open all activity in the browser")
                ToolTip.visible: hovered
                ToolTip.text: qsTr("Open all activity in the browser")
                onClicked: if (root.activityModel) root.activityModel.openActivityAppInBrowser()
            }
        }

        // Category filters
        RowLayout {
            objectName: "categoryChips"
            Layout.fillWidth: true
            spacing: Style.smallSpacing

            Repeater {
                model: [
                    { key: "all", label: qsTr("All"), count: 0 },
                    { key: "files", label: qsTr("Files"), count: 0 },
                    { key: "messages", label: qsTr("Messages"), count: activityList.sortedModel.unreadMessageCount },
                    { key: "shares", label: qsTr("Shares"), count: 0 },
                    { key: "issues", label: qsTr("Issues"), count: activityList.sortedModel.issueCount },
                    { key: "onthismac", label: qsTr("On this Mac"), count: 0 },
                ]

                delegate: Button {
                    id: chip
                    required property var modelData

                    objectName: "categoryChip_" + modelData.key

                    readonly property bool selected: root.showOnThisMac ? modelData.key === "onthismac"
                                                                        : activityList.sortedModel.categoryFilter === modelData.key
                    readonly property color chipAccent: root.account ? root.account.accentColor : Style.accentColor

                    text: modelData.count > 0 ? modelData.label + "  " + modelData.count : modelData.label
                    visible: modelData.key !== "onthismac" || root.onThisMacAvailable
                    checkable: true
                    checked: selected
                    font.pixelSize: Style.subLinePixelSize
                    topPadding: Style.extraSmallSpacing
                    bottomPadding: Style.extraSmallSpacing
                    leftPadding: Style.standardSpacing
                    rightPadding: Style.standardSpacing
                    Accessible.name: text
                    onClicked: {
                        if (modelData.key === "onthismac") {
                            root.showOnThisMac = true
                            downloadedModel.refresh()
                            return
                        }
                        root.showOnThisMac = false
                        activityList.sortedModel.categoryFilter = modelData.key
                        activityList.positionAtTop()
                    }

                    background: Rectangle {
                        radius: height / 2
                        color: chip.selected ? chip.chipAccent
                                             : Qt.rgba(palette.text.r, palette.text.g, palette.text.b, chip.hovered ? 0.14 : 0.07)
                    }

                    contentItem: Text {
                        text: chip.text
                        font: chip.font
                        color: chip.selected ? "white" : palette.buttonText
                        horizontalAlignment: Text.AlignHCenter
                        verticalAlignment: Text.AlignVCenter
                    }
                }
            }

            Item {
                Layout.fillWidth: true
            }

            Button {
                id: deleteAllButton
                property bool armed: false

                flat: true
                visible: !root.showOnThisMac && activityList.sortedModel.categoryFilter === "messages" && activityList.sortedModel.messageCount > 0
                text: armed ? qsTr("Click again to delete all") : qsTr("Delete all")
                font.pixelSize: Style.subLinePixelSize
                palette.buttonText: armed ? Style.errorBoxBackgroundColor : (root.account ? root.account.accentColor : Style.accentColor)
                Accessible.name: qsTr("Delete all messages")
                onClicked: {
                    if (!armed) {
                        armed = true
                        disarmTimer.restart()
                        return
                    }
                    armed = false
                    if (root.activityModel) {
                        root.activityModel.deleteAllMessages()
                    }
                }

                Timer {
                    id: disarmTimer
                    interval: 3000
                    onTriggered: deleteAllButton.armed = false
                }
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: Style.normalBorderWidth
            color: Style.wizardRowBorder
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            ActivityList {
                id: activityList
                objectName: "activityList"

                anchors.fill: parent
                visible: !root.showOnThisMac
                activeFocusOnTab: true
                timeline: true
                accentColor: root.account ? root.account.accentColor : Style.accentColor
                model: root.activityModel
                onOpenFile: Qt.openUrlExternally(filePath)
                onActivityItemClicked: {
                    if (root.activityModel) {
                        root.activityModel.slotTriggerDefaultAction(index)
                    }
                }

                Connections {
                    target: root.activityModel

                    function onInteractiveActivityReceived() {
                        if (!activityList.atYBeginning) {
                            newActivitiesButtonLoader.active = true
                        }
                    }
                }
            }

            Loader {
                id: newActivitiesButtonLoader
                objectName: "newActivitiesButtonLoader"

                anchors.top: activityList.top
                anchors.topMargin: Style.smallSpacing
                anchors.horizontalCenter: activityList.horizontalCenter
                width: Style.newActivitiesButtonWidth
                height: Style.newActivitiesButtonHeight
                z: 1
                active: false

                sourceComponent: Button {
                    id: newActivitiesButton

                    anchors.fill: parent
                    hoverEnabled: true
                    padding: Style.smallSpacing
                    text: qsTr("New activities")
                    icon.source: "image://svgimage-custom-color/expand-less-black.svg/" + Style.currentUserHeaderTextColor
                    icon.width: Style.activityListButtonIconSize
                    icon.height: Style.activityListButtonIconSize
                    Accessible.role: Accessible.Button
                    Accessible.name: text
                    Accessible.onPressAction: newActivitiesButton.clicked()
                    onClicked: {
                        activityList.scrollToTop()
                        newActivitiesButtonLoader.active = false
                    }

                    Timer {
                        id: newActivitiesButtonDisappearTimer

                        interval: Style.newActivityButtonDisappearTimeout
                        running: newActivitiesButtonLoader.active && !newActivitiesButton.hovered
                        repeat: false
                        onTriggered: fadeoutActivitiesButtonDisappear.running = true
                    }

                    OpacityAnimator {
                        id: fadeoutActivitiesButtonDisappear

                        target: newActivitiesButton
                        from: 1
                        to: 0
                        duration: Style.newActivityButtonDisappearFadeTimeout
                        loops: 1
                        running: false
                        onFinished: newActivitiesButtonLoader.active = false
                    }
                }
            }

            // The footer says the same, but only at the end of the list: older activities often only make a
            // group above bigger (all the files of an app), and nothing else would tell that loading goes on
            Rectangle {
                objectName: "activitiesLoadingBar"
                anchors.bottom: activityList.bottom
                anchors.bottomMargin: Style.smallSpacing
                anchors.horizontalCenter: activityList.horizontalCenter
                width: Math.min(loadingBarRow.implicitWidth + 2 * Style.standardSpacing, activityList.width - 2 * Style.smallSpacing)
                height: Style.newActivitiesButtonHeight
                z: 1
                radius: height / 2
                color: palette.window
                border.width: Style.normalBorderWidth
                border.color: Style.wizardRowBorder
                visible: activityList.visible && activityList.loadingActivities && activityList.count > 0 && !activityList.atYEnd

                Row {
                    id: loadingBarRow
                    anchors.centerIn: parent
                    spacing: Style.smallSpacing

                    BusyIndicator {
                        width: Style.activityListButtonIconSize
                        height: Style.activityListButtonIconSize
                        running: parent.parent.visible
                    }

                    Label {
                        anchors.verticalCenter: parent.verticalCenter
                        textFormat: Text.PlainText
                        text: activityList.loadingText
                        font.pixelSize: Style.subLinePixelSize
                        color: palette.placeholderText
                        Accessible.role: Accessible.StaticText
                    }
                }
            }

            OnThisMacView {
                objectName: "onThisMacView"
                anchors.fill: parent
                visible: root.showOnThisMac
                downloadedModel: downloadedModel
                accentColor: root.account ? root.account.accentColor : Style.accentColor
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.preferredHeight: Style.normalBorderWidth
            color: Style.wizardRowBorder
        }

        SyncingNowList {
            objectName: "syncingNow"
            Layout.fillWidth: true
            transfersModel: root.syncStatusModel ? root.syncStatusModel.fileTransfers : null
            accentColor: root.account ? root.account.accentColor : Style.accentColor
        }

        SyncStatus {
            id: syncStatus

            Layout.fillWidth: true
            accentColor: root.account ? root.account.accentColor : Style.accentColor
            syncStatusModel: root.syncStatusModel
            user: root.activityUser
            activityListModel: root.activityModel
            onFailedClicked: {
                root.showOnThisMac = false
                activityList.sortedModel.categoryFilter = "issues"
                activityList.positionAtTop()
            }
        }
    }
}
