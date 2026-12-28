/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QDateTime>
#include <QHash>
#include <QSet>
#include <QSortFilterProxyModel>
#include <QTimer>

#include <functional>

namespace OCC {

class ActivityListModel;

/**
 * Sorts activities for the activity lists.
 *
 * By default items are ordered by importance (actions, errors) and then by time.
 * With `timeline` set (activity window), items needing attention come first and everything
 * else is in time order. Timeline mode also filters by category and search text and folds
 * three or more similar file changes (same change, person, folder and day) into one row; the
 * row lists the files when expanded (GroupMembersRole), the members never become rows of their own.
 * Folding can be turned off (`grouping`); the timeline remembers that choice in the config.
 */
class SortedActivityListModel : public QSortFilterProxyModel
{
    Q_OBJECT
    Q_PROPERTY(bool timeline READ timeline WRITE setTimeline NOTIFY timelineChanged)
    Q_PROPERTY(QString categoryFilter READ categoryFilter WRITE setCategoryFilter NOTIFY categoryFilterChanged)
    Q_PROPERTY(QString searchText READ searchText WRITE setSearchText NOTIFY searchTextChanged)
    Q_PROPERTY(bool grouping READ grouping WRITE setGrouping NOTIFY groupingChanged)
    Q_PROPERTY(int unreadMessageCount READ unreadMessageCount NOTIFY countsChanged)
    Q_PROPERTY(int messageCount READ messageCount NOTIFY countsChanged)
    Q_PROPERTY(int issueCount READ issueCount NOTIFY countsChanged)
    Q_PROPERTY(bool loadingOlderActivities READ loadingOlderActivities NOTIFY loadingOlderActivitiesChanged)
    Q_PROPERTY(int activitiesReadWhileLoading READ activitiesReadWhileLoading NOTIFY activitiesReadWhileLoadingChanged)

public:
    enum DataRole {
        GroupCountRole = Qt::UserRole + 500, // Number of items in the group on the group's first row, else 0
        GroupKeyRole,
        GroupExpandedRole,
        IsGroupChildRole,
        GroupFolderRole,
        GroupMembersRole, // On the group's row: list of {activityIndex, objectIndex, fileName, folder, relativeTime}
    };
    Q_ENUM(DataRole)

    explicit SortedActivityListModel(QObject *parent = nullptr);

    void setSourceModel(QAbstractItemModel *sourceModel) override;
    [[nodiscard]] QVariant data(const QModelIndex &index, int role) const override;
    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    [[nodiscard]] bool timeline() const;
    void setTimeline(bool timeline);
    [[nodiscard]] QString categoryFilter() const;
    void setCategoryFilter(const QString &categoryFilter);
    [[nodiscard]] QString searchText() const;
    void setSearchText(const QString &searchText);
    [[nodiscard]] bool grouping() const;
    /// Fold similar file changes into one row. In timeline mode the choice is saved in the config.
    void setGrouping(bool grouping);
    [[nodiscard]] int unreadMessageCount() const;
    [[nodiscard]] int messageCount() const;
    [[nodiscard]] int issueCount() const;
    /// True while a page of rows is being filled: the first one, or after loadOlderActivities()
    [[nodiscard]] bool loadingOlderActivities() const;
    /// Activities fetched since the current page of rows started filling. They may only make a group bigger
    /// (all the files of an app), so the window shows this count to tell that loading goes on.
    [[nodiscard]] int activitiesReadWhileLoading() const;

    Q_INVOKABLE void toggleGroup(const QString &groupKey);
    /// Recompute day sections and relative times, e.g. when the window is shown again
    Q_INVOKABLE void refreshTimes();
    /// Loads older activities until the list shows serverRowsPerPage more rows of server activities: a group
    /// is one row. A large upload is one group of thousands of server activities, so pages of the model's
    /// 100 activities could add no row at all and "Load older" seemed to do nothing.
    Q_INVOKABLE void loadOlderActivities();

Q_SIGNALS:
    void timelineChanged();
    void categoryFilterChanged();
    void searchTextChanged();
    void groupingChanged();
    void countsChanged();
    void loadingOlderActivitiesChanged();
    void activitiesReadWhileLoadingChanged();

protected:
    [[nodiscard]] bool lessThan(const QModelIndex &sourceLeft, const QModelIndex &sourceRight) const override;
    [[nodiscard]] bool filterAcceptsRow(int sourceRow, const QModelIndex &sourceParent) const override;

private:
    struct GroupInfo {
        QString key;
        QString folder;
        int count = 0; // Different files, so a server activity about several files counts each of them
        QSet<QString> files;
        bool repeatsFiles = false; // Several of its changes are about one file (an app the server reports file by file)
        int headRow = -1;
        QDateTime headTime;
        QDateTime oldestTime;
        QList<int> rows; // Source rows of all members, the head included
    };

    /// Fewest files whose similar changes are folded into one row
    static constexpr auto minimumGroupSize = 3;
    /// Similar changes belong to the same operation while each one follows the previous within this time.
    /// A chain, so one long operation (a big upload, deleting a large folder) stays one group. Generous because
    /// the server splits a bulk change into several activities and reports only one time for each of them.
    static constexpr auto groupingGapSeconds = 5 * 60;
    /// The server merges at most five files into one activity, and only changes within this time
    static constexpr auto serverMergeWindowSeconds = 3 * 60 * 60;
    /// Rows of server activities a page of the window shows (a group counts once)
    static constexpr auto serverRowsPerPage = 100;
    /// Pages of ActivityListModel (100 activities, up to 500 files each) one page of rows takes at most
    static constexpr auto maxPagesPerLoad = 20;

    [[nodiscard]] bool timelineLessThan(const QModelIndex &sourceLeft, const QModelIndex &sourceRight) const;
    [[nodiscard]] const GroupInfo *groupForSourceRow(int sourceRow) const;
    void scheduleRebuild();
    void markGroupsStale();
    void slotSourceRowsInserted(const QModelIndex &parent, int first, int last);
    void slotSourceRowsRemoved(const QModelIndex &parent, int first, int last);
    void moveGroupRows(const std::function<int(int)> &newRow);
    void rebuild();
    void slotPagingStateChanged();
    void continueLoadingOlder();
    void stopLoadingOlder();
    void startFillingPage();
    void checkPageAfterRebuild();
    void updateActivitiesReadWhileLoading();
    [[nodiscard]] int serverActivitiesInSource() const;
    [[nodiscard]] int serverActivityRows() const;

    bool _timeline = false;
    QString _categoryFilter = QStringLiteral("all");
    QString _searchText;
    bool _grouping = true;

    // Valid only while _groupsValid; source rows shift on inserts and removals
    bool _groupsValid = false;
    QHash<int, QString> _groupKeyForRow;
    QHash<QString, GroupInfo> _groups;
    QSet<QString> _expandedGroups;
    // Source rows inserted since the last rebuild, hidden until it has grouped them
    QSet<int> _newSourceRows;

    int _unreadMessageCount = 0;
    int _messageCount = 0;
    int _issueCount = 0;

    // While filling a page: rows of server activities wanted, pages loaded so far, and whether the next
    // rebuild decides about the next page (rows arrive and fold into groups only on the rebuild)
    int _serverRowTarget = -1;
    bool _initialPagePending = false;
    int _olderPagesLoaded = 0;
    bool _checkOlderAfterRebuild = false;
    bool _requestingOlder = false;
    int _serverActivitiesAtLoadStart = 0;
    int _activitiesReadWhileLoading = 0;

    QTimer _rebuildTimer;
    QTimer _relativeTimeTimer;
};

}
