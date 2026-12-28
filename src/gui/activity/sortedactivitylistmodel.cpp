/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "activitylistmodel.h"
#include "configfile.h"
#include <QFileInfo>
#include <QLoggingCategory>
#include <QVector>

#include <algorithm>

#include "sortedactivitylistmodel.h"

using namespace Qt::StringLiterals;

namespace
{
const auto activityWindowSettingsGroup = u"ActivityWindow"_s;
const auto groupingSettingsKey = u"groupSimilarChanges"_s;
}

namespace
{
    struct ActivityLinksSearchResult {
        bool hasPOST = false;
        bool hasREPLY = false;
        bool hasWEB = false;
        bool hasDELETE = false;
    };

    ActivityLinksSearchResult searchForVerbsInLinks(const QVector<OCC::ActivityLink> &links)
    {
        ActivityLinksSearchResult result;
        for (const auto &link : links) {
            if (link._verb == QByteArrayLiteral("POST")) {
                result.hasPOST = true;
            } else if (link._verb == QByteArrayLiteral("REPLY")) {
                result.hasREPLY = true;
            } else if (link._verb == QByteArrayLiteral("WEB")) {
                result.hasWEB = true;
            } else if (link._verb == QByteArrayLiteral("DELETE")) {
                result.hasDELETE = true;
            }
        }
        return result;
    }
}

