/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtQuick.Controls

import Style
import com.nextcloud.desktopclient as NC
import "../../tray"

ScrollView {
    id: controlRoot
    property alias model: sortedActivityList.sourceModel
    property alias count: activityList.count
    property alias atYBeginning : activityList.atYBeginning
    readonly property alias atYEnd: activityList.atYEnd
    readonly property bool loadingActivities: model !== null && (model.loadingActivities || sortedActivityList.loadingOlderActivities)
    // "Loading activities …", with how many arrived and how far back: they may only make a group bigger
    readonly property string loadingText: {
        const read = sortedActivityList.activitiesReadWhileLoading
        const oldest = model ? model.oldestLoadedActivityTime : undefined
        if (read <= 0 || !oldest || isNaN(oldest.getTime())) {
            return qsTr("Loading activities …")
        }
        //: %n is how many activities arrived so far, %1 the date of the oldest one
        return qsTr("Loading activities … %n read, back to %1", "", read).arg(Qt.formatDate(oldest, "d MMM yyyy"))
    }
    property bool isFileActivityList: false
    // Activity window: time sections, filters, search and folded groups
    property bool timeline: false
    readonly property alias sortedModel: sortedActivityList
    property int iconSize: Style.trayListItemIconSize
    property color accentColor: Style.accentColor
    property int delegateHorizontalPadding: 0

    property bool scrollingToTop: false

    function scrollToTop() {
        // Triggers activation of repeating upward flick timer
        scrollingToTop = true
    }

    function positionAtTop() {
        scrollingToTop = false
        activityList.currentIndex = -1
        activityList.positionViewAtBeginning()
    }

    signal openFile(string filePath)
    signal activityItemClicked(int index)

    contentWidth: availableWidth
    leftPadding: 0
    topPadding: 0
    bottomPadding: 0
    rightPadding: ScrollBar.vertical.width
    
    focus: false

    ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
    ScrollBar.vertical.policy: ScrollBar.AlwaysOn
    ScrollBar.vertical.width: Math.max(ScrollBar.vertical.implicitWidth, Style.minimumScrollBarWidth)
    ScrollBar.vertical.minimumSize: Style.minimumScrollBarThumbSize

    data: NC.WheelHandler {
        target: controlRoot.contentItem
        onWheel: {
            scrollingToTop = false
        }
    }

    ListView {
        id: activityList
        objectName: "activityListView"

        Accessible.role: Accessible.List
        Accessible.name: qsTr("Activity list")

        keyNavigationEnabled: true
        clip: true
        spacing: 0
        currentIndex: -1
        interactive: true

        Timer {
            id: repeatUpFlickTimer
            interval: Style.activityListScrollToTopTimerInterval
            running: controlRoot.scrollingToTop
            repeat: true
            onTriggered: {
                if (!activityList.atYBeginning) {
                    activityList.flick(0, Style.activityListScrollToTopVelocity)
                } else {
                    controlRoot.scrollingToTop = false
                }
            }
        }

        highlight: Rectangle {
            id: activityHover
            anchors.fill: activityList.currentItem
            color: palette.highlight
            radius: Style.mediumRoundedButtonRadius
            visible: activityList.activeFocus && activityList.currentItem !== null
        }

        highlightFollowsCurrentItem: true
        highlightMoveDuration: 0
        highlightResizeDuration: 0
        highlightRangeMode: ListView.ApplyRange
        preferredHighlightBegin: 0
        preferredHighlightEnd: controlRoot.height

        model: NC.SortedActivityListModel {
            id: sortedActivityList
            timeline: controlRoot.timeline
        }

        section.property: controlRoot.timeline ? "timeSection" : ""
        section.criteria: ViewSection.FullString
        section.delegate: controlRoot.timeline ? sectionHeader : null

        Component {
            id: sectionHeader

            Item {
                required property string section

                readonly property bool isAttention: section === "attention"

                width: ListView.view ? ListView.view.width : 0
                height: section === "" ? 0 : sectionLabel.implicitHeight + Style.standardSpacing + Style.smallSpacing
                visible: section !== ""

                EnforcedPlainTextLabel {
                    id: sectionLabel
                    anchors.left: parent.left
                    anchors.leftMargin: Style.standardSpacing
                    anchors.bottom: parent.bottom
                    anchors.bottomMargin: Style.smallSpacing
                    text: {
                        // One section per month for activity older than 30 days: "older:2026-11"
                        if (parent.section.startsWith("older:")) {
                            const year = parseInt(parent.section.substring(6, 10))
                            const month = parseInt(parent.section.substring(11, 13))
                            const monthName = Qt.locale().standaloneMonthName(month - 1, Locale.LongFormat)
                            //: %1 is a month name, %2 a year, e.g. "November 2025"
                            return year === new Date().getFullYear() ? monthName : qsTr("%1 %2").arg(monthName).arg(year)
                        }
                        switch (parent.section) {
                        case "attention": return qsTr("Needs attention")
                        case "today": return qsTr("Today")
                        case "yesterday": return qsTr("Yesterday")
                        case "week": return qsTr("Last 7 days")
                        case "month": return qsTr("Last 30 days")
                        case "older": return qsTr("Older")
                        default: return ""
                        }
                    }
                    font.pixelSize: Style.subLinePixelSize
                    font.weight: Font.DemiBold
                    font.capitalization: Font.AllUppercase
                    font.letterSpacing: 0.5
                    color: parent.isAttention ? Style.activityAttentionLabel : palette.placeholderText
                }
            }
        }

        delegate: controlRoot.timeline ? timelineDelegate : classicDelegate

        // Activity window: loading, "Load older activities", retry, end of the list
        footer: controlRoot.timeline ? timelineFooter : null

        // Scrolling to the end loads the next page. Only when the rows changed since the last time, so a page
        // with nothing for the current filter does not load the next one and the next one on its own.
        property int autoLoadedAtCount: -1
        onAtYEndChanged: {
            const source = controlRoot.model
            if (!controlRoot.timeline || !atYEnd || !source || count === 0 || contentHeight <= height
                    || count === autoLoadedAtCount
                    || !source.olderActivitiesAvailable || source.loadingActivities || sortedActivityList.loadingOlderActivities) {
                return
            }
            autoLoadedAtCount = count
            sortedActivityList.loadOlderActivities()
        }

        Component {
            id: timelineFooter

            Item {
                id: pagingFooter
                readonly property var source: controlRoot.model
                readonly property bool loading: controlRoot.loadingActivities
                readonly property bool failed: source !== null && !loading && source.activityLoadFailed
                readonly property bool canLoadOlder: source !== null && !loading && !failed && source.olderActivitiesAvailable
                readonly property bool allLoaded: source !== null && !loading && !failed && source.allActivitiesLoaded
                readonly property string sinceText: {
                    const oldest = source ? source.oldestLoadedActivityTime : undefined
                    if (!oldest || isNaN(oldest.getTime())) {
                        return ""
                    }
                    //: %1 is the date and time of the oldest activity in the list
                    return qsTr("Showing activity since %1").arg(Qt.formatDateTime(oldest, "d MMM yyyy, hh:mm"))
                }

                width: activityList.width
                height: activityList.count > 0 ? Style.activityListFooterHeight : 0
                visible: activityList.count > 0

                Column {
                    anchors.centerIn: parent
                    spacing: Style.extraSmallSpacing

                    Row {
                        anchors.horizontalCenter: parent.horizontalCenter
                        spacing: Style.smallSpacing
                        visible: pagingFooter.loading

                        BusyIndicator {
                            width: Style.activityListButtonIconSize
                            height: Style.activityListButtonIconSize
                            running: parent.visible
                        }

                        EnforcedPlainTextLabel {
                            anchors.verticalCenter: parent.verticalCenter
                            text: controlRoot.loadingText
                            font.pixelSize: Style.subLinePixelSize
                            color: palette.placeholderText
                        }
                    }

                    Button {
                        objectName: "loadOlderActivitiesButton"
                        anchors.horizontalCenter: parent.horizontalCenter
                        visible: pagingFooter.canLoadOlder || pagingFooter.failed
                        flat: true
                        text: pagingFooter.failed ? qsTr("Could not load activities. Try again") : qsTr("Load older activities")
                        font.pixelSize: Style.subLinePixelSize
                        palette.buttonText: pagingFooter.failed ? Style.errorBoxBackgroundColor : controlRoot.accentColor
                        Accessible.name: text
                        // Goes on until a new row shows: older activities may only make the groups above bigger
                        onClicked: sortedActivityList.loadOlderActivities()
                    }

                    EnforcedPlainTextLabel {
                        anchors.horizontalCenter: parent.horizontalCenter
                        visible: text !== "" && !pagingFooter.loading
                        text: pagingFooter.allLoaded ? qsTr("No older activity") : pagingFooter.sinceText
                        font.pixelSize: Style.subLinePixelSize
                        color: palette.placeholderText
                    }
                }
            }
        }

        Component {
            id: timelineDelegate

            TimelineActivityItem {
                width: activityList.contentItem.width
                activityModel: controlRoot.model
                sortedModel: sortedActivityList
                accentColor: controlRoot.accentColor

                onDefaultActionRequested: activityIndex => controlRoot.activityItemClicked(activityIndex)
            }
        }

        Component {
            id: classicDelegate

            ActivityItem {
                background: null
                width: activityList.contentItem.width

                isFileActivityList: controlRoot.isFileActivityList
                accentColor: controlRoot.accentColor
                activityModel: controlRoot.model
                iconSize: controlRoot.iconSize
                flickable: activityList
                onHoveredChanged: if (hovered) {
                    // When we set the currentIndex the list view will scroll...
                    // unless we tamper with the preferred highlight points to stop this.
                    const savedPreferredHighlightBegin = activityList.preferredHighlightBegin;
                    const savedPreferredHighlightEnd = activityList.preferredHighlightEnd;
                    // Set overkill values to make sure no scroll happens when we hover with mouse
                    activityList.preferredHighlightBegin = -controlRoot.height;
                    activityList.preferredHighlightEnd = controlRoot.height * 2;

                    activityList.currentIndex = index

                    // Reset original values so keyboard navigation makes list view scroll
                    activityList.preferredHighlightBegin = savedPreferredHighlightBegin;
                    activityList.preferredHighlightEnd = savedPreferredHighlightEnd;

                    forceActiveFocus();
                }
                onClicked: {
                    if (model.isCurrentUserFileActivity && model.openablePath) {
                        openFile("file://" + model.openablePath);
                    } else {
                        activityItemClicked(model.activityIndex)
                    }
                }
            }
        }

        Button {
            id: scrollToTopButton

            anchors.bottom: parent.bottom
            anchors.right: parent.right

            hoverEnabled: true
            padding: Style.smallSpacing

            Accessible.role: Accessible.Button
            Accessible.name: qsTr("Scroll to top")
            Accessible.onPressAction: scrollToTopButton.clicked()

            icon.source: "image://svgimage-custom-color/chevron-double-up.svg/" + palette.buttonText
            icon.width: Style.activityListButtonIconSize
            icon.height: Style.activityListButtonIconSize

            onClicked: controlRoot.scrollToTop()

            visible: !controlRoot.atYBeginning && controlRoot.contentHeight > controlRoot.height
        }

        Column {
            id: placeholderColumn
            width: parent.width * 0.8
            anchors.centerIn: parent
            visible: activityList.count === 0
            spacing: Style.standardSpacing

            Image {
                width: parent.width
                verticalAlignment: Image.AlignVCenter
                horizontalAlignment: Image.AlignHCenter
                fillMode: Image.PreserveAspectFit
                source: "image://svgimage-custom-color/activity.svg/" + palette.windowText
            }

            EnforcedPlainTextLabel {
               width: parent.width
               text: {
                   if (controlRoot.timeline && controlRoot.model && controlRoot.model.loadingActivities) {
                       return qsTr("Loading activities …")
                   }
                   if (controlRoot.timeline && (sortedActivityList.searchText !== "" || sortedActivityList.categoryFilter !== "all")) {
                       return qsTr("Nothing matches")
                   }
                   return qsTr("No activities yet")
               }
               font.bold: true
               wrapMode: Text.Wrap
               horizontalAlignment: Text.AlignHCenter
               verticalAlignment: Text.AlignVCenter
            }

            // The first page could not be loaded
            Button {
                anchors.horizontalCenter: parent.horizontalCenter
                visible: controlRoot.timeline && controlRoot.model !== null && controlRoot.model.activityLoadFailed
                         && !controlRoot.model.loadingActivities
                text: qsTr("Could not load activities. Try again")
                Accessible.name: text
                onClicked: controlRoot.model.loadOlderActivities()
            }
        }
    }
}
