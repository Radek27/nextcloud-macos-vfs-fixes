/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQml
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

import Style
import "../../tray"

// One entry of the activity window. Usually a single row; entries about three or more files show
// "N files" and list the files below when expanded; server entries about exactly two files show
// both files as normal rows.
Column {
    id: root

    property var activityModel: null   // ActivityListModel (source model, takes activityIndex)
    property var sortedModel: null     // SortedActivityListModel (groups)
    property color accentColor: Style.accentColor

    // Default action of the activity (messages, placeholders), handled by the list
    signal defaultActionRequested(int activityIndex)

    readonly property bool isMessage: model.category === "message"
    readonly property bool isDummy: model.timeSection === ""
    // Last row when the list stopped at its limit
    readonly property bool isLoadMore: model.objectType === "activity_fetch_more_activities"
    readonly property bool isLocalGroup: model.groupCount > 0
    readonly property bool isServerMulti: !isLocalGroup && model.objectCount > 1
    // Searching or grouping turned off: an entry about several files shows (only its matching) files as normal rows
    readonly property string searchText: sortedModel ? sortedModel.searchText : ""
    readonly property bool grouping: sortedModel ? sortedModel.grouping : true
    readonly property bool isSplit: isServerMulti && (model.objectCount === 2 || searchText !== "" || !grouping)
    readonly property bool isExpandable: isLocalGroup || (isServerMulti && !isSplit)
    readonly property bool isSingleFile: model.fileName !== "" && !isMessage && !isLocalGroup && !isServerMulti
    readonly property bool isChatActivity: model.objectType === "chat" || model.objectType === "room" || model.objectType === "call"
    property bool talkReplyVisible: false

    readonly property string headerFolder: isLocalGroup ? model.groupFolder : model.parentFolder

    // Inside the Repeater below "model" is the Repeater's own data, so the rows use these
    readonly property bool expanded: model.groupExpanded
    readonly property string summaryText: model.activitySummary
    readonly property bool unread: model.isUnread
    readonly property string categoryName: model.category
    readonly property string kind: model.changeKind

    // Files listed under the entry: {activityIndex, objectIndex, fileName, folder, relativeTime, exactTime}
    readonly property var childFiles: {
        if (isLocalGroup) {
            return model.groupMembers
        }
        if (!isServerMulti) {
            return []
        }
        const needle = searchText.toLowerCase()
        return model.objects.filter(object => needle === "" || object.fileName.toLowerCase().includes(needle)).map(object => ({
            activityIndex: model.activityIndex,
            objectIndex: object.objectIndex,
            fileName: object.fileName,
            folder: object.folder,
            relativeTime: model.relativeTime,
            exactTime: model.exactTime,
        }))
    }

    readonly property string headerTitle: {
        if (isLoadMore) {
            return qsTr("Load older activities")
        }
        if (isLocalGroup) {
            //: %1 is the number of files folded into one row, always 3 or more
            return qsTr("%1 files").arg(model.groupCount)
        }
        if (model.fileName !== "" && !isMessage) {
            return model.fileName
        }
        return model.subject !== "" ? model.subject : model.message
    }

    readonly property string headerSubtitle: {
        if (isLoadMore) {
            return qsTr("Only the newest activities are loaded at first")
        }
        return model.activitySummary !== headerTitle ? model.activitySummary : ""
    }

    // Full path for the tooltip, "Documents/Photos/" for a folder of files or "Documents/Photos/a.jpg"
    function pathForTooltip(folder, fileName) {
        return folder === "" ? "" : folder + "/" + fileName
    }

    function tooltipLines(lines) {
        return lines.filter(line => line !== undefined && line !== "").join("\n")
    }

    function openFileMenu(anchor, x, y, activityIndex, objectIndex, row) {
        if (!root.activityModel) {
            return
        }
        const info = root.activityModel.activityFileInfo(activityIndex, objectIndex)
        fileMenu.activityIndex = activityIndex
        fileMenu.objectIndex = objectIndex
        fileMenu.hasLocalFile = info.hasLocalFile
        fileMenu.hasServerLink = info.hasLink
        fileMenu.isDeleted = info.isDeleted
        fileMenu.downloadState = info.downloadState
        fileMenu.openWithApps = info.hasLocalFile ? root.activityModel.openWithApps(activityIndex, objectIndex) : []
        fileMenu.row = row
        // Right-align with the "more" button so the menu stays inside the window
        const menuX = anchor === row.moreButton ? anchor.width - fileMenu.width : x
        fileMenu.popup(anchor, menuX, y)
    }

    TimelineFileRow {
        id: headerRow
        objectName: "timelineHeaderRow"

        width: root.width
        visible: !root.isSplit
        accentColor: root.accentColor
        title: root.headerTitle
        subtitle: root.headerSubtitle
        folder: root.isLoadMore ? "" : root.headerFolder
        time: root.isLoadMore ? "" : model.relativeTime
        // The full path, the server sentence of multi-file entries and the exact time behind "4 hours ago"
        tooltipText: root.tooltipLines([root.pathForTooltip(root.headerFolder, root.isSingleFile ? model.fileName : ""),
                                        root.isServerMulti ? model.fullSubject : "",
                                        model.exactTime])
        unread: model.isUnread
        needsAttention: model.needsAttention
        tileFileName: root.isServerMulti ? model.objectName : model.fileName
        thumbnail: model.thumbnail
        iconSource: model.icon
        category: model.category
        objectCount: root.isLocalGroup ? model.groupCount : model.objectCount
        changeKind: root.isMessage ? "" : model.changeKind
        toggleText: root.isExpandable ? (model.groupExpanded ? qsTr("hide ▴") : qsTr("show ▾")) : ""
        showMoreButton: root.isSingleFile || (root.isMessage && hovered)
        showDeleteButton: model.isDeletableMessage
        showDismissButton: model.isDismissable && !model.isDeletableMessage
        menuOpen: (fileMenu.visible && fileMenu.row === headerRow) || messageMenu.visible

        onToggleRequested: if (root.sortedModel) root.sortedModel.toggleGroup(model.groupKey)
        onDeleteRequested: if (root.activityModel) root.activityModel.deleteMessage(model.activityIndex)
        onDismissRequested: if (root.activityModel) root.activityModel.slotTriggerDismiss(model.activityIndex)
        onMenuRequested: (anchor, x, y) => {
            if (root.isMessage) {
                messageMenu.popup(anchor, anchor === headerRow.moreButton ? anchor.width - messageMenu.width : x, y)
            } else if (root.isSingleFile) {
                root.openFileMenu(anchor, x, y, model.activityIndex, -1, headerRow)
            }
        }
        onClicked: {
            if (root.isLoadMore) {
                root.activityModel.loadOlderActivities()
            } else if (root.isExpandable) {
                root.sortedModel.toggleGroup(model.groupKey)
            } else if (!root.isSingleFile) {
                root.defaultActionRequested(model.activityIndex)
            }
            // A file opens on double-click, like in Finder
        }
        onDoubleClicked: {
            if (root.isSingleFile && root.activityModel) {
                // Opens only files that are on this computer
                root.activityModel.openActivityFile(model.activityIndex, -1)
            }
        }

        // Accept / Decline and other notification actions, Talk reply
        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: Style.extraSmallSpacing
            spacing: Style.smallSpacing
            visible: model.linksForActionButtons.length > 0 && !root.isDummy

            ActivityItemActions {
                displayActions: model.displayActions
                objectType: model.objectType
                linksForActionButtons: model.linksForActionButtons
                linksContextMenu: model.linksContextMenu
                maxActionButtons: root.activityModel ? root.activityModel.maxActionButtons : 0
                talkReplyButtonVisible: model.messageSent === "" && !root.talkReplyVisible

                onTriggerAction: actionIndex => {
                    if (root.activityModel) {
                        root.activityModel.slotTriggerAction(model.activityIndex, actionIndex)
                    }
                }
                onShowReplyField: root.talkReplyVisible = true
            }

            Item {
                Layout.fillWidth: true
            }
        }

        Loader {
            active: root.isChatActivity && root.talkReplyVisible && model.conversationToken !== "" && model.messageSent === ""
            visible: active
            Layout.preferredWidth: Style.talkReplyTextFieldPreferredWidth
            Layout.preferredHeight: Style.talkReplyTextFieldPreferredHeight

            sourceComponent: TalkReplyTextField {
                accentColor: root.accentColor
                onSendReply: {
                    if (root.activityModel) {
                        root.activityModel.sendReplyMessage(model.activityIndex, model.conversationToken, reply, model.messageId)
                        root.talkReplyVisible = false
                    }
                }
            }
        }

        EnforcedPlainTextLabel {
            Layout.fillWidth: true
            visible: model.messageSent !== ""
            text: model.messageSent
            elide: Text.ElideRight
            font.pixelSize: Style.subLinePixelSize
            color: palette.placeholderText
        }
    }

    // The files of the entry: compact rows when expanded, normal rows for two-file server entries
    Repeater {
        model: root.isSplit || (root.isExpandable && root.expanded) ? root.childFiles : []

        delegate: TimelineFileRow {
            id: childRow
            required property var modelData

            width: root.width
            accentColor: root.accentColor
            compact: !root.isSplit
            title: modelData.fileName
            subtitle: root.isSplit ? root.summaryText : ""
            folder: root.isSplit || modelData.folder !== root.headerFolder ? modelData.folder : ""
            time: root.isSplit || root.isLocalGroup ? modelData.relativeTime : ""
            unread: root.isSplit && root.unread
            tileFileName: modelData.fileName
            tooltipText: root.tooltipLines([root.pathForTooltip(modelData.folder, modelData.fileName), modelData.exactTime])
            category: root.categoryName
            changeKind: root.isSplit ? root.kind : ""
            showMoreButton: true
            menuOpen: fileMenu.visible && fileMenu.row === childRow

            // A file opens on double-click, like in Finder
            onDoubleClicked: root.activityModel.openActivityFile(modelData.activityIndex, modelData.objectIndex)
            onMenuRequested: (anchor, x, y) => root.openFileMenu(anchor, x, y, modelData.activityIndex, modelData.objectIndex, childRow)
        }
    }

    TimelineFileMenu {
        id: fileMenu
        property Item row: null
        activityModel: root.activityModel
    }

    TimelineMessageMenu {
        id: messageMenu
        activityModel: root.activityModel
        activityIndex: model.activityIndex
        fileName: model.fileName
        hasLocalFile: model.openablePath !== ""
        hasLink: model.link !== "" || model.fileId > 0
        deletable: model.isDeletableMessage
    }
}
