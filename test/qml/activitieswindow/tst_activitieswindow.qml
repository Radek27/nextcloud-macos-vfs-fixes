/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQuick
import QtTest
import QtQuick.Window

import "../../../src/gui/activity/qml"

Item {
    id: testRoot

    width: 200
    height: 100

    Window {
        id: focusStealingWindow

        width: 100
        height: 100
        flags: Qt.Tool
    }

    QtObject {
        id: fakeActivityModel

        readonly property int count: 40
        readonly property int maxActionButtons: 3
        readonly property bool hasSyncConflicts: false
        readonly property var allConflicts: []
        property bool loadingActivities: false
        property date oldestLoadedActivityTime: new Date(2026, 10, 3)

        signal interactiveActivityReceived()
    }

    QtObject {
        id: fakeSyncStatusModel

        readonly property url syncIcon: ""
        readonly property string syncStatusString: ""
        readonly property string syncStatusDetailString: ""
        readonly property bool syncing: false
        readonly property int totalFiles: 0
        readonly property real syncProgress: 0
        readonly property bool needsSandboxReapproval: false
        property bool transferActive: false
        property string transferTimeLeft: ""
        property string transferSummary: ""
        property string transferFailed: ""
        property var fileTransfers: fakeFileTransfers
    }

    // Stands in for SyncFileTransfersModel (roles fileName, folder, upload, fraction, detail)
    ListModel {
        id: fakeFileTransfers
    }

    Component {
        id: activitiesWindowComponent

        ActivitiesWindow {
            activityModel: fakeActivityModel
            syncStatusModel: fakeSyncStatusModel
        }
    }

    QtObject {
        id: fakeFileProviderUser

        readonly property bool hasFileProvider: true
        property bool fileProviderSyncPaused: false
        property var pauseRequests: []

        function setFileProviderSyncPaused(paused)
        {
            pauseRequests = pauseRequests.concat([paused]);
        }
    }

    Component {
        id: fileProviderWindowComponent

        ActivitiesWindow {
            account: ({ id: "a1", name: "Alice", server: "cloud.example.com", accentColor: "#0082c9" })
            activityUser: fakeFileProviderUser
            activityModel: fakeActivityModel
            syncStatusModel: fakeSyncStatusModel
        }
    }

    TestCase {
        id: testCase

        name: "ActivitiesWindow"
        when: windowShown

        property ActivitiesWindow activitiesWindow
        property var activityList
        property var activityListView
        property var newActivitiesButtonLoader

        function init()
        {
            activitiesWindow = createTemporaryObject(activitiesWindowComponent, testRoot);
            verify(activitiesWindow);

            activityList = findChild(activitiesWindow, "activityList");
            activityListView = findChild(activitiesWindow, "activityListView");
            newActivitiesButtonLoader = findChild(activitiesWindow, "newActivitiesButtonLoader");
            verify(activityList);
            verify(activityListView);
            verify(newActivitiesButtonLoader);

            activitiesWindow.show();
            tryCompare(activitiesWindow, "visible", true);
            tryCompare(activityListView, "count", fakeActivityModel.count);
            activityListView.forceLayout();
            tryVerify(() => activityListView.contentHeight > activityListView.height);
        }

        function cleanup()
        {
            focusStealingWindow.hide();
            fakeActivityModel.loadingActivities = false;
        }

        function positionAtEnd()
        {
            activityListView.currentIndex = activityListView.count - 1;
            activityListView.positionViewAtEnd();
            compare(activityListView.currentIndex, activityListView.count - 1);
            tryCompare(activityList, "atYBeginning", false);
        }

        function test_reopeningResetsViewport()
        {
            positionAtEnd();

            activitiesWindow.hide();
            tryCompare(activitiesWindow, "visible", false);
            activitiesWindow.show();
            tryCompare(activitiesWindow, "visible", true);
            compare(activityListView.currentIndex, -1);
            tryCompare(activityList, "atYBeginning", true);
        }

        function test_activationResetsViewport()
        {
            positionAtEnd();

            focusStealingWindow.show();
            tryCompare(focusStealingWindow, "visible", true);
            tryCompare(focusStealingWindow, "active", true);

            if (activitiesWindow.active) {
                skip("The test platform does not transfer activation between windows");
                return;
            }

            tryCompare(activitiesWindow, "active", false);

            activitiesWindow.requestActivate();
            tryCompare(activitiesWindow, "active", true);
            compare(activityListView.currentIndex, -1);
            tryCompare(activityList, "atYBeginning", true);
        }

        function test_highlightIsHiddenWithoutCurrentItem()
        {
            activityListView.currentIndex = 0;
            tryVerify(() => activityListView.currentItem !== null);
            tryVerify(() => activityListView.highlightItem !== null);

            activitiesWindow.requestActivate();
            activityListView.forceActiveFocus();
            tryVerify(() => activityListView.activeFocus);

            activitiesWindow.resetActivityList();

            compare(activityListView.currentItem, null);
            tryVerify(() => activityListView.highlightItem === null || !activityListView.highlightItem.visible);
        }

        // Older activities may only make a group above bigger: the list then does not change, and the footer
        // that says "Loading" is out of sight, so a bar over the list tells that loading goes on
        function test_loadingIsShownAwayFromTheFooter()
        {
            const bar = findChild(activitiesWindow, "activitiesLoadingBar");
            verify(bar);
            const sortedModel = activityList.sortedModel;
            compare(bar.visible, false);

            sortedModel.loadingOlderActivities = true;
            tryCompare(bar, "visible", true);
            compare(activityList.loadingText, "Loading activities …");

            sortedModel.activitiesReadWhileLoading = 250;
            verify(activityList.loadingText.indexOf("250") >= 0);
            verify(activityList.loadingText.indexOf("2026") >= 0);

            // At the end of the list the footer says it
            positionAtEnd();
            tryCompare(activityListView, "atYEnd", true);
            tryCompare(bar, "visible", false);

            activityListView.positionViewAtBeginning();
            tryCompare(bar, "visible", true);
            sortedModel.loadingOlderActivities = false;
            sortedModel.activitiesReadWhileLoading = 0;
            tryCompare(bar, "visible", false);

            // The first page loading counts too
            fakeActivityModel.loadingActivities = true;
            tryCompare(bar, "visible", true);
        }

        function test_liveActivityDoesNotResetViewport()
        {
            positionAtEnd();

            fakeActivityModel.interactiveActivityReceived();

            tryCompare(activityListView, "atYEnd", true);
            tryCompare(activityList, "atYBeginning", false);
            tryCompare(newActivitiesButtonLoader, "active", true);
        }
    }

    TestCase {
        name: "ActivitiesWindowOnThisMac"
        when: windowShown

        function createShownWindow(component)
        {
            const window = createTemporaryObject(component, testRoot);
            verify(window);
            window.show();
            tryCompare(window, "visible", true);
            return window;
        }

        // Repeater delegates are not in the QObject tree that findChild() searches, so look through the row
        function categoryChip(window, key)
        {
            const row = findChild(window, "categoryChips");
            verify(row);
            for (let index = 0; index < row.children.length; ++index) {
                if (row.children[index].objectName === "categoryChip_" + key) {
                    return row.children[index];
                }
            }
            return null;
        }

        function openOnThisMac(window)
        {
            const chip = categoryChip(window, "onthismac");
            verify(chip);
            chip.clicked();
            tryCompare(window, "showOnThisMac", true);
            const list = findChild(window, "downloadedFileList");
            verify(list);
            tryCompare(list, "count", 2);
            return list;
        }

        function showTransfer(timeLeft, summary, failed)
        {
            fakeSyncStatusModel.transferActive = true;
            fakeSyncStatusModel.transferTimeLeft = timeLeft;
            fakeSyncStatusModel.transferSummary = summary;
            fakeSyncStatusModel.transferFailed = failed;
        }

        function test_statusBarShowsFileProviderTransfer()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const timeLeft = findChild(window, "transferTimeLeft");
            const summaryRow = findChild(window, "transferSummaryRow");
            verify(timeLeft);
            verify(summaryRow);
            compare(timeLeft.visible, false);
            compare(summaryRow.visible, false);

            showTransfer("7 seconds left", "12 waiting · 709 MB on this Mac", "1 failed");
            compare(timeLeft.visible, true);
            compare(timeLeft.text, "7 seconds left");
            compare(summaryRow.visible, true);
            compare(findChild(window, "transferFailed").text, "1 failed");

            // Without failures the count is left out, the rest stays
            fakeSyncStatusModel.transferFailed = "";
            compare(findChild(window, "transferFailed").visible, false);
            compare(summaryRow.visible, true);
            fakeSyncStatusModel.transferActive = false;
        }

        function test_failedCountSelectsIssues()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            openOnThisMac(window);
            showTransfer("", "", "2 failed");
            const failed = findChild(window, "transferFailed");
            tryVerify(() => failed.visible && failed.width > 0);
            mouseClick(failed);
            compare(window.showOnThisMac, false);
            compare(findChild(window, "activityList").sortedModel.categoryFilter, "issues");
            fakeSyncStatusModel.transferActive = false;
            fakeSyncStatusModel.transferFailed = "";
        }

        function test_syncingNowListsEachFile()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const syncingNow = findChild(window, "syncingNow");
            verify(syncingNow);
            compare(syncingNow.visible, false);

            fakeFileTransfers.append({fileName: "a.bin", folder: "Documents/Big", upload: true, fraction: 0.34, detail: "34 MB of 100 MB"});
            fakeFileTransfers.append({fileName: "b.bin", folder: "", upload: false, fraction: -1, detail: "2 MB"});
            tryCompare(syncingNow, "visible", true);
            const list = findChild(window, "syncingNowList");
            tryCompare(list, "count", 2);
            tryVerify(() => list.height > 0);

            const first = list.itemAtIndex(0);
            verify(first);
            compare(findChild(first, "syncingNowFileName").text, "a.bin  —  Documents/Big");
            compare(findChild(first, "syncingNowDetail").text, "34 MB of 100 MB");
            compare(findChild(list.itemAtIndex(1), "syncingNowFileName").text, "b.bin");

            fakeFileTransfers.clear();
            tryCompare(syncingNow, "visible", false);
        }

        function test_resumeButtonWhilePaused()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const resume = findChild(window, "resumeSyncButton");
            verify(resume);
            compare(resume.visible, false);

            fakeFileProviderUser.fileProviderSyncPaused = true;
            tryVerify(() => resume.visible && resume.width > 0);
            fakeFileProviderUser.pauseRequests = [];
            mouseClick(resume);
            compare(fakeFileProviderUser.pauseRequests, [false]);
            fakeFileProviderUser.fileProviderSyncPaused = false;
        }

        function test_chipHiddenWithoutFileProvider()
        {
            const window = createShownWindow(activitiesWindowComponent);
            const chip = categoryChip(window, "onthismac");
            verify(chip);
            compare(chip.visible, false);
            compare(window.showOnThisMac, false);
        }

        function test_chipShowsDownloadedFilesInsteadOfActivities()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const chip = categoryChip(window, "onthismac");
            compare(chip.visible, true);

            openOnThisMac(window);
            compare(window.downloadedModel.refreshCount, 1);
            compare(window.downloadedModel.currentAccountId, "a1");
            compare(findChild(window, "onThisMacView").visible, true);
            compare(findChild(window, "activityList").visible, false);
            compare(chip.checked, true);

            // Another chip brings the activity list back
            categoryChip(window, "files").clicked();
            compare(window.showOnThisMac, false);
            compare(findChild(window, "activityList").visible, true);
            compare(findChild(window, "onThisMacView").visible, false);
            compare(chip.checked, false);
        }

        function test_accountHeadersOnlyForSeveralAccounts()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            openOnThisMac(window);
            const list = findChild(window, "downloadedFileList");
            compare(list.section.property, "accountSection");

            window.downloadedModel.allAccounts = false;
            compare(list.section.property, "");

            window.downloadedModel.allAccounts = true;
            window.downloadedModel.filledAccountCount = 1;
            compare(list.section.property, "");
        }

        function test_sortMenuAndDirectionButton()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            openOnThisMac(window);
            const model = window.downloadedModel;
            const sortButton = findChild(window, "sortButton");
            const directionButton = findChild(window, "sortDirectionButton");
            compare(sortButton.text, "Sort: Size");
            compare(directionButton.text, "Largest first");

            directionButton.clicked();
            compare(model.sortAscending, true);
            compare(directionButton.text, "Smallest first");

            sortButton.clicked();
            const menu = findChild(window, "sortMenu");
            tryCompare(menu, "visible", true);
            const nameItem = menu.itemAt(1);
            compare(nameItem.text, "Name");
            nameItem.triggered();
            compare(model.sortKey, 1);
            compare(sortButton.text, "Sort: Name");
            compare(directionButton.text, "A to Z");
            menu.close();

            model.sortKey = 2;
            compare(directionButton.text, "Newest first");
        }

        function test_nameTooltipOnlyWhenShortened()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            openOnThisMac(window);
            const list = findChild(window, "downloadedFileList");
            tryVerify(() => list.itemAtIndex(0) !== null);
            const row = list.itemAtIndex(0);
            compare(row.titleTruncated, false);
            compare(row.tooltipText, "");

            row.width = 100; // too narrow for "big.mov" next to the tile
            tryCompare(row, "titleTruncated", true);
            compare(row.tooltipText, "big.mov");
        }

        function test_searchFieldFiltersDownloadedFiles()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            openOnThisMac(window);
            const searchField = findChild(window, "searchField");
            compare(searchField.placeholderText, "Search downloaded files");
            searchField.text = "  big ";
            tryCompare(window.downloadedModel, "searchText", "big");
        }

        function test_rowDoubleClickOpensFile()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const list = openOnThisMac(window);
            tryVerify(() => list.itemAtIndex(1) !== null);
            const row = list.itemAtIndex(1);
            // A single click only selects, like in Finder
            mouseClick(row);
            compare(window.downloadedModel.openedRows, []);
            mouseDoubleClickSequence(row);
            compare(window.downloadedModel.openedRows, [1]);
        }

        function test_openWithMenuListsAppsAndOpens()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const list = openOnThisMac(window);
            tryVerify(() => list.itemAtIndex(1) !== null);
            const menu = findChild(window, "downloadedFileMenu");
            list.itemAtIndex(1).menuRequested(list.itemAtIndex(1), 0, 0);
            tryCompare(menu, "visible", true);
            compare(menu.openWithApps.length, 2);
            compare(menu.openWithApps[0].isDefault, true);

            const openWith = menu.itemAt(1).subMenu;
            verify(openWith);
            // Default app, other app, separator, "Other …"
            tryCompare(openWith, "count", 4);
            compare(openWith.itemAt(0).text, "TextEdit (default)");
            openWith.itemAt(1).triggered();
            openWith.itemAt(3).triggered();
            compare(window.downloadedModel.openedWith, [[1, "/Applications/Other.app"], [1, ""]]);
            menu.close();
        }

        function test_menuShowsAndRemovesDownload()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            const list = openOnThisMac(window);
            const menu = findChild(window, "downloadedFileMenu");
            verify(menu);

            menu.row = 0;
            menu.itemAt(2).triggered();
            compare(window.downloadedModel.shownRows, [0]);

            menu.row = 1;
            menu.itemAt(4).triggered();
            compare(window.downloadedModel.removedRows, [1]);
            tryCompare(list, "count", 1);
        }

        function test_reactivationRefreshesOnlyWhileShown()
        {
            const window = createShownWindow(fileProviderWindowComponent);
            window.activeChanged();
            compare(window.downloadedModel.refreshCount, 0);

            openOnThisMac(window);
            verify(window.downloadedModel.refreshCount > 0);
            focusStealingWindow.show();
            tryCompare(focusStealingWindow, "visible", true);
            if (window.active) {
                focusStealingWindow.hide();
                skip("The test platform does not transfer activation between windows");
                return;
            }
            // Activation can fire more than once on some platforms, so only
            // check that coming back to the window refreshed the list again.
            const refreshesBeforeActivation = window.downloadedModel.refreshCount;
            window.requestActivate();
            tryCompare(window, "active", true);
            tryVerify(() => window.downloadedModel.refreshCount > refreshesBeforeActivation);
            focusStealingWindow.hide();
        }
    }

    Component {
        id: folderPathLabelComponent

        FolderPathLabel {
            folder: "Documents/Projects/Clients/Example/2026/Invoices/December"
        }
    }

    Component {
        id: fileRowComponent

        TimelineFileRow {
            width: 600
            title: "report-final-v3.csv"
            subtitle: "Changed by you"
            folder: "Documents/Projects/Clients/Example/2026/Invoices/December"
            time: "4 hours ago"
        }
    }

    // One server activity about a single file, with the roles TimelineActivityItem reads
    ListModel {
        id: singleFileActivity

        ListElement {
            activityIndex: 0
            category: "file"
            timeSection: "Today"
            objectType: "files"
            fileName: "report-final-v3.csv"
            parentFolder: "Documents/Projects/Clients/Example/2026/Invoices/December"
            activitySummary: "Changed by you"
            relativeTime: "4 hours ago"
            exactTime: "28.12.26 14:03"
            changeKind: "edited"
            objectCount: 1
            groupCount: 0
            groupFolder: ""
            groupExpanded: false
            isUnread: false
            needsAttention: false
            messageSent: ""
        }
    }

    Component {
        id: activityItemComponent

        Repeater {
            model: singleFileActivity

            TimelineActivityItem {
                width: 600
            }
        }
    }

    TestCase {
        name: "LongFolderPaths"
        when: windowShown

        function test_shortPathIsShownWhole()
        {
            const label = createTemporaryObject(folderPathLabelComponent, testRoot, { folder: "Notes", availableWidth: 1000 });
            compare(label.text, "Notes");
            compare(label.shortened, false);
        }

        function test_slashesBecomeArrowsWhenThePathFits()
        {
            const label = createTemporaryObject(folderPathLabelComponent, testRoot, { availableWidth: 10000 });
            compare(label.text, "Documents › Projects › Clients › Example › 2026 › Invoices › December");
            compare(label.shortened, false);
        }

        function test_middleFoldersAreLeftOutOneByOne()
        {
            const label = createTemporaryObject(folderPathLabelComponent, testRoot);
            const twoKept = "Documents › … › Invoices › December";
            const oneKept = "Documents › … › December";

            label.availableWidth = label.textWidth(twoKept);
            compare(label.text, twoKept);
            verify(label.shortened);

            label.availableWidth = label.textWidth(twoKept) - 1;
            compare(label.text, oneKept);

            label.availableWidth = label.textWidth(oneKept) - 1;
            compare(label.text, "… › December");
            compare(label.compactWidth, label.textWidth("… › December"));
        }

        function test_tooNarrowKeepsTheLastFolder()
        {
            const label = createTemporaryObject(folderPathLabelComponent, testRoot, { availableWidth: 5 });
            compare(label.text, "… › December");
            verify(label.shortened);
        }

        function test_emptyAndRootFolders()
        {
            const label = createTemporaryObject(folderPathLabelComponent, testRoot, { folder: "", availableWidth: 100 });
            compare(label.text, "");
            compare(label.shortened, false);
            label.folder = "/Photos/";
            compare(label.text, "Photos");
        }

        function test_wideRowShowsWholePathAndTime()
        {
            const row = createTemporaryObject(fileRowComponent, testRoot, { width: 2000 });
            tryCompare(row, "folderText", "Documents › Projects › Clients › Example › 2026 › Invoices › December");
            compare(row.folderShortened, false);
            compare(findChild(row, "subtitleLabel").text, "Changed by you");
            compare(findChild(row, "timeLabel").text, "4 hours ago");
        }

        function test_narrowRowShortensFolderAndKeepsTime()
        {
            const row = createTemporaryObject(fileRowComponent, testRoot, { width: 330 });
            tryVerify(() => row.folderShortened);
            verify(row.folderText.startsWith("Documents › …") || row.folderText.startsWith("… ›"), row.folderText);
            verify(row.folderText.endsWith("December"), row.folderText);

            const time = findChild(row, "timeLabel");
            verify(row.timeVisible);
            compare(time.truncated, false);
            verify(time.width >= time.implicitWidth, time.width + " < " + time.implicitWidth);
            // Nothing is pushed out of the row
            const subtitle = findChild(row, "subtitleLabel");
            verify(time.mapToItem(row, time.width, 0).x <= row.width - row.rightPadding + 1);
            compare(subtitle.truncated, false);
        }

        function test_veryNarrowRowCutsSubtitleBeforeTime()
        {
            const row = createTemporaryObject(fileRowComponent, testRoot,
                                              { width: 260, subtitle: "Changed by somebody with a really long name" });
            tryVerify(() => findChild(row, "subtitleLabel").truncated);
            compare(row.folderText, "… › December");
            compare(findChild(row, "timeLabel").truncated, false);
        }

        function test_subtitleIsLeftOutBeforeTheLastFolderIsCut()
        {
            const row = createTemporaryObject(fileRowComponent, testRoot, { width: 200 });
            tryCompare(findChild(row, "subtitleLabel"), "visible", false);
            compare(row.folderText, "… › December");
            compare(findChild(row, "timeLabel").truncated, false);

            row.width = 600;
            tryCompare(findChild(row, "subtitleLabel"), "visible", true);
            compare(findChild(row, "subtitleLabel").truncated, false);
        }

        function test_rowWithoutFolderKeepsOneLabel()
        {
            const row = createTemporaryObject(fileRowComponent, testRoot, { folder: "", subtitle: "Changed by Jana", time: "yesterday" });
            compare(findChild(row, "subtitleLabel").text, "Changed by Jana · yesterday");
            compare(findChild(row, "folderLabel").visible, false);
            compare(findChild(row, "timeLabel").visible, false);
            compare(row.folderText, "");
        }

        function test_tooltipShowsFullPathAndExactTime()
        {
            const repeater = createTemporaryObject(activityItemComponent, testRoot);
            tryCompare(repeater, "count", 1);
            const header = findChild(repeater.itemAt(0), "timelineHeaderRow");
            compare(header.tooltipText,
                    "Documents/Projects/Clients/Example/2026/Invoices/December/report-final-v3.csv\n28.12.26 14:03");
            compare(header.subtitle, "Changed by you");
            compare(header.folder, "Documents/Projects/Clients/Example/2026/Invoices/December");
            compare(header.time, "4 hours ago");
        }

        function test_tooltipWithoutFolderShowsOnlyTime()
        {
            singleFileActivity.setProperty(0, "parentFolder", "");
            const repeater = createTemporaryObject(activityItemComponent, testRoot);
            tryCompare(repeater, "count", 1);
            const header = findChild(repeater.itemAt(0), "timelineHeaderRow");
            compare(header.tooltipText, "28.12.26 14:03");
            singleFileActivity.setProperty(0, "parentFolder", "Documents/Projects/Clients/Example/2026/Invoices/December");
        }
    }
}
