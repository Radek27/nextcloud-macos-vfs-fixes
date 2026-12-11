/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import QtQml.Models

// Test replacement for the production C++ type; refresh() lists two files of two accounts and records the calls.
ListModel {
    id: root

    enum SortKey {
        SortBySize,
        SortByName,
        SortByModified
    }

    property string currentAccountId: ""
    property bool allAccounts: true
    property string searchText: ""
    property int sortKey: DownloadedItemsModel.SortBySize
    property bool sortAscending: false
    property bool loading: false
    property string errorText: ""
    readonly property int fileCount: count
    readonly property string totalText: count > 0 ? "3 MB" : "0 B"
    property int filledAccountCount: 2
    readonly property int accountCount: count > 0 ? filledAccountCount : 0

    property int refreshCount: 0
    property var openedRows: []
    property var openedWith: []
    property var shownRows: []
    property var removedRows: []

    // Like the C++ model: a new sort key starts in its usual direction
    onSortKeyChanged: sortAscending = sortKey === DownloadedItemsModel.SortByName

    function refresh()
    {
        ++refreshCount;
        clear();
        append({ fileName: "big.mov", parentPath: "Pictures › videos", localPath: "/tmp/a/Pictures/videos/big.mov",
                 size: 2000000, sizeText: "2 MB", modifiedText: "Changed 3 days ago", accountId: "a1",
                 accountSection: "Alice · cloud.example.com · 2 MB" });
        append({ fileName: "notes.txt", parentPath: "", localPath: "/tmp/b/notes.txt",
                 size: 1000000, sizeText: "1 MB", modifiedText: "Changed just now", accountId: "b2",
                 accountSection: "Work · work.example.com · 1 MB" });
    }

    function openFile(row)
    {
        openedRows = openedRows.concat([row]);
    }

    function openWithApps(row)
    {
        return [{ name: "TextEdit", path: "/Applications/TextEdit.app", isDefault: true },
                { name: "Other", path: "/Applications/Other.app", isDefault: false }];
    }

    function openFileWith(row, appPath)
    {
        openedWith = openedWith.concat([[row, appPath]]);
    }

    function showInFinder(row)
    {
        shownRows = shownRows.concat([row]);
    }

    function removeDownload(row)
    {
        removedRows = removedRows.concat([row]);
        remove(row);
    }
}
