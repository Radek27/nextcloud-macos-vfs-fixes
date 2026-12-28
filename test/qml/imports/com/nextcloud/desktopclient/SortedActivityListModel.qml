/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQml.Models

// Test replacement for the production C++ type; adapts the fake source model to ActivityItem roles.
ListModel {
    id: root

    property var sourceModel: null
    // Filter and counter properties of the production type, unused by the fake rows
    property bool timeline: false
    property string categoryFilter: "all"
    property string searchText: ""
    readonly property int unreadMessageCount: 0
    readonly property int messageCount: 0
    readonly property int issueCount: 0
    // Paging state, set by the tests
    property bool loadingOlderActivities: false
    property int activitiesReadWhileLoading: 0

    function refreshTimes()
    {
    }

    function toggleGroup(row)
    {
    }

    function loadOlderActivities()
    {
    }

    function populate()
    {
        clear();
        if (!sourceModel) {
            return;
        }

        for (let index = 0; index < sourceModel.count; ++index) {
            append({
                activity: {},
                activityIndex: index,
                conversationToken: "",
                dateTime: "",
                displayActions: false,
                displayLocation: "",
                displayPath: "",
                icon: "image://svgimage-custom-color/activity.svg",
                isCurrentUserFileActivity: false,
                isDismissable: false,
                linksContextMenu: [],
                linksForActionButtons: [],
                message: "",
                messageId: "",
                messageSent: "",
                objectType: "",
                openablePath: "",
                path: "",
                serverHasIntegration: false,
                showFileDetails: false,
                subject: "Activity " + index,
                type: "Notification"
            });
        }
    }

    onSourceModelChanged: populate()
}