namespace OCC {

SortedActivityListModel::SortedActivityListModel(QObject *parent)
    : QSortFilterProxyModel(parent)
{
    _rebuildTimer.setSingleShot(true);
    _rebuildTimer.setInterval(0);
    connect(&_rebuildTimer, &QTimer::timeout, this, &SortedActivityListModel::rebuild);

    _relativeTimeTimer.setInterval(60 * 1000);
    connect(&_relativeTimeTimer, &QTimer::timeout, this, [this] {
        if (rowCount() > 0) {
            // Sections too, so "Today" becomes "Yesterday" at midnight while the window stays open
            Q_EMIT dataChanged(index(0, 0), index(rowCount() - 1, 0), {ActivityListModel::RelativeTimeRole, ActivityListModel::TimeSectionRole});
        }
    });

    sort(0, Qt::AscendingOrder);
}

bool SortedActivityListModel::lessThan(const QModelIndex &sourceLeft, const QModelIndex &sourceRight) const
{
    if (!sourceLeft.isValid() || !sourceRight.isValid()) {
        return false;
    }

    if (_timeline) {
        return timelineLessThan(sourceLeft, sourceRight);
    }

    const auto leftActivity = sourceLeft.data(ActivityListModel::ActivityRole).value<Activity>();
    const auto rightActivity = sourceRight.data(ActivityListModel::ActivityRole).value<Activity>();

    // First compare by general activity type
    const auto leftType = leftActivity._type;

    if (leftType == Activity::DummyFetchingActivityType) {
        // The fetching activities dummy activity always goes at the top
        return true;
    } else if (leftType == Activity::DummyMoreActivitiesAvailableType) {
        // Likewise the dummy "more activities available" activity always goes at the bottom
        return false;
    }

    const auto leftActivityVerbsSearchResult = searchForVerbsInLinks(leftActivity._links);
    const auto rightActivityVerbsSearchResult = searchForVerbsInLinks(rightActivity._links);

    if (leftActivityVerbsSearchResult.hasPOST != rightActivityVerbsSearchResult.hasPOST) {
        return leftActivityVerbsSearchResult.hasPOST;
    }

    if (leftActivityVerbsSearchResult.hasREPLY != rightActivityVerbsSearchResult.hasREPLY) {
        return leftActivityVerbsSearchResult.hasREPLY;
    }

    if (leftActivityVerbsSearchResult.hasWEB != rightActivityVerbsSearchResult.hasWEB) {
        return leftActivityVerbsSearchResult.hasWEB;
    }

    if (leftActivityVerbsSearchResult.hasDELETE != rightActivityVerbsSearchResult.hasDELETE) {
        return leftActivityVerbsSearchResult.hasDELETE;
    }

    const auto leftActivityIsSecurityAction = leftActivity._fileAction == QStringLiteral("security");
    const auto rightActivityIsSecurityAction = rightActivity._fileAction == QStringLiteral("security");
    if (leftActivityIsSecurityAction != rightActivityIsSecurityAction) {
        return leftActivityIsSecurityAction;
    }

    // Let's now check for errors as we want those near the top too
    // Sync result errors go first
    const auto leftSyncResultStatus = leftActivity._syncResultStatus;
    const auto rightSyncResultStatus = rightActivity._syncResultStatus;

    const auto leftIsSyncResultError = leftSyncResultStatus == SyncResult::Error ||
                                       leftSyncResultStatus == SyncResult::SetupError ||
                                       leftSyncResultStatus == SyncResult::Problem;

    const auto rightIsSyncResultError = rightSyncResultStatus == SyncResult::Error ||
                                        rightSyncResultStatus == SyncResult::SetupError ||
                                        rightSyncResultStatus == SyncResult::Problem;

    if (leftIsSyncResultError != rightIsSyncResultError) {
        return leftIsSyncResultError;
    } // If they are both errors then we will order the errors according to enum order later

    // Then sync file item status errors
    const auto leftSyncFileItemStatus = leftActivity._syncFileItemStatus;
    const auto rightSyncFileItemStatus = rightActivity._syncFileItemStatus;
    const bool leftIsErrorFileItemStatus = leftSyncFileItemStatus != SyncFileItem::NoStatus &&
                                           leftSyncFileItemStatus != SyncFileItem::Success;

    const bool rightIsErrorFileItemStatus = rightSyncFileItemStatus != SyncFileItem::NoStatus &&
                                            rightSyncFileItemStatus != SyncFileItem::Success;

    if (leftIsErrorFileItemStatus != rightIsErrorFileItemStatus) {
        return leftIsErrorFileItemStatus;
    }

    // Let's go back to more broadly comparing by type
    if (const auto rightType = rightActivity._type; leftType != rightType) {
        return leftType < rightType;
    }

    if (leftSyncResultStatus != rightSyncResultStatus) {
        return leftSyncResultStatus < rightSyncResultStatus;
    }

    if (leftSyncFileItemStatus != rightSyncFileItemStatus) {
        return leftSyncFileItemStatus < rightSyncFileItemStatus;
    }

    // Finally sort by time, latest first
    const auto leftDateTime = leftActivity._dateTime;
    const auto rightDateTime = rightActivity._dateTime;

    return leftDateTime > rightDateTime;
}

// MARK: - Timeline mode

namespace
{

QString richParameterName(const Activity &activity, const QString &key)
{
    return activity._subjectRichParameters.value(key).value<Activity::RichSubjectParameter>().name;
}

bool isDummy(const Activity &activity)
{
    return activity._type == Activity::DummyFetchingActivityType || activity._type == Activity::DummyMoreActivitiesAvailableType;
}

QString categoryForFilter(const QString &filter)
{
    if (filter == u"files"_s) {
        return u"file"_s;
    }
    if (filter == u"messages"_s) {
        return u"message"_s;
    }
    if (filter == u"shares"_s) {
        return u"share"_s;
    }
    if (filter == u"issues"_s) {
        return u"issue"_s;
    }
    return QString();
}

/// Empty when the activity is never folded together with others
QString groupKeyForActivity(const Activity &activity, QString *folder)
{
    if (ActivityListModel::activityNeedsAttention(activity) || ActivityListModel::categoryForActivity(activity) != u"file"_s) {
        return QString();
    }
    const auto kind = ActivityListModel::changeKindForActivity(activity);
    static const QSet<QString> groupableKinds{u"created"_s, u"edited"_s, u"deleted"_s, u"restored"_s, u"moved"_s};
    if (!groupableKinds.contains(kind)) {
        return QString();
    }
    const auto own = activity._type == Activity::SyncFileItemType || activity._isCurrentUserFileActivity;
    const auto actor = own ? QString() : richParameterName(activity, u"user"_s);
    *folder = ActivityListModel::parentFolderForActivity(activity);
    // The server merges changes across folders and names only one file's path, so its activities group by folder
    // only through the group's common folder
    const auto keyFolder = activity._type == Activity::ActivityType ? QString() : *folder;
    return QStringList{kind, own ? u"1"_s : u"0"_s, actor, keyFolder, QString::number(activity._type)}.join(QChar(0x1f));
}

/// Folders of the files an activity is about
QStringList foldersOfActivity(const Activity &activity, const QString &folder)
{
    if (activity._objects.size() < 2) {
        return {folder};
    }
    QStringList folders;
    for (const auto &object : activity._objects) {
        auto parent = QFileInfo(object.second).path();
        while (parent.startsWith(QLatin1Char('/'))) {
            parent.remove(0, 1);
        }
        folders.append(parent == u"."_s ? QString() : parent);
    }
    return folders;
}

/// Deepest folder holding both folders, empty when only the root does
QString commonFolder(const QString &left, const QString &right)
{
    const auto leftParts = left.split(QLatin1Char('/'), Qt::SkipEmptyParts);
    const auto rightParts = right.split(QLatin1Char('/'), Qt::SkipEmptyParts);
    QStringList common;
    for (auto i = 0; i < std::min(leftParts.size(), rightParts.size()) && leftParts.at(i) == rightParts.at(i); ++i) {
        common.append(leftParts.at(i));
    }
    return common.join(QLatin1Char('/'));
}
}

void SortedActivityListModel::setSourceModel(QAbstractItemModel *newSourceModel)
{
    if (sourceModel()) {
        disconnect(sourceModel(), nullptr, this, nullptr);
    }

    if (newSourceModel) {
        // Group rows are stored by source row: they move along with inserted and removed rows, so the groups on
        // screen stay as they are until the next rebuild. Connected before the base class sets the source, so these
        // run before it filters the new rows.
        connect(newSourceModel, &QAbstractItemModel::rowsInserted, this, &SortedActivityListModel::slotSourceRowsInserted);
        connect(newSourceModel, &QAbstractItemModel::rowsRemoved, this, &SortedActivityListModel::slotSourceRowsRemoved);
        connect(newSourceModel, &QAbstractItemModel::modelAboutToBeReset, this, &SortedActivityListModel::markGroupsStale);
        connect(newSourceModel, &QAbstractItemModel::layoutAboutToBeChanged, this, &SortedActivityListModel::markGroupsStale);
        connect(newSourceModel, &QAbstractItemModel::dataChanged, this, &SortedActivityListModel::scheduleRebuild);
        if (const auto activityModel = qobject_cast<ActivityListModel *>(newSourceModel)) {
            connect(activityModel, &ActivityListModel::lastReadTimeChanged, this, &SortedActivityListModel::scheduleRebuild);
            connect(activityModel, &ActivityListModel::pagingStateChanged, this, &SortedActivityListModel::slotPagingStateChanged);
        }
    }

    stopLoadingOlder();
    QSortFilterProxyModel::setSourceModel(newSourceModel);
    // The window fills its first page with rows too, also when the activities were fetched before it opened
    _initialPagePending = newSourceModel != nullptr;
    _checkOlderAfterRebuild = _initialPagePending;
    _serverActivitiesAtLoadStart = 0;
    updateActivitiesReadWhileLoading();
    markGroupsStale();
}

bool SortedActivityListModel::loadingOlderActivities() const
{
    return _serverRowTarget >= 0;
}

int SortedActivityListModel::activitiesReadWhileLoading() const
{
    return _activitiesReadWhileLoading;
}

int SortedActivityListModel::serverActivitiesInSource() const
{
    const auto model = sourceModel();
    if (!model) {
        return 0;
    }
    auto activities = 0;
    for (auto row = 0; row < model->rowCount(); ++row) {
        if (model->index(row, 0).data(ActivityListModel::ActivityRole).value<Activity>()._type == Activity::ActivityType) {
            ++activities;
        }
    }
    return activities;
}

void SortedActivityListModel::updateActivitiesReadWhileLoading()
{
    const auto read = loadingOlderActivities() || _initialPagePending ? std::max(0, serverActivitiesInSource() - _serverActivitiesAtLoadStart) : 0;
    if (read == _activitiesReadWhileLoading) {
        return;
    }
    _activitiesReadWhileLoading = read;
    Q_EMIT activitiesReadWhileLoadingChanged();
}

int SortedActivityListModel::serverActivityRows() const
{
    auto rows = 0;
    for (auto row = 0; row < rowCount(); ++row) {
        if (index(row, 0).data(ActivityListModel::ActivityRole).value<Activity>()._type == Activity::ActivityType) {
            ++rows;
        }
    }
    return rows;
}

void SortedActivityListModel::loadOlderActivities()
{
    const auto activityModel = qobject_cast<ActivityListModel *>(sourceModel());
    if (!activityModel || loadingOlderActivities()) {
        return;
    }
    _initialPagePending = false;
    startFillingPage();
    continueLoadingOlder();
}

void SortedActivityListModel::startFillingPage()
{
    _serverRowTarget = serverActivityRows() + serverRowsPerPage;
    _olderPagesLoaded = 0;
    _serverActivitiesAtLoadStart = serverActivitiesInSource();
    updateActivitiesReadWhileLoading();
    Q_EMIT loadingOlderActivitiesChanged();
}

void SortedActivityListModel::continueLoadingOlder()
{
    const auto activityModel = qobject_cast<ActivityListModel *>(sourceModel());
    if (!activityModel) {
        stopLoadingOlder();
        return;
    }
    ++_olderPagesLoaded;
    // Its own paging signals are not the answer yet
    _requestingOlder = true;
    activityModel->loadOlderActivities();
    _requestingOlder = false;
    if (!activityModel->loadingActivities()) {
        // Nothing requested (offline, or a request was already running): the button shows again
        stopLoadingOlder();
    }
}

void SortedActivityListModel::stopLoadingOlder()
{
    _checkOlderAfterRebuild = false;
    if (_serverRowTarget < 0) {
        return;
    }
    _serverRowTarget = -1;
    _olderPagesLoaded = 0;
    updateActivitiesReadWhileLoading();
    Q_EMIT loadingOlderActivitiesChanged();
}

void SortedActivityListModel::slotPagingStateChanged()
{
    if ((!loadingOlderActivities() && !_initialPagePending) || _requestingOlder) {
        return;
    }
    _checkOlderAfterRebuild = true;
    if (_timeline) {
        scheduleRebuild();
    } else {
        stopLoadingOlder();
    }
}

void SortedActivityListModel::checkPageAfterRebuild()
{
    const auto activityModel = qobject_cast<ActivityListModel *>(sourceModel());
    if (!activityModel) {
        stopLoadingOlder();
        return;
    }
    if (activityModel->loadingActivities()) {
        // The page is still coming in
        return;
    }
    if (_initialPagePending) {
        if (!activityModel->olderActivitiesAvailable() && !activityModel->allActivitiesLoaded()) {
            // Nothing fetched yet: the rebuild for the first activities checks again
            return;
        }
        // The first page: the model fetched its 100 activities, the window wants 100 rows
        _initialPagePending = false;
        _serverRowTarget = serverRowsPerPage;
        _olderPagesLoaded = 0;
        Q_EMIT loadingOlderActivitiesChanged();
    }
    _checkOlderAfterRebuild = false;
    if (!loadingOlderActivities()) {
        return;
    }
    if (serverActivityRows() >= _serverRowTarget || !activityModel->olderActivitiesAvailable() || _olderPagesLoaded >= maxPagesPerLoad) {
        stopLoadingOlder();
    } else {
        continueLoadingOlder();
    }
}

QHash<int, QByteArray> SortedActivityListModel::roleNames() const
{
    auto roles = QSortFilterProxyModel::roleNames();
    roles[GroupCountRole] = "groupCount";
    roles[GroupKeyRole] = "groupKey";
    roles[GroupExpandedRole] = "groupExpanded";
    roles[IsGroupChildRole] = "isGroupChild";
    roles[GroupFolderRole] = "groupFolder";
    roles[GroupMembersRole] = "groupMembers";
    return roles;
}

QVariant SortedActivityListModel::data(const QModelIndex &index, int role) const
{
    if (role < GroupCountRole || role > GroupMembersRole) {
        return QSortFilterProxyModel::data(index, role);
    }

    const auto sourceRow = mapToSource(index).row();
    const auto group = groupForSourceRow(sourceRow);
    // Server activities about several files expand the same way as folded groups
    const auto objectsKey = [&index] {
        const auto activity = index.data(ActivityListModel::ActivityRole).value<Activity>();
        return activity._objects.size() > 1 ? u"objects\x1f%1\x1f%2"_s.arg(activity._accName).arg(activity._id) : QString();
    };
    switch (role) {
    case GroupCountRole:
        // A group about one file is shown as that file's row
        return group && group->headRow == sourceRow && group->count > 1 ? group->count : 0;
    case GroupKeyRole:
        return group ? group->key : objectsKey();
    case GroupExpandedRole: {
        const auto key = group ? group->key : objectsKey();
        return !key.isEmpty() && _expandedGroups.contains(key);
    }
    case GroupMembersRole: {
        QVariantList members;
        if (!group || group->headRow != sourceRow) {
            return members;
        }
        auto rows = group->rows;
        const auto model = sourceModel();
        std::sort(rows.begin(), rows.end(), [model](const int left, const int right) {
            return model->index(left, 0).data(ActivityListModel::ActivityRole).value<Activity>()._dateTime
                > model->index(right, 0).data(ActivityListModel::ActivityRole).value<Activity>()._dateTime;
        });
        QSet<QString> listedFiles;
        for (const auto row : std::as_const(rows)) {
            const auto memberIndex = model->index(row, 0);
            const auto relativeTime = memberIndex.data(ActivityListModel::RelativeTimeRole);
            const auto exactTime = memberIndex.data(ActivityListModel::ExactTimeRole);
            // A server activity about several files lists each of its files
            const auto objects = memberIndex.data(ActivityListModel::ObjectsRole).toList();
            for (const auto &object : objects) {
                const auto objectMap = object.toMap();
                // Newest first: an app changed by several activities is listed once, with its latest change
                const QString file = objectMap.value(u"folder"_s).toString() + u'/' + objectMap.value(u"fileName"_s).toString();
                if (listedFiles.contains(file)) {
                    continue;
                }
                listedFiles.insert(file);
                members.append(QVariantMap{
                    {u"activityIndex"_s, row},
                    {u"objectIndex"_s, objectMap.value(u"objectIndex"_s)},
                    {u"fileName"_s, objectMap.value(u"fileName"_s)},
                    {u"folder"_s, objectMap.value(u"folder"_s)},
                    {u"relativeTime"_s, relativeTime},
                    {u"exactTime"_s, exactTime},
                });
            }
            if (objects.isEmpty()) {
                const QString file =
                    memberIndex.data(ActivityListModel::ParentFolderRole).toString() + u'/' + memberIndex.data(ActivityListModel::FileNameRole).toString();
                if (!file.endsWith(u'/') && listedFiles.contains(file)) {
                    continue;
                }
                listedFiles.insert(file);
                members.append(QVariantMap{
                    {u"activityIndex"_s, row},
                    {u"objectIndex"_s, -1},
                    {u"fileName"_s, memberIndex.data(ActivityListModel::FileNameRole)},
                    {u"folder"_s, memberIndex.data(ActivityListModel::ParentFolderRole)},
                    {u"relativeTime"_s, relativeTime},
                    {u"exactTime"_s, exactTime},
                });
            }
        }
        return members;
    }
    case IsGroupChildRole:
        return group && group->headRow != sourceRow;
    case GroupFolderRole:
        return group ? group->folder : QString();
    default:
        return {};
    }
}

bool SortedActivityListModel::timeline() const
{
    return _timeline;
}

void SortedActivityListModel::setTimeline(const bool timeline)
{
    if (_timeline == timeline) {
        return;
    }
    _timeline = timeline;
    if (_timeline) {
        const auto settings = ConfigFile::settingsWithGroup(activityWindowSettingsGroup);
        const auto grouping = settings->value(groupingSettingsKey, true).toBool();
        if (_grouping != grouping) {
            _grouping = grouping;
            Q_EMIT groupingChanged();
        }
        _relativeTimeTimer.start();
    } else {
        _relativeTimeTimer.stop();
    }
    Q_EMIT timelineChanged();
    rebuild();
}

QString SortedActivityListModel::categoryFilter() const
{
    return _categoryFilter;
}

void SortedActivityListModel::setCategoryFilter(const QString &categoryFilter)
{
    if (_categoryFilter == categoryFilter) {
        return;
    }
    _categoryFilter = categoryFilter;
    Q_EMIT categoryFilterChanged();
    invalidate();
}

QString SortedActivityListModel::searchText() const
{
    return _searchText;
}

void SortedActivityListModel::setSearchText(const QString &searchText)
{
    if (_searchText == searchText) {
        return;
    }
    _searchText = searchText;
    Q_EMIT searchTextChanged();
    invalidate();
}

bool SortedActivityListModel::grouping() const
{
    return _grouping;
}

void SortedActivityListModel::setGrouping(const bool grouping)
{
    if (_grouping == grouping) {
        return;
    }
    _grouping = grouping;
    if (_timeline) {
        const auto settings = ConfigFile::settingsWithGroup(activityWindowSettingsGroup);
        settings->setValue(groupingSettingsKey, _grouping);
    }
    Q_EMIT groupingChanged();
    // Members of folded groups become rows of their own (or the reverse), and the remaining rows lose or gain their group
    invalidate();
    if (rowCount() > 0) {
        Q_EMIT dataChanged(index(0, 0),
                           index(rowCount() - 1, 0),
                           {GroupCountRole, GroupKeyRole, GroupExpandedRole, IsGroupChildRole, GroupFolderRole, GroupMembersRole});
    }
}

int SortedActivityListModel::unreadMessageCount() const
{
    return _unreadMessageCount;
}

int SortedActivityListModel::messageCount() const
{
    return _messageCount;
}

int SortedActivityListModel::issueCount() const
{
    return _issueCount;
}

void SortedActivityListModel::toggleGroup(const QString &groupKey)
{
    if (groupKey.isEmpty()) {
        return;
    }
    if (_expandedGroups.contains(groupKey)) {
        _expandedGroups.remove(groupKey);
    } else {
        _expandedGroups.insert(groupKey);
    }
    // Members are listed inside the group's row, so no rows come or go
    if (rowCount() > 0) {
        Q_EMIT dataChanged(index(0, 0), index(rowCount() - 1, 0), {GroupExpandedRole});
    }
}

void SortedActivityListModel::refreshTimes()
{
    rebuild();
    // Views keep the section of a row until its data changes
    if (rowCount() > 0) {
        Q_EMIT dataChanged(index(0, 0), index(rowCount() - 1, 0), {ActivityListModel::RelativeTimeRole, ActivityListModel::TimeSectionRole});
    }
}

void SortedActivityListModel::markGroupsStale()
{
    _groupsValid = false;
    _newSourceRows.clear();
    scheduleRebuild();
}

void SortedActivityListModel::moveGroupRows(const std::function<int(int)> &newRow)
{
    // newRow() gives -1 for a removed row
    QHash<int, QString> keyForRow;
    for (auto it = _groupKeyForRow.cbegin(); it != _groupKeyForRow.cend(); ++it) {
        if (const auto row = newRow(it.key()); row >= 0) {
            keyForRow.insert(row, it.value());
        }
    }
    _groupKeyForRow = keyForRow;
    for (auto &group : _groups) {
        QList<int> rows;
        for (const auto row : std::as_const(group.rows)) {
            if (const auto moved = newRow(row); moved >= 0) {
                rows.append(moved);
            }
        }
        group.rows = rows;
        // Members are kept newest first, so the next one takes over from a removed head
        const auto head = newRow(group.headRow);
        group.headRow = head >= 0 ? head : rows.value(0, -1);
    }
    QSet<int> newRows;
    for (const auto row : std::as_const(_newSourceRows)) {
        if (const auto moved = newRow(row); moved >= 0) {
            newRows.insert(moved);
        }
    }
    _newSourceRows = newRows;
}

void SortedActivityListModel::slotSourceRowsInserted(const QModelIndex &parent, const int first, const int last)
{
    if (parent.isValid()) {
        return;
    }
    const auto count = last - first + 1;
    moveGroupRows([first, count](const int row) {
        return row >= first ? row + count : row;
    });
    // Hidden until the rebuild has put them into their groups: shown on their own first, a page of older activities
    // would flash up row by row and then fold away
    if (_timeline && _groupsValid) {
        for (auto row = first; row <= last; ++row) {
            _newSourceRows.insert(row);
        }
    }
    scheduleRebuild();
}

void SortedActivityListModel::slotSourceRowsRemoved(const QModelIndex &parent, const int first, const int last)
{
    if (parent.isValid()) {
        return;
    }
    const auto count = last - first + 1;
    moveGroupRows([first, last, count](const int row) {
        return row < first ? row : row > last ? row - count : -1;
    });
    scheduleRebuild();
}

void SortedActivityListModel::scheduleRebuild()
{
    if (_timeline && !_rebuildTimer.isActive()) {
        _rebuildTimer.start();
    }
}

void SortedActivityListModel::rebuild()
{
    // Only which rows are shown changes here: invalidate() would emit a layout change without a sort hint, which
    // QML views handle as a model reset, so the list would jump back to the top whenever activities arrive
    beginFilterChange();
    _groupKeyForRow.clear();
    _groups.clear();
    auto unread = 0;
    auto messages = 0;
    auto issues = 0;

    struct SimilarChange {
        int row = -1;
        QDateTime time;
        QStringList files; // Paths, to count a file once however many changes are about it
        qint64 serverId = 0; // Only for server activities
        QStringList folders;
    };
    QHash<QString, QList<SimilarChange>> similarChanges;
    // Ids of all listed server activities, to tell whether two of them followed each other on the server
    QList<qint64> serverIds;

    const auto model = sourceModel();
    if (_timeline && model) {
        for (auto row = 0; row < model->rowCount(); ++row) {
            const auto sourceIndex = model->index(row, 0);
            const auto activity = sourceIndex.data(ActivityListModel::ActivityRole).value<Activity>();
            const auto category = ActivityListModel::categoryForActivity(activity);
            if (category == u"message"_s) {
                ++messages;
                if (sourceIndex.data(ActivityListModel::IsUnreadRole).toBool()) {
                    ++unread;
                }
            } else if (category == u"issue"_s) {
                ++issues;
            }

            if (activity._type == Activity::ActivityType) {
                serverIds.append(activity._id);
            }

            QString folder;
            const auto key = groupKeyForActivity(activity, &folder);
            if (key.isEmpty()) {
                continue;
            }
            QStringList files;
            for (const auto &object : activity._objects) {
                // Same form as below: folder without leading slash, then the name
                const auto parent = QFileInfo(object.second).path();
                files.append((parent == u"/"_s || parent == u"."_s ? QString() : parent.mid(parent.startsWith(u'/') ? 1 : 0)) + u'/'
                             + QFileInfo(object.second).fileName());
            }
            if (files.isEmpty()) {
                const auto fileName = sourceIndex.data(ActivityListModel::FileNameRole).toString();
                // Without a name a change is a file of its own
                files.append(fileName.isEmpty() ? u"\x1frow%1"_s.arg(row) : ActivityListModel::parentFolderForActivity(activity) + u'/' + fileName);
            }
            similarChanges[key].append(
                {row, activity._dateTime, files, activity._type == Activity::ActivityType ? activity._id : 0, foldersOfActivity(activity, folder)});
        }
    }

    std::sort(serverIds.begin(), serverIds.end());
    // The server stops merging after five files: a server activity continues the newer one when nothing else
    // happened on the server in between, as the server itself would have merged them
    const auto followEachOtherOnServer = [&serverIds](const SimilarChange &older, const SimilarChange &newer) {
        if (older.serverId <= 0 || newer.serverId <= older.serverId || older.time.secsTo(newer.time) > serverMergeWindowSeconds) {
            return false;
        }
        const auto next = std::upper_bound(serverIds.cbegin(), serverIds.cend(), older.serverId);
        return next != serverIds.cend() && *next == newer.serverId;
    };

    // Split similar changes into operations: a pause longer than groupingGapSeconds starts a new one
    const auto now = QDateTime::currentDateTime();
    for (auto it = similarChanges.begin(); it != similarChanges.end(); ++it) {
        auto &changes = it.value();
        std::sort(changes.begin(), changes.end(), [](const SimilarChange &left, const SimilarChange &right) {
            return left.time > right.time;
        });
        GroupInfo group;
        const auto finishGroup = [this, &group, &it] {
            if (group.rows.isEmpty()) {
                return;
            }
            // Named after its oldest change, which stays the same while newer changes join
            group.key = it.key() + QChar(0x1f) + group.oldestTime.toString(Qt::ISODateWithMs);
            for (const auto row : std::as_const(group.rows)) {
                _groupKeyForRow.insert(row, group.key);
            }
            _groups.insert(group.key, group);
            group = GroupInfo{};
        };
        const SimilarChange *previous = nullptr;
        for (const auto &change : std::as_const(changes)) {
            // Server activities only join while the whole group fits the server's own merge window: steady
            // syncing would otherwise chain days of changes into one group listed under "Today"
            const auto joinsServerSplit =
                previous && followEachOtherOnServer(change, *previous) && change.time.secsTo(group.headTime) <= serverMergeWindowSeconds;
            const auto pauseBefore = previous && group.oldestTime.secsTo(change.time) < -groupingGapSeconds;
            // A group is listed in its newest change's section, so it never takes changes from an older one
            const auto otherSection =
                previous && ActivityListModel::timeSectionForDateTime(change.time, now) != ActivityListModel::timeSectionForDateTime(group.headTime, now);
            if (otherSection || (pauseBefore && !joinsServerSplit)) {
                finishGroup();
            }
            if (group.rows.isEmpty()) {
                group.folder = change.folders.value(0);
                group.headRow = change.row;
                group.headTime = change.time;
            }
            for (const auto &folder : change.folders) {
                group.folder = commonFolder(group.folder, folder);
            }
            group.rows.append(change.row);
            for (const auto &file : change.files) {
                if (group.files.contains(file)) {
                    group.repeatsFiles = true;
                } else {
                    group.files.insert(file);
                }
            }
            group.count = static_cast<int>(group.files.size());
            group.oldestTime = change.time;
            previous = &change;
        }
        finishGroup();
    }
    _groupsValid = true;
    _newSourceRows.clear();

    if (unread != _unreadMessageCount || messages != _messageCount || issues != _issueCount) {
        _unreadMessageCount = unread;
        _messageCount = messages;
        _issueCount = issues;
        Q_EMIT countsChanged();
    }

    // Visible rows keep their order: a group's head row is its newest change, so it sorts by its own time
    endFilterChange(Direction::Rows);

    if (_timeline && model && lcActivity().isDebugEnabled()) {
        auto largest = _groups.cend();
        for (auto it = _groups.cbegin(); it != _groups.cend(); ++it) {
            if (largest == _groups.cend() || it->rows.size() > largest->rows.size()) {
                largest = it;
            }
        }
        QMap<QString, int> rowsPerSection;
        for (auto row = 0; row < rowCount(); ++row) {
            ++rowsPerSection[index(row, 0).data(ActivityListModel::TimeSectionRole).toString()];
        }
        qCDebug(lcActivity) << "Timeline:" << model->rowCount() << "activities," << rowCount() << "rows," << _groups.size() << "groups, rows per section"
                            << rowsPerSection << "largest group"
                            << (largest == _groups.cend() ? QString()
                                                          : u"%1 activities, %2 to %3"_s.arg(largest->rows.size())
                                                                .arg(largest->oldestTime.toString(Qt::ISODate), largest->headTime.toString(Qt::ISODate)));
    }

    updateActivitiesReadWhileLoading();
    if (_checkOlderAfterRebuild && _timeline) {
        checkPageAfterRebuild();
    }
}

const SortedActivityListModel::GroupInfo *SortedActivityListModel::groupForSourceRow(const int sourceRow) const
{
    if (!_timeline || !_grouping || !_groupsValid || !_searchText.isEmpty()) {
        return nullptr;
    }
    const auto keyIt = _groupKeyForRow.constFind(sourceRow);
    if (keyIt == _groupKeyForRow.cend()) {
        return nullptr;
    }
    const auto groupIt = _groups.constFind(*keyIt);
    // Changes about the same files fold even when they are few: an app shows once, not once per server activity
    if (groupIt == _groups.cend() || (groupIt->count < minimumGroupSize && !groupIt->repeatsFiles)) {
        return nullptr;
    }
    return &(*groupIt);
}

bool SortedActivityListModel::filterAcceptsRow(const int sourceRow, const QModelIndex &sourceParent) const
{
    if (!_timeline) {
        return true;
    }

    if (_newSourceRows.contains(sourceRow)) {
        return false;
    }

    const auto sourceIndex = sourceModel()->index(sourceRow, 0, sourceParent);
    const auto activity = sourceIndex.data(ActivityListModel::ActivityRole).value<Activity>();
    if (isDummy(activity)) {
        // The window shows loading and "Load older activities" in the list's footer
        return false;
    }

    const auto wantedCategory = categoryForFilter(_categoryFilter);
    if (!wantedCategory.isEmpty() && ActivityListModel::categoryForActivity(activity) != wantedCategory) {
        return false;
    }

    if (!_searchText.isEmpty()) {
        // File changes match by file name only: an entry about several files matches when one of its files does
        // (the window then lists just the matching files)
        if (ActivityListModel::categoryForActivity(activity) == u"file"_s) {
            if (activity._objects.size() > 1) {
                return std::any_of(activity._objects.cbegin(), activity._objects.cend(), [this](const auto &object) {
                    return QFileInfo(object.second).fileName().contains(_searchText, Qt::CaseInsensitive);
                });
            }
            return sourceIndex.data(ActivityListModel::FileNameRole).toString().contains(_searchText, Qt::CaseInsensitive);
        }
        const auto haystack = QStringList{sourceIndex.data(ActivityListModel::FileNameRole).toString(),
                                          activity._subjectDisplay.isEmpty() ? activity._subject : activity._subjectDisplay,
                                          activity._message}
                                  .join(QLatin1Char('\n'));
        return haystack.contains(_searchText, Qt::CaseInsensitive);
    }

    const auto group = groupForSourceRow(sourceRow);
    // Members are listed inside the group's row
    return !group || group->headRow == sourceRow;
}

bool SortedActivityListModel::timelineLessThan(const QModelIndex &sourceLeft, const QModelIndex &sourceRight) const
{
    const auto left = sourceLeft.data(ActivityListModel::ActivityRole).value<Activity>();
    const auto right = sourceRight.data(ActivityListModel::ActivityRole).value<Activity>();

    // Fetching indicator on top, "more activities available" at the bottom
    const auto rank = [](const Activity &activity) {
        switch (activity._type) {
        case Activity::DummyFetchingActivityType:
            return 0;
        case Activity::DummyMoreActivitiesAvailableType:
            return 3;
        default:
            return ActivityListModel::activityNeedsAttention(activity) ? 1 : 2;
        }
    };
    const auto leftRank = rank(left);
    const auto rightRank = rank(right);
    if (leftRank != rightRank) {
        return leftRank < rightRank;
    }

    // Keep folded groups together: members sort by their group's newest time
    const auto leftGroup = groupForSourceRow(sourceLeft.row());
    const auto rightGroup = groupForSourceRow(sourceRight.row());
    const auto leftTime = leftGroup ? leftGroup->headTime : left._dateTime;
    const auto rightTime = rightGroup ? rightGroup->headTime : right._dateTime;
    if (leftTime != rightTime) {
        return leftTime > rightTime;
    }
    if (leftGroup != rightGroup) {
        return leftGroup ? (rightGroup ? leftGroup->key < rightGroup->key : false) : true;
    }
    if (left._dateTime != right._dateTime) {
        return left._dateTime > right._dateTime;
    }
    return sourceLeft.row() < sourceRight.row();
}
}
