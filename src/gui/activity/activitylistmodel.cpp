/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2016 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "activitylistmodel.h"

#include "account.h"
#include "accountstate.h"
#include "accountmanager.h"
#include "conflictdialog.h"
#include "folderman.h"
#include "owncloudgui.h"
#include "guiutility.h"
#include "invalidfilenamedialog.h"
#include "caseclashfilenamedialog.h"
#include "activitydata.h"
#include "systray.h"
#include "talkreply.h"
#include "common/utility.h"

#include "configfile.h"
#include "networkjobs.h"
#include "openfilemanager.h"
#include "openwith.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "gui/macOS/fileprovidersettingscontroller.h"
#include "gui/macOS/fileproviderutils.h"
#endif

#include <QAbstractListModel>
#include <QDesktopServices>
#include <QWidget>
#include <QJsonObject>
#include <QJsonDocument>
#include <QLoggingCategory>

#include <QBuffer>
#include <QClipboard>
#include <QFileInfo>
#include <QGuiApplication>
#include <QNetworkReply>
#include <QPointer>

#include <algorithm>
#include <memory>

using namespace Qt::StringLiterals;

namespace OCC {

Q_LOGGING_CATEGORY(lcActivity, "nextcloud.gui.activity", QtInfoMsg)

constexpr auto defaultRecentActivityPreviewCount = 5;

namespace {

struct RecentActivityPreviewItem {
    int row = -1;
    Activity activity;
};

Activity::RichSubjectParameter richParameter(const Activity &activity, const QString &key)
{
    return activity._subjectRichParameters.value(key).value<Activity::RichSubjectParameter>();
}

/// Parent folder of a server path, without leading slash; empty for the top folder
QString parentOf(const QString &path)
{
    auto parent = QFileInfo(path).path();
    while (parent.startsWith(QLatin1Char('/'))) {
        parent.remove(0, 1);
    }
    return parent == u"."_s ? QString() : parent;
}
}

ActivityListModel::ActivityListModel(QObject *parent)
    : QAbstractListModel(parent)
{
}

ActivityListModel::ActivityListModel(AccountState *accountState,
    QObject *parent)
    : QAbstractListModel(parent)
    , _accountState(accountState)
{
    if (_accountState) {
        connect(_accountState, &AccountState::stateChanged,
                this, &ActivityListModel::accountStateChanged);
        _accountStateWasConnected = false;
    }
    loadLastReadTime();
}

QHash<int, QByteArray> ActivityListModel::roleNames() const
{
    auto roles = QAbstractListModel::roleNames();
    roles[DisplayPathRole] = "displayPath";
    roles[PathRole] = "path";
    roles[OpenablePathRole] = "openablePath";
    roles[DisplayLocationRole] = "displayLocation";
    roles[LinkRole] = "link";
    roles[MessageRole] = "message";
    roles[ActionRole] = "type";
    roles[IconRole] = "icon";
    roles[ActionTextRole] = "subject";
    roles[ActionsLinksRole] = "links";
    roles[ActionsLinksContextMenuRole] = "linksContextMenu";
    roles[ActionsLinksForActionButtonsRole] = "linksForActionButtons";
    roles[ActionTextColorRole] = "activityTextTitleColor";
    roles[ObjectTypeRole] = "objectType";
    roles[ObjectIdRole] = "objectId";
    roles[ObjectNameRole] = "objectName";
    roles[PointInTimeRole] = "dateTime";
    roles[DisplayActions] = "displayActions";
    roles[ShowFileDetailsRole] = "showFileDetails";
    roles[ShareableRole] = "isShareable";
    roles[DismissableRole] = "isDismissable";
    roles[IsCurrentUserFileActivityRole] = "isCurrentUserFileActivity";
    roles[IsCurrentUserFileActivityRole] = "isCurrentUserFileActivity";
    roles[ThumbnailRole] = "thumbnail";
    roles[TalkNotificationConversationTokenRole] = "conversationToken";
    roles[TalkNotificationMessageIdRole] = "messageId";
    roles[TalkNotificationMessageSentRole] = "messageSent";
    roles[TalkNotificationUserAvatarRole] = "userAvatar";
    roles[ActivityIndexRole] = "activityIndex";
    roles[ActivityRole] = "activity";
    roles[ActivityIntegrationRole] = "serverHasIntegration";
    roles[FileNameRole] = "fileName";
    roles[ActivitySummaryRole] = "activitySummary";
    roles[RelativeTimeRole] = "relativeTime";
    roles[TimeSectionRole] = "timeSection";
    roles[CategoryRole] = "category";
    roles[NeedsAttentionRole] = "needsAttention";
    roles[IsDeletableMessageRole] = "isDeletableMessage";
    roles[IsUnreadRole] = "isUnread";
    roles[FileIdRole] = "fileId";
    roles[IsFileProviderItemRole] = "isFileProviderItem";
    roles[ParentFolderRole] = "parentFolder";
    roles[ChangeKindRole] = "changeKind";
    roles[ObjectCountRole] = "objectCount";
    roles[FullSubjectRole] = "fullSubject";
    roles[ExactTimeRole] = "exactTime";
    roles[ObjectsRole] = "objects";

    return roles;
}

void ActivityListModel::setAccountState(AccountState *state)
{
    if (_accountState == state) {
        return;
    }

    _accountState = state;
    Q_EMIT accountStateChanged();
    if (_accountState) {
        connect(_accountState, &AccountState::stateChanged,
                this, &ActivityListModel::accountStateHasChanged);
        _accountStateWasConnected = false;
    }
    _fileProviderRootPath.clear();
    loadLastReadTime();
}

void ActivityListModel::setCurrentItem(const int currentItem)
{
    _currentItem = currentItem;
}

void ActivityListModel::sendReplyMessage(const int activityIndex, const QString &conversationToken, const QString &message, const QString &replyTo)
{
    if (!_accountState || conversationToken.isEmpty() || message.isEmpty()) {
        return;
    }

    auto *const talkReply = new TalkReply(_accountState, this);
    connect(talkReply, &TalkReply::replyMessageSent, this, [this, activityIndex](const QString &replyMessage) {
        setReplyMessageSent(activityIndex, replyMessage);
    });
    talkReply->sendReplyMessage(conversationToken, message, replyTo);
}

void ActivityListModel::setAndRefreshCurrentlyFetching(bool value)
{
    if (_currentlyFetching == value) {
        return;
    }
    _currentlyFetching = value;
    insertOrRemoveDummyFetchingActivity();
    Q_EMIT pagingStateChanged();
}

bool ActivityListModel::currentlyFetching() const
{
    return _currentlyFetching;
}

void ActivityListModel::setDoneFetching(bool value)
{
    _doneFetching = value;
}

void ActivityListModel::setHideOldActivities(bool value)
{
    _hideOldActivities = value;
}

void ActivityListModel::setDisplayActions(bool value)
{
    _displayActions = value;
}

QVariant ActivityListModel::data(const QModelIndex &index, int role) const
{
    Q_ASSERT(checkIndex(index, QAbstractItemModel::CheckIndexOption::IndexIsValid | QAbstractItemModel::CheckIndexOption::ParentIsInvalid));

    const auto activity = _finalList.at(index.row());
    const auto accountState = AccountManager::instance()->account(activity._accName);
    if (!accountState && _accountState != accountState.data()) {
        return QVariant();
    }
    const auto getFilePath = [&]() {
        const auto fileName = activity._fileAction == QStringLiteral("file_renamed") ? activity._renamedFile
                                                                                     : activity._file;
        if (!fileName.isEmpty()) {
            const auto folder = FolderMan::instance()->folder(activity._folder);

            const QString relPath = folder ? folder->remotePathTrailingSlash() + fileName
                                           : fileName;

            const auto localFiles = FolderMan::instance()->findFileInLocalFolders(relPath, accountState->account());

            if (localFiles.isEmpty()) {
                // Accounts using the macOS File Provider have no sync folder to search
                return localPathForActivity(activity);
            }

            // If this is an E2EE file or folder, pretend we got no path, hiding the share button which is what we want
            if (folder) {
                SyncJournalFileRecord rec;
                if (!folder->journalDb()->getFileRecord(relPath.mid(1), &rec)) {
                    qCWarning(lcActivity) << "could not get file from local DB" << fileName.mid(1);
                }
                if (rec.isValid() && (rec.isE2eEncrypted() || !rec._e2eMangledName.isEmpty())) {
                    return QString();
                }
            }

            return localFiles.constFirst();
        }

        return QString();
    };

    const auto getDisplayPath = [&activity, &accountState]() {
        if (!activity._file.isEmpty()) {
            const auto folder = FolderMan::instance()->folder(activity._folder);

            QString relPath = folder ? folder->remotePathTrailingSlash() + activity._file : activity._file;

            const auto localFiles = FolderMan::instance()->findFileInLocalFolders(relPath, accountState->account());

            if (localFiles.count() > 0) {
                if (relPath.startsWith('/') || relPath.startsWith('\\')) {
                    return relPath.remove(0, 1);
                } else {
                    return relPath;
                }
            }
        }
        return QString();
    };

    const auto displayLocation = [&]() {
        const auto displayPath = QFileInfo(getDisplayPath()).path();
        return displayPath == "." || displayPath == "/" ? QString() : Utility::escape(displayPath);
    };

    const auto generatePreviewMap = [](const PreviewData &preview) {
        return(QVariantMap {
            {QStringLiteral("source"), QStringLiteral("image://tray-image-provider/").append(preview._source)},
               {QStringLiteral("link"), preview._link},
               {QStringLiteral("mimeType"), preview._mimeType},
               {QStringLiteral("fileId"), preview._fileId},
               {QStringLiteral("view"), preview._view},
               {QStringLiteral("isMimeTypeIcon"), preview._isMimeTypeIcon},
               {QStringLiteral("filename"), preview._filename},
               {QStringLiteral("isUserAvatar"), false},
        });
    };

    const auto generateAvatarThumbnailMap = [](const QString &avatarThumbnailUrl) {
        return QVariantMap {
            {QStringLiteral("source"), avatarThumbnailUrl},
            {QStringLiteral("isMimeTypeIcon"), false},
            {QStringLiteral("isUserAvatar"), true},
        };
    };

    const auto generateIconPath = [&]() {
        auto colorIconPath = QStringLiteral("image://svgimage-custom-color/%1");
        if (activity._type == Activity::NotificationType && !activity._talkNotificationData.userAvatar.isEmpty()) {
            return QStringLiteral("image://svgimage-custom-color/talk-bordered.svg");
        } else if (activity._type == Activity::SyncResultType) {
            return colorIconPath.arg("error.svg");
        } else if (activity._type == Activity::SyncFileItemType) {
            if (activity._syncFileItemStatus == SyncFileItem::NormalError
                || activity._syncFileItemStatus == SyncFileItem::FatalError
                || activity._syncFileItemStatus == SyncFileItem::DetailError
                || activity._syncFileItemStatus == SyncFileItem::BlacklistedError) {
                return colorIconPath.arg("error.svg");
            } else if (activity._syncFileItemStatus == SyncFileItem::SoftError
                || activity._syncFileItemStatus == SyncFileItem::Conflict
                || activity._syncFileItemStatus == SyncFileItem::Restoration
                || activity._syncFileItemStatus == SyncFileItem::FileLocked
                || activity._syncFileItemStatus == SyncFileItem::FileNameInvalid
                || activity._syncFileItemStatus == SyncFileItem::FileNameInvalidOnServer
                || activity._syncFileItemStatus == SyncFileItem::FileNameClash) {
                return colorIconPath.arg("warning.svg");
            } else if (activity._syncFileItemStatus == SyncFileItem::FileIgnored) {
                return colorIconPath.arg("info.svg");
            } else {
                // File sync successful
                if (activity._fileAction == "file_created") {
                    return activity._previews.empty() ? colorIconPath.arg("add.svg")
                                                      : colorIconPath.arg("add-bordered.svg");
                } else if (activity._fileAction == "file_deleted") {
                    return activity._previews.empty() ? colorIconPath.arg("delete.svg")
                                                      : colorIconPath.arg("delete-bordered.svg");
                } else {
                    return activity._previews.empty() ? colorIconPath.arg("change.svg")
                                                      : colorIconPath.arg("change-bordered.svg");
                }
            }
        } else {
            // We have an activity
            if (activity._icon.isEmpty()) {
                return colorIconPath.arg("activity.svg");
            }

            // using tray-image-provider here as it can read from URLs
            return QStringLiteral("image://tray-image-provider/%1").arg(activity._icon);
        }
    };

    switch (role) {
    case DisplayPathRole:
        return getDisplayPath();
    case PathRole:
        return getFilePath();
    case OpenablePathRole:
        return getFilePath();
    case DisplayLocationRole:
        return displayLocation();
    case ActionsLinksRole: {
        QList<QVariant> customList;
        for (const auto &activityLink : std::as_const(activity._links)) {
            customList << QVariant::fromValue(activityLink);
        }
        return customList;
    }

    case ActionsLinksContextMenuRole: {
        return ActivityListModel::convertLinksToMenuEntries(activity);
    }

    case ActionsLinksForActionButtonsRole: {
        return ActivityListModel::convertLinksToActionButtons(activity);
    }

    case IconRole:
        return generateIconPath();
    case ObjectTypeRole:
        return activity._objectType;
    case ObjectIdRole:
        return activity._objectId;
    case ObjectNameRole:
        return activity._objectName;
    case ActionRole: {
        switch (activity._type) {
        case Activity::ActivityType:
        case Activity::DummyFetchingActivityType:
        case Activity::DummyMoreActivitiesAvailableType:
            return "Activity";
        case Activity::NotificationType:
        case Activity::OpenSettingsNotificationType:
            return "Notification";
        case Activity::SyncFileItemType:
            return "File";
        case Activity::SyncResultType:
            return "Sync";
        }
        break;
    }
    case ActionTextRole:
        if(activity._subjectDisplay.isEmpty()) {
            return activity._subject;
        }

        return activity._subjectDisplay;
    case ActionTextColorRole:
        return activity._id == -1 ? QLatin1String("#808080") : QLatin1String("#222");   // FIXME: This is a temporary workaround for _showMoreActivitiesAvailableEntry
    case MessageRole:
        return activity._message;
    case LinkRole: {
        if (activity._link.isEmpty()) {
            return "";
        } else {
            return activity._link.toString();
        }
    }
    case AccountRole:
        return activity._accName;
    case PointInTimeRole:
        //return a._id == -1 ? "" : QString("%1 - %2").arg(Utility::timeAgoInWords(a._dateTime.toLocalTime()), a._dateTime.toLocalTime().toString(Qt::DefaultLocaleShortDate));
        return activity._id == -1 ? "" : Utility::timeAgoInWords(activity._dateTime.toLocalTime());
    case AccountConnectedRole:
        return (accountState && accountState->isConnected());
    case DisplayActions:
        return _displayActions;
    case ShowFileDetailsRole:
        return _displayActions &&
                activity._objectType == QStringLiteral("files") &&
                activity._fileAction != "file_deleted" &&
                activity._syncFileItemStatus != SyncFileItem::FileIgnored &&
                !data(index, OpenablePathRole).toString().isEmpty();
    case DismissableRole:
        // Do not allow dismissal of things requiring user input regarding syncing
        return !activity._links.isEmpty() &&
                activity._syncFileItemStatus != SyncFileItem::FileNameClash &&
                activity._syncFileItemStatus != SyncFileItem::Conflict &&
                activity._syncFileItemStatus != SyncFileItem::FileNameInvalid &&
                activity._syncFileItemStatus != SyncFileItem::FileNameInvalidOnServer;
    case IsCurrentUserFileActivityRole:
        return activity._isCurrentUserFileActivity;
    case ThumbnailRole: {
        if ((activity._type == Activity::NotificationType || activity._type == Activity::OpenSettingsNotificationType) &&
            !activity._talkNotificationData.userAvatar.isEmpty()) {
            return generateAvatarThumbnailMap(activity._talkNotificationData.userAvatar);
        }

        if(activity._previews.empty()) {
            return {};
        }

        const auto preview = activity._previews[0];
        return(generatePreviewMap(preview));
    }
    case TalkNotificationConversationTokenRole:
        return activity._talkNotificationData.conversationToken;
    case TalkNotificationMessageIdRole:
        return activity._talkNotificationData.messageId;
    case TalkNotificationMessageSentRole:
        return replyMessageSent(activity);
    case TalkNotificationUserAvatarRole:
        return activity._talkNotificationData.userAvatar;
    case ActivityIndexRole:
        return index.row();
    case ActivityRole:
        return QVariant::fromValue(activity);
    case ActivityIntegrationRole:
        return accountState->account()->serverHasIntegration();
    case FileNameRole: {
        if (activity._isMultiObjectActivity && activity._type == Activity::ActivityType) {
            //: %1 is the number of files one server activity is about, always 2 or more
            return tr("%1 files").arg(activity._objects.size());
        }
        const auto remotePath = remotePathForActivity(activity);
        if (!remotePath.isEmpty()) {
            return QFileInfo(remotePath).fileName();
        }
        if (activity._type == Activity::SyncFileItemType && !activity._message.isEmpty()) {
            return QFileInfo(activity._message).fileName();
        }
        return QString();
    }
    case ActivitySummaryRole:
        return activitySummaryText(activity);
    case RelativeTimeRole:
        return activity._id == -1 && activity._type == Activity::DummyMoreActivitiesAvailableType ? QString() : relativeTimeText(activity._dateTime);
    case TimeSectionRole:
        if (activity._type == Activity::DummyFetchingActivityType || activity._type == Activity::DummyMoreActivitiesAvailableType) {
            return QString();
        }
        return activityNeedsAttention(activity) ? u"attention"_s : timeSectionForDateTime(activity._dateTime);
    case CategoryRole:
        return categoryForActivity(activity);
    case NeedsAttentionRole:
        return activityNeedsAttention(activity);
    case IsDeletableMessageRole:
        return activity._type == Activity::NotificationType && activity._id > 0;
    case IsUnreadRole:
        return categoryForActivity(activity) == u"message"_s && (!_lastReadTime.isValid() || activity._dateTime > _lastReadTime);
    case FileIdRole:
        return activity._objectType == u"files"_s ? activity._objectId : 0;
    case IsFileProviderItemRole:
        return isFileProviderAccount();
    case ParentFolderRole: {
        const auto category = categoryForActivity(activity);
        if ((category != u"file"_s && category != u"share"_s) || changeKindForActivity(activity) == u"moved"_s) {
            return QString();
        }
        return parentFolderForActivity(activity);
    }
    case ChangeKindRole:
        return changeKindForActivity(activity);
    case ObjectCountRole:
        return std::max(qsizetype{1}, activity._objects.size());
    case ObjectsRole: {
        QVariantList objects;
        if (activity._objects.size() < 2) {
            return objects;
        }
        for (auto i = 0; i < activity._objects.size(); ++i) {
            const auto &[fileId, path] = activity._objects.at(i);
            objects.append(QVariantMap{
                {u"objectIndex"_s, i},
                {u"fileName"_s, QFileInfo(path).fileName()},
                {u"folder"_s, parentOf(path)},
                {u"fileId"_s, fileId},
            });
        }
        return objects;
    }
    case FullSubjectRole:
        return activity._subjectDisplay.isEmpty() ? activity._subject : activity._subjectDisplay;
    case ExactTimeRole:
        return activity._dateTime.isValid() ? QLocale().toString(activity._dateTime.toLocalTime(), QLocale::ShortFormat) : QString();
    }

    return {};
}

int ActivityListModel::rowCount(const QModelIndex &parent) const
{
    if(parent.isValid()) {
        return 0;
    }

    return _finalList.count();
}

QVariantList ActivityListModel::recentActivityPreviewData(const int limit) const
{
    auto result = _recentActivityPreviewData;

    if (limit != defaultRecentActivityPreviewCount) {
        result = buildRecentActivityPreviewData(limit);
    }

    return result;
}

QVariantList ActivityListModel::notificationPreviewData() const
{
    return _notificationPreviewData;
}

QVariantList ActivityListModel::buildRecentActivityPreviewData(const int limit) const
{
    auto recentActivities = QVariantList{};

    if (limit <= 0) {
        return recentActivities;
    }

    auto candidates = QVector<RecentActivityPreviewItem>{};
    candidates.reserve(_finalList.size());

    for (auto row = 0; row < _finalList.size(); ++row) {
        const auto activity = _finalList.at(row);
        if (activity.isRecentActivityPreviewCandidate()) {
            candidates.push_back({row, activity});
        }
    }

    std::stable_sort(candidates.begin(), candidates.end(), [](const auto &left, const auto &right) {
        return left.activity._dateTime > right.activity._dateTime;
    });

    for (const auto &candidate : std::as_const(candidates)) {
        const auto previewText = candidate.activity.recentActivityPreviewText();
        if (previewText.title.isEmpty()) {
            continue;
        }

        const auto modelIndex = index(candidate.row);
        recentActivities.push_back(QVariantMap{
            {QStringLiteral("title"), previewText.title},
            {QStringLiteral("subtitle"), previewText.subtitle},
            {QStringLiteral("icon"), data(modelIndex, IconRole).toString()},
            {QStringLiteral("systemIconName"), candidate.activity.recentActivitySystemIconName()},
            {QStringLiteral("dateTime"), data(modelIndex, PointInTimeRole).toString()},
            {QStringLiteral("activityIndex"), candidate.row},
        });

        if (recentActivities.size() >= limit) {
            break;
        }
    }

    return recentActivities;
}

QVariantList ActivityListModel::buildNotificationPreviewData() const
{
    auto candidates = QVector<RecentActivityPreviewItem>{};
    candidates.reserve(_finalList.size());

    for (auto row = 0; row < _finalList.size(); ++row) {
        const auto activity = _finalList.at(row);
        if (activity.isNotificationPreviewCandidate()) {
            candidates.push_back({row, activity});
        }
    }

    std::stable_sort(candidates.begin(), candidates.end(), [](const auto &left, const auto &right) {
        return left.activity._dateTime > right.activity._dateTime;
    });

    auto notifications = QVariantList{};
    for (const auto &candidate : std::as_const(candidates)) {
        auto title = candidate.activity.compactNotificationTitle();
        auto subtitle = QString{};
        auto systemIconName = candidate.activity.recentActivitySystemIconName();
        if (candidate.activity._objectType == QStringLiteral("chat")
            && candidate.activity._subjectRichParameters.contains(QStringLiteral("user"))) {
            const auto user = candidate.activity._subjectRichParameters.value(QStringLiteral("user")).value<Activity::RichSubjectParameter>();
            if (!user.name.isEmpty() && !candidate.activity._message.isEmpty()) {
                title = user.name;
                subtitle = candidate.activity._message;
            }
        }
        if (candidate.activity._objectType == QStringLiteral("chat")
            || candidate.activity._objectType == QStringLiteral("room")) {
            systemIconName = QStringLiteral("message");
        }
        if (title.isEmpty()) {
            continue;
        }

        const auto modelIndex = index(candidate.row);
        const auto actions = candidate.activity.notificationPreviewActions();
        notifications.push_back(QVariantMap{
            {QStringLiteral("title"), title},
            {QStringLiteral("subtitle"), subtitle},
            {QStringLiteral("icon"), data(modelIndex, IconRole).toString()},
            {QStringLiteral("systemIconName"), systemIconName},
            {QStringLiteral("dateTime"), data(modelIndex, PointInTimeRole).toString()},
            {QStringLiteral("activityIndex"), candidate.row},
            {QStringLiteral("opensSettings"), candidate.activity._type == Activity::OpenSettingsNotificationType},
            {QStringLiteral("canDismiss"), candidate.activity.isDismissableActivity()},
            {QStringLiteral("actions"), actions},
        });
    }

    return notifications;
}

void ActivityListModel::refreshPreviewData()
{
    const auto recentActivityPreviewData = buildRecentActivityPreviewData(5);
    if (_recentActivityPreviewData != recentActivityPreviewData) {
        _recentActivityPreviewData = recentActivityPreviewData;
        Q_EMIT recentActivityPreviewDataChanged();
    }

    const auto notificationPreviewData = buildNotificationPreviewData();
    if (_notificationPreviewData != notificationPreviewData) {
        _notificationPreviewData = notificationPreviewData;
        Q_EMIT notificationPreviewDataChanged();
    }
}

bool ActivityListModel::canFetchMore(const QModelIndex &) const
{
    // We need to be connected to be able to fetch more
    if (_accountState && _accountState->isConnected() && Systray::instance()->isActivitySurfaceVisible()) {
        // If the fetching is reported to be done or we are currently fetching we can't fetch more
        if (!_doneFetching && !currentlyFetching()) {
            return true;
        }
    }

    return false;
}

void ActivityListModel::startFetchJob()
{
    if (!_accountState->isConnected() || currentlyFetching()) {
        return;
    }
    auto *job = new JsonApiJob(_accountState->account(), QLatin1String("ocs/v2.php/apps/activity/api/v2/activity"), this);
    QObject::connect(job, &JsonApiJob::jsonReceived,
        this, &ActivityListModel::activitiesReceived);

    QUrlQuery params;
    params.addQueryItem(QLatin1String("previews"), QLatin1String("true"));
    params.addQueryItem(QLatin1String("since"), QString::number(_currentItem));
    params.addQueryItem(QLatin1String("limit"), QString::number(50));
    job->addQueryParams(params);

    setAndRefreshCurrentlyFetching(true);
    qCInfo(lcActivity) << "Start fetching activities for " << _accountState->account()->displayName();
    job->start();
}

int ActivityListModel::currentItem() const
{
    return _currentItem;
}

bool ActivityListModel::loadingActivities() const
{
    return _currentlyFetching;
}

bool ActivityListModel::olderActivitiesAvailable() const
{
    return _oldestActivityId > 0 && !_allActivitiesLoaded && !_activityLoadFailed && (_showMoreActivitiesAvailableEntry || !_doneFetching);
}

bool ActivityListModel::activityLoadFailed() const
{
    return _activityLoadFailed;
}

bool ActivityListModel::allActivitiesLoaded() const
{
    return _allActivitiesLoaded;
}

QDateTime ActivityListModel::oldestLoadedActivityTime() const
{
    return _oldestActivityTime;
}

void ActivityListModel::ingestActivities(const QJsonArray &activities)
{
    ActivityList list;

    QDateTime oldestDate = QDateTime::currentDateTime();
    oldestDate = oldestDate.addDays(static_cast<qint64>(_maxActivitiesDays) * -1);

    // A refresh is done once it reaches activities that are already listed (or older ones, which paging fetches)
    auto reachedListedActivities = false;

    for (const auto &activity : activities) {
        const auto json = activity.toObject();

        auto a = Activity::fromActivityJson(json, _accountState->account());

        if (_refreshingNewest && _oldestActivityId > 0 && a._id < _oldestActivityId) {
            reachedListedActivities = true;
            continue;
        }

        if(_presentedActivities.contains(a._id)) {
            reachedListedActivities = true;
            continue;
        }

        // Internal steps of app uploads are not shown, but count as fetched
        if (!a._isBundleBookkeeping) {
            list.append(a);
        }
        _presentedActivities.insert(a._id);
        _currentItem = a._id;

        if (_refreshingNewest) {
            // New activities on top: they neither move the paging position nor count towards the page
            if (_refreshOldestId == 0 || a._id < _refreshOldestId) {
                _refreshOldestId = a._id;
                _refreshOldestTime = a._dateTime;
            }
            continue;
        }

        if (_oldestActivityId == 0 || a._id < _oldestActivityId) {
            _oldestActivityId = a._id;
            _oldestActivityTime = a._dateTime;
        }
        ++_activitiesInPage;

        if (_activitiesInPage >= _maxActivities || (_hideOldActivities && a._dateTime < oldestDate)) {
            _showMoreActivitiesAvailableEntry = true;
            _doneFetching = true;
            break;
        }
    }

    if (list.size() > 0) {
        addEntriesToActivityList(list);
        _activityLists.append(list);
    }

    if (_refreshingNewest) {
        if (reachedListedActivities || activities.isEmpty()) {
            finishRefreshingNewest();
        } else if (++_refreshPages >= _maxRefreshPages) {
            // So many new activities that the gap to the listed ones is not worth closing: the list starts
            // again with the new ones, and older ones come page by page as usual
            qCInfo(lcActivity) << "Over" << _refreshPages << "pages of new activities, restarting the list with them";
            ActivityList olderActivities;
            for (const auto &listed : std::as_const(_finalList)) {
                if (listed._type == Activity::ActivityType && listed._id < _refreshOldestId) {
                    olderActivities.append(listed);
                    _presentedActivities.remove(listed._id);
                }
            }
            removeActivitiesFromActivityList(olderActivities);
            _oldestActivityId = _refreshOldestId;
            _oldestActivityTime = _refreshOldestTime;
            _activitiesInPage = _maxActivities;
            _allActivitiesLoaded = false;
            _showMoreActivitiesAvailableEntry = true;
            _doneFetching = true;
            finishRefreshingNewest();
        } else {
            // Every activity of the page was new: the next page may hold more new ones
            startFetchJob();
        }
    }

    appendMoreActivitiesAvailableEntry();
}

void ActivityListModel::finishRefreshingNewest()
{
    _refreshingNewest = false;
    _refreshPages = 0;
    _refreshOldestId = 0;
    _refreshOldestTime = {};
    // Back to where paging stopped
    _currentItem = _oldestActivityId;
    Q_EMIT pagingStateChanged();
}

void ActivityListModel::removeMoreActivitiesAvailableEntries()
{
    ActivityList moreEntries;
    for (const auto &activity : std::as_const(_finalList)) {
        if (activity._type == Activity::DummyMoreActivitiesAvailableType) {
            moreEntries.append(activity);
        }
    }
    if (!moreEntries.isEmpty()) {
        removeActivitiesFromActivityList(moreEntries);
    }
}

void ActivityListModel::loadOlderActivities()
{
    qCDebug(lcActivity) << "Load older activities below" << _oldestActivityId << "fetching" << currentlyFetching();
    if (!_accountState || currentlyFetching()) {
        return;
    }
    if (_refreshingNewest) {
        // Left over from a refresh that failed
        finishRefreshingNewest();
    }
    _activitiesInPage = 0;
    _hideOldActivities = false;
    _showMoreActivitiesAvailableEntry = false;
    _doneFetching = false;
    _activityLoadFailed = false;
    removeMoreActivitiesAvailableEntries();

    // Continues below the oldest activity fetched so far (the newest ones when nothing was fetched yet)
    _currentItem = _oldestActivityId;
    Q_EMIT pagingStateChanged();
    if (canFetchActivities()) {
        startFetchJob();
    }
}

void ActivityListModel::appendMoreActivitiesAvailableEntry()
{
    const QString moreActivitiesEntryObjectType = QLatin1String("activity_fetch_more_activities");
    // New activities are appended after the entry, so look at the whole list
    if (_showMoreActivitiesAvailableEntry && !_finalList.isEmpty()
        && std::ranges::none_of(_finalList, [&moreActivitiesEntryObjectType](const Activity &activity) {
               return activity._objectType == moreActivitiesEntryObjectType;
           })) {
        Activity a;
        a._type = Activity::DummyMoreActivitiesAvailableType;
        a._accName = _accountState->account()->displayName();
        a._id = -1;
        a._objectType = moreActivitiesEntryObjectType;
        a._subject = tr("For more activities please open the Activity app.");
        a._dateTime = QDateTime::currentDateTime();

        if (const auto *app = _accountState->findApp(QLatin1String("activity"))) {
            a._link = app->url();
        }

        addEntriesToActivityList({a});
    }
}

void ActivityListModel::insertOrRemoveDummyFetchingActivity()
{
    const QString dummyFetchingActivityObjectType = QLatin1String("dummy_fetching_activity");

    if (_currentlyFetching && _finalList.isEmpty()) {
        _dummyFetchingActivities._type = Activity::DummyFetchingActivityType;
        _dummyFetchingActivities._accName = _accountState->account()->displayName();
        _dummyFetchingActivities._id = -2;
        _dummyFetchingActivities._objectType = dummyFetchingActivityObjectType;
        _dummyFetchingActivities._subject = tr("Fetching activities …");
        _dummyFetchingActivities._dateTime = QDateTime::currentDateTime();
        _dummyFetchingActivities._icon = QLatin1String("image://svgimage-custom-color/change-bordered.svg/");

        addEntriesToActivityList({_dummyFetchingActivities});
    } else if (!_finalList.isEmpty() && _finalList.first()._objectType == dummyFetchingActivityObjectType) {
        removeActivityFromActivityList(_dummyFetchingActivities);
    }
}

void ActivityListModel::activitiesReceived(const QJsonDocument &json, int statusCode)
{
    const auto activities = json.object().value("ocs"_L1).toObject().value("data"_L1).toArray();

    if (!_accountState) {
        return;
    }

    const auto wasRefreshingNewest = _refreshingNewest;
    setAndRefreshCurrentlyFetching(false);

    // No answer (network error, server error page). 304 Not Modified has no body either but means "no more activities".
    constexpr auto notModifiedStatusCode = 304;
    if (json.isNull() && statusCode != notModifiedStatusCode) {
        qCWarning(lcActivity) << "Fetching activities failed with status" << statusCode;
        _activityLoadFailed = true;
        // No automatic retries: loadOlderActivities() continues where the list stopped
        _doneFetching = true;
        if (_refreshingNewest) {
            _refreshPending = true;
            finishRefreshingNewest();
        }
        Q_EMIT pagingStateChanged();
        Q_EMIT activityJobStatusCode(statusCode);
        return;
    }

    if (activities.empty() && !_refreshingNewest) {
        _doneFetching = true;
        _allActivitiesLoaded = true;
    }

    const auto requestedSince = _currentItem;
    if (!activities.isEmpty()) {
        const auto newest = activities.first().toObject();
        const auto oldest = activities.last().toObject();
        qCDebug(lcActivity) << "Received" << activities.size() << "activities since" << requestedSince << "status" << statusCode << "refreshing"
                            << _refreshingNewest << "ids" << newest.value("activity_id"_L1).toInteger() << "to" << oldest.value("activity_id"_L1).toInteger()
                            << "dates" << newest.value("datetime"_L1).toString() << "to" << oldest.value("datetime"_L1).toString();
    } else {
        qCDebug(lcActivity) << "Received no activities since" << requestedSince << "status" << statusCode << "refreshing" << _refreshingNewest;
    }

    ingestActivities(activities);
    qCDebug(lcActivity) << "Activity list:" << rowCount() << "rows, page" << _activitiesInPage << "oldest" << _oldestActivityId << _oldestActivityTime << "done"
                        << _doneFetching << "all loaded" << _allActivitiesLoaded << "more entry" << _showMoreActivitiesAvailableEntry;
    Q_EMIT pagingStateChanged();

    Q_EMIT activityJobStatusCode(statusCode);

    if (_refreshPending && !currentlyFetching()) {
        _refreshPending = false;
        slotRefreshActivity();
    } else if (!_refreshingNewest && !_doneFetching && !currentlyFetching() && (wasRefreshingNewest || !activities.isEmpty())) {
        // The page is not full yet (or a refresh came while it was half loaded): fetch its next part here.
        // Views ask for more only when a new row shows up, and older activities that join groups already
        // listed add none, so "Load older activities" looked like it did nothing.
        startFetchJob();
    }
}

void ActivityListModel::addEntriesToActivityList(const ActivityList &activityList)
{
    if (activityList.isEmpty()) {
        return;
    }

    // filter activities that do not need to be added again
    ActivityList filteredList;
    std::copy_if(activityList.constBegin(), activityList.constEnd(), std::back_inserter(filteredList), [this](const auto &activity) -> bool {
        if (activity._type == Activity::NotificationType && _activeNotificationIds.contains(activity._id)) {
            return false;
        }
        return true;
    });

    if (filteredList.isEmpty()) {
        return;
    }

    const auto startRow = _finalList.count();

    beginInsertRows({}, startRow, startRow + filteredList.count() - 1);
    for(const auto &activity : std::as_const(filteredList)) {
        _finalList.append(activity);

        if (activity._syncFileItemStatus == SyncFileItem::Conflict) {
            _conflictsList.push_back(activity);
        }

        if (activity._type == Activity::NotificationType) {
            // new unseen notification, to avoid duplicate activities to appear add its id to the filter list
            _activeNotificationIds.insert(activity._id);
        }
    }
    endInsertRows();
    setHasSyncConflicts(!_conflictsList.isEmpty());
    // Appended rows do not move the previewed ones, so only a new preview candidate can change the previews
    if (std::ranges::any_of(filteredList, [](const auto &activity) {
            return activity.isRecentActivityPreviewCandidate() || activity.isNotificationPreviewCandidate();
        })) {
        refreshPreviewData();
    }
    Q_EMIT activityListChanged();
}

void ActivityListModel::accountStateHasChanged()
{
    if (!_accountState) {
        return;
    }

    if (_accountStateWasConnected == _accountState->isConnected()) {
        return;
    }

    if (!_accountState->isConnected()) {
        _durationSinceDisconnection.start();
    } else {
        _durationSinceDisconnection.invalidate();
    }

    _accountStateWasConnected = _accountState->isConnected();
}

void ActivityListModel::addErrorToActivityList(const Activity &activity, const ErrorType type)
{
    auto shouldAddError = false;

    switch (type)
    {
    case ErrorType::NetworkError:
        if (_durationSinceDisconnection.isValid() && _durationSinceDisconnection.hasExpired(3 * 60 *1000)) {
            shouldAddError = true;
        }
        break;
    case ErrorType::SyncError:
        shouldAddError = true;
        break;
    }

    // Each sync reports its errors again, e.g. every ignored file
    const auto isAlreadyListed = std::ranges::any_of(_notificationErrorsLists, [&activity](const auto &listedError) {
        return listedError == activity && listedError._folder == activity._folder;
    });

    if (shouldAddError && !isAlreadyListed) {
        qCWarning(lcActivity) << "Error successfully added to the notification list: " << type << activity._message << activity._subject << activity._syncResultStatus << activity._syncFileItemStatus;
        auto modifiedActivity = activity;
        if (type == ErrorType::NetworkError) {
            modifiedActivity._subject = tr("Network error occurred: client will retry syncing.");
        }
        addEntriesToActivityList({modifiedActivity});
        _notificationErrorsLists.prepend(modifiedActivity);
    }
}

void ActivityListModel::addNotificationToActivityList(const Activity &activity)
{
    qCDebug(lcActivity) << "Notification successfully added to the notification list: " << activity._subject;
    addEntriesToActivityList({activity});
    for (const auto &link : activity._links) {
        if (link._verb == QByteArrayLiteral("POST")
            || link._verb == QByteArrayLiteral("REPLY")
            || link._verb == QByteArrayLiteral("WEB")) {
            Q_EMIT interactiveActivityReceived();
        }
    }
}

void ActivityListModel::addSyncFileItemToActivityList(const Activity &activity)
{
    qCDebug(lcActivity) << "Successfully added to the activity list: " << activity._subject;
    addEntriesToActivityList({activity});
}

void ActivityListModel::removeActivityFromActivityList(int row)
{
    Activity activity = _finalList.at(row);
    removeActivityFromActivityList(activity);
}

void ActivityListModel::removeAllServerNotifications()
{
    ActivityList notifications;
    for (const auto &activity : std::as_const(_finalList)) {
        if (activity._type == Activity::NotificationType && activity._id > 0) {
            notifications.append(activity);
        }
    }
    removeActivitiesFromActivityList(notifications);
}

void ActivityListModel::removeActivityFromActivityList(const Activity &activity)
{
    removeActivitiesFromActivityList({activity});
}

void ActivityListModel::removeActivitiesFromActivityList(const ActivityList &activities)
{
    if (activities.isEmpty()) {
        return;
    }

    const auto shouldRemove = [&activities](const Activity &activity) {
        return activities.contains(activity);
    };

    // Remove adjacent rows in one go
    auto removedAny = false;
    for (auto first = qsizetype{0}; first < _finalList.size();) {
        if (!shouldRemove(_finalList.at(first))) {
            ++first;
            continue;
        }

        auto last = first;
        while (last + 1 < _finalList.size() && shouldRemove(_finalList.at(last + 1))) {
            ++last;
        }

        beginRemoveRows({}, static_cast<int>(first), static_cast<int>(last));
        _finalList.remove(first, last - first + 1);
        endRemoveRows();
        removedAny = true;
    }

    _notificationErrorsLists.removeIf(shouldRemove);
    _conflictsList.removeIf(shouldRemove);
    for (const auto &activity : activities) {
        if (activity._type != Activity::NotificationType) {
            continue;
        }

        _activeNotificationIds.remove(activity._id);
    }

    // Rebuilding the previews scans the whole list, so it is done once for all removed activities
    if (removedAny) {
        setHasSyncConflicts(!_conflictsList.isEmpty());
        refreshPreviewData();
        Q_EMIT activityListChanged();
    }
}

#ifdef BUILD_FILE_PROVIDER_MODULE
qint64 ActivityListModel::fileProviderQuotaSummaryActivityId(const QString &domainIdentifier)
{
    return -static_cast<qint64>(qHash(QStringLiteral("fp-quota-summary:") + domainIdentifier));
}

qint64 ActivityListModel::fileProviderQuotaItemActivityId(
    const QString &domainIdentifier, const QString &relativePath, const QString &fileName)
{
    return -static_cast<qint64>(qHash(QStringLiteral("fp-quota-item:") + domainIdentifier + relativePath + fileName));
}

void ActivityListModel::removeFileProviderQuotaActivitiesForDomain(const QString &domainIdentifier)
{
    if (domainIdentifier.isEmpty()) {
        return;
    }

    const auto summaryId = fileProviderQuotaSummaryActivityId(domainIdentifier);

    // Both the per-folder summary (constructed by `User::slotFileProviderInsufficientQuotaSummary`)
    // and each per-item entry (constructed by `slotFileProviderInsufficientQuotaForItem`) stamp
    // the file provider domain identifier into `_folder` for exactly this reason: the retry
    // sweep can match by it without parsing subjects. A summary entry is identified by its
    // stable id; per-item entries are identified by `_folder == domainIdentifier` plus the
    // `DetailError` status (the only status we ever publish for these item entries).
    ActivityList toRemove;
    for (const auto &activity : std::as_const(_finalList)) {
        if (activity._id == summaryId) {
            toRemove.append(activity);
            continue;
        }
        if (activity._type == Activity::SyncFileItemType
            && activity._syncFileItemStatus == SyncFileItem::DetailError
            && activity._folder == domainIdentifier) {
            toRemove.append(activity);
        }
    }

    for (const auto &activity : std::as_const(toRemove)) {
        removeActivityFromActivityList(activity);
    }

    qCInfo(lcActivity) << "Removed" << toRemove.size()
                       << "file provider quota activities for domain" << domainIdentifier;
}
#endif

void ActivityListModel::removeOutdatedNotifications(const OCC::ActivityList &receivedNotifications)
{
    ActivityList activitiesToRemove;
    for (const auto &activity : std::as_const(_finalList)) {
        if (activity._type != Activity::NotificationType || receivedNotifications.contains(activity)) {
            continue;
        }

        qCDebug(lcActivity).nospace() << "marking notification activity for removal"
            << " activity.type=" << activity._type
            << " activity.id=" << activity._id
            << " activity.objectType=" << activity._objectType
            << " activity.accName=" << activity._accName;
        activitiesToRemove.push_back(activity);
    }

    for (const auto &toRemove : activitiesToRemove) {
        removeActivityFromActivityList(toRemove);
    }
}

void ActivityListModel::slotTriggerDefaultAction(const int activityIndex)
{
    if (activityIndex < 0 || activityIndex >= _finalList.size()) {
        qCWarning(lcActivity) << "Couldn't trigger default action at index" << activityIndex << "/ final list size:" << _finalList.size();
        return;
    }

    const auto modelIndex = index(activityIndex);
    const auto path = data(modelIndex, PathRole).toString();

    const auto activity = _finalList.at(activityIndex);
    if (activity._syncFileItemStatus == SyncFileItem::Conflict) {
        if (_conflictsList.size() > 1) {
            if (const auto systray = Systray::instance()) {
                systray->createResolveConflictsDialog(allConflicts());
            }
        } else {
            displaySingleConflictDialog(activity);
        }

        return;
    } else if (activity._syncFileItemStatus == SyncFileItem::FileNameClash) {
        triggerCaseClashAction(activity);
        return;
    } else if (activity._syncFileItemStatus == SyncFileItem::FileNameInvalid
               || activity._syncFileItemStatus == SyncFileItem::FileNameInvalidOnServer) {
        if (!_currentInvalidFilenameDialog.isNull()) {
            _currentInvalidFilenameDialog->close();
        }

        auto folder = FolderMan::instance()->folder(activity._folder);
        const auto fileLocation = activity._syncFileItemStatus == SyncFileItem::FileNameInvalidOnServer
            ? InvalidFilenameDialog::FileLocation::NewLocalFile
            : InvalidFilenameDialog::FileLocation::Default;
        const auto invalidMode = activity._syncFileItemStatus == SyncFileItem::FileNameInvalidOnServer
            ? InvalidFilenameDialog::InvalidMode::ServerInvalid
            : InvalidFilenameDialog::InvalidMode::SystemInvalid;

        _currentInvalidFilenameDialog = new InvalidFilenameDialog(_accountState->account(), folder,
            folder->filePath(activity._file), fileLocation, invalidMode);
        connect(_currentInvalidFilenameDialog, &InvalidFilenameDialog::accepted, folder, [folder]() {
            folder->scheduleThisFolderSoon();
        });
        connect(_currentInvalidFilenameDialog, &InvalidFilenameDialog::acceptedInvalidName, folder, [folder](const QString& filePath) {
            folder->acceptInvalidFileName(filePath);
            folder->scheduleThisFolderSoon();
        });
        _currentInvalidFilenameDialog->open();
        ownCloudGui::raiseDialog(_currentInvalidFilenameDialog);
        return;
    } else if (activity._type == Activity::OpenSettingsNotificationType) {
        Q_EMIT showSettingsDialog();
    }

    if (!path.isEmpty()) {
        QDesktopServices::openUrl(QUrl::fromLocalFile(path));
    } else {
        const auto link = data(modelIndex, LinkRole).toUrl();
        Utility::openBrowser(link);
    }
}

void ActivityListModel::triggerCaseClashAction(Activity activity)
{
    qCInfo(lcActivity) << "case clash conflict" << activity._file << activity._syncFileItemStatus;

    if (!_currentCaseClashFilenameDialog.isNull()) {
        _currentCaseClashFilenameDialog->close();
    }

    auto folder = FolderMan::instance()->folder(activity._folder);
    const auto conflictedRelativePath = activity._file;
    const auto conflictRecord = folder->journalDb()->caseConflictRecordByBasePath(conflictedRelativePath);

    const auto dir = QDir(folder->path());
    const auto conflictedPath = dir.filePath(conflictedRelativePath);
    const auto conflictTaggedPath = dir.filePath(conflictRecord.path);

    _currentCaseClashFilenameDialog = new CaseClashFilenameDialog(_accountState->account(),
                                                                  folder,
                                                                  conflictedPath,
                                                                  conflictTaggedPath);
    connect(_currentCaseClashFilenameDialog, &CaseClashFilenameDialog::successfulRename, folder, [folder, activity](const QString& filePath) {
        qCInfo(lcActivity) << "successfulRename" << filePath << activity._message;
        folder->acceptCaseClashConflictFileName(activity._message);
        folder->scheduleThisFolderSoon();
    });
    _currentCaseClashFilenameDialog->open();
    ownCloudGui::raiseDialog(_currentCaseClashFilenameDialog);
}

void ActivityListModel::displaySingleConflictDialog(const Activity &activity)
{
    Q_ASSERT(!activity._file.isEmpty());
    Q_ASSERT(!activity._folder.isEmpty());
    Q_ASSERT(Utility::isConflictFile(activity._file));

    const auto folder = FolderMan::instance()->folder(activity._folder);

    const auto conflictedRelativePath = activity._file;
    const auto baseRelativePath = folder->journalDb()->conflictFileBaseName(conflictedRelativePath.toUtf8());

    const auto dir = QDir(folder->path());
    const auto conflictedPath = dir.filePath(conflictedRelativePath);
    const auto basePath = dir.filePath(baseRelativePath);

    const auto baseName = QFileInfo(basePath).fileName();

    if (!_currentConflictDialog.isNull()) {
        _currentConflictDialog->close();
    }
    _currentConflictDialog = new ConflictDialog;
    _currentConflictDialog->setBaseFilename(baseName);
    _currentConflictDialog->setLocalVersionFilename(conflictedPath);
    _currentConflictDialog->setRemoteVersionFilename(basePath);
    _currentConflictDialog->setAttribute(Qt::WA_DeleteOnClose);
    connect(_currentConflictDialog, &ConflictDialog::accepted, folder, [folder]() {
        folder->scheduleThisFolderSoon();
    });
    _currentConflictDialog->open();
    ownCloudGui::raiseDialog(_currentConflictDialog);
}

void ActivityListModel::setHasSyncConflicts(bool conflictsFound)
{
    if (_hasSyncConflicts != conflictsFound) {
        _hasSyncConflicts = conflictsFound;
        Q_EMIT hasSyncConflictsChanged();
    }
}

void ActivityListModel::slotTriggerAction(const int activityIndex, const int actionIndex)
{
    if (activityIndex < 0 || activityIndex >= _finalList.size()) {
        qCWarning(lcActivity) << "Couldn't trigger action on activity at index" << activityIndex << "/ final list size:" << _finalList.size();
        return;
    }

    const auto activity = _finalList[activityIndex];

    if (actionIndex < 0 || actionIndex >= activity._links.size()) {
        qCWarning(lcActivity) << "Couldn't trigger action at index" << actionIndex << "/ actions list size:" << activity._links.size();
        return;
    }

    const auto action = activity._links[actionIndex];

    if (action._verb == "WEB") {
        Utility::openBrowser(QUrl(action._link));
        return;
    } else if (((action._verb == "FIX_CONFLICT_LOCALLY" || action._verb == "RENAME_LOCAL_FILE") &&
                activity._type == Activity::SyncFileItemType &&
                (activity._syncFileItemStatus == SyncFileItem::Conflict ||
                 activity._syncFileItemStatus == SyncFileItem::FileNameClash ||
                 activity._syncFileItemStatus == SyncFileItem::FileNameInvalid ||
                 activity._syncFileItemStatus == SyncFileItem::FileNameInvalidOnServer))) {
        slotTriggerDefaultAction(activityIndex);
        return;
    } else if (action._verb == ActivityLink::WhitelistFolderVerb && !activity._file.isEmpty()) { // _folder == folder alias/name, _file == folder/file path
        FolderMan::instance()->whitelistFolderPath(activity._file);
        removeActivityFromActivityList(activity);
        return;
    } else if (action._verb == ActivityLink::BlacklistFolderVerb && !activity._file.isEmpty()) {
        FolderMan::instance()->blacklistFolderPath(activity._file);
        removeActivityFromActivityList(activity);
        return;
    }
#ifdef BUILD_FILE_PROVIDER_MODULE
    else if (action._verb == ActivityLink::FileProviderRetryUploadsVerb) {
        const auto domainIdentifier = action._link;
        // Tell the system to drop the cached `.insufficientQuota` error and re-enumerate
        // (handled by `OCC::User::slotFileProviderRetryUploads`), then sweep the related
        // activity entries from the list so the user gets immediate feedback.
        Q_EMIT fileProviderRetryUploadsRequested(domainIdentifier);
        removeFileProviderQuotaActivitiesForDomain(domainIdentifier);
        return;
    } else if (action._verb == ActivityLink::FileProviderRestartExtensionVerb) {
        // The entry stays until the extension answers again, so a failed restart can be tried once more.
        Q_EMIT fileProviderRestartExtensionRequested(action._link);
        return;
    }
#endif

    Q_EMIT sendNotificationRequest(activity._accName, action._link, action._verb, activityIndex);
}

void ActivityListModel::slotTriggerDismiss(const int activityIndex)
{
    if (activityIndex < 0 || activityIndex >= _finalList.size()) {
        qCWarning(lcActivity) << "Couldn't trigger action on activity at index" << activityIndex << "/ final list size:" << _finalList.size();
        return;
    }

    constexpr auto deleteVerb = "DELETE";
    const auto activity = _finalList[activityIndex];

    Q_EMIT sendNotificationRequest(activity._accName, Utility::concatUrlPath(accountState()->account()->url(), "ocs/v2.php/apps/notifications/api/v2/notifications/" + QString::number(activity._id)).toString(), deleteVerb, activityIndex);
}

AccountState *ActivityListModel::accountState() const
{
    return _accountState;
}

QVariantList ActivityListModel::convertLinksToActionButtons(const Activity &activity)
{
    QVariantList customList;

    const auto &actionsList = activity.activityActionMetadata(maxActionButtons());
    for (const auto &action : actionsList) {
        customList << ActivityListModel::convertLinkToActionButton(action.link, action.actionIndex);
    }

    return customList;
}

QVariant ActivityListModel::convertLinkToActionButton(const OCC::ActivityLink &activityLink, const int actionIndex)
{
    auto activityLinkCopy = activityLink;

    const auto isReplyIconApplicable = activityLink._verb == QStringLiteral("REPLY");

    if (isReplyIconApplicable) {
        using namespace Qt::StringLiterals;

        const auto replyButtonPath = u"image://svgimage-custom-color/reply.svg/"_s;
        activityLinkCopy._imageSource = replyButtonPath;
        activityLinkCopy._imageSourceHovered = replyButtonPath;
    }

    return QVariantMap{
        {u"actionIndex"_s, actionIndex},
        {u"imageSource"_s, activityLinkCopy._imageSource},
        {u"imageSourceHovered"_s, activityLinkCopy._imageSourceHovered},
        {u"label"_s, activityLinkCopy._label},
        {u"link"_s, activityLinkCopy._link},
        {u"primary"_s, activityLinkCopy._primary},
        {u"verb"_s, QString::fromUtf8(activityLinkCopy._verb.constData(), activityLinkCopy._verb.size())},
    };
}

QVariantList ActivityListModel::convertLinksToMenuEntries(const Activity &activity)
{
    if (static_cast<quint32>(activity._links.size()) <= maxActionButtons()) {
        return {};
    }

    QVariantList customList;

    for (int i = maxActionButtons(); i < activity._links.size(); ++i) {
        const auto activityLinkLabel = activity._links[i]._label;
        const auto menuEntry = QVariantMap{{"actionIndex", i}, {"label", activityLinkLabel}};
        customList << menuEntry;
    }

    return customList;
}

bool ActivityListModel::canFetchActivities() const
{
    return _accountState->isConnected() && _accountState->account()->capabilities().hasActivities();
}

void ActivityListModel::fetchMore(const QModelIndex &)
{
    if (canFetchActivities()) {
        startFetchJob();
    }
}

void ActivityListModel::slotRefreshActivity()
{
    if (!canFetchActivities()) {
        if (_oldestActivityId == 0) {
            _doneFetching = true;
        }
        return;
    }

    if (currentlyFetching()) {
        // Runs when the current request is done
        _refreshPending = true;
        return;
    }

    if (_oldestActivityId == 0) {
        // Nothing listed yet: the first page
        _doneFetching = false;
        _currentItem = 0;
        _activitiesInPage = 0;
        _showMoreActivitiesAvailableEntry = false;
        _allActivitiesLoaded = false;
        _activityLoadFailed = false;
        startFetchJob();
        return;
    }

    // Look for new activities above the listed ones; paging keeps its position
    _refreshingNewest = true;
    _refreshPages = 0;
    _refreshOldestId = 0;
    _currentItem = 0;
    startFetchJob();
    if (!currentlyFetching()) {
        finishRefreshingNewest();
    }
}

void ActivityListModel::slotRefreshActivityInitial()
{
    if (_activityLists.isEmpty() && !currentlyFetching()) {
        slotRefreshActivity();
    }
}

void ActivityListModel::slotRemoveAccount()
{
    _finalList.clear();
    _conflictsList.clear();
    _activityLists.clear();
    _presentedActivities.clear();
    _activeNotificationIds.clear();
    setAndRefreshCurrentlyFetching(false);
    _doneFetching = false;
    _currentItem = 0;
    _oldestActivityId = 0;
    _oldestActivityTime = {};
    _activitiesInPage = 0;
    _refreshingNewest = false;
    _refreshPages = 0;
    _refreshOldestId = 0;
    _refreshOldestTime = {};
    _refreshPending = false;
    _activityLoadFailed = false;
    _allActivitiesLoaded = false;
    _showMoreActivitiesAvailableEntry = false;
    setHasSyncConflicts(false);
    Q_EMIT pagingStateChanged();
    refreshPreviewData();
    Q_EMIT activityListChanged();
}

void ActivityListModel::setReplyMessageSent(const int activityIndex, const QString &message)
{
    if (activityIndex < 0 || activityIndex >= _finalList.size()) {
        qCWarning(lcActivity) << "Couldn't trigger action on activity at index" << activityIndex << "/ final list size:" << _finalList.size();
        return;
    }

    _finalList[activityIndex]._talkNotificationData.messageSent = message;

    Q_EMIT dataChanged(index(activityIndex, 0), index(activityIndex, 0), {ActivityListModel::TalkNotificationMessageSentRole});
}

QString ActivityListModel::replyMessageSent(const Activity &activity) const
{
    return activity._talkNotificationData.messageSent;
}

bool ActivityListModel::hasSyncConflicts() const
{
    return _hasSyncConflicts;
}

ActivityList ActivityListModel::allConflicts() const
{
    return _conflictsList;
}

// MARK: - Activity window helpers

QDateTime ActivityListModel::lastReadTime() const
{
    return _lastReadTime;
}

void ActivityListModel::loadLastReadTime()
{
    if (!_accountState || !_accountState->account()) {
        return;
    }
    const auto settings = ConfigFile::settingsWithGroup(u"ActivityReadState"_s);
    _lastReadTime = settings->value(_accountState->account()->id()).toDateTime();
    Q_EMIT lastReadTimeChanged();
}

void ActivityListModel::markAllRead()
{
    if (!_accountState || !_accountState->account()) {
        return;
    }
    _lastReadTime = QDateTime::currentDateTime();
    const auto settings = ConfigFile::settingsWithGroup(u"ActivityReadState"_s);
    settings->setValue(_accountState->account()->id(), _lastReadTime);
    Q_EMIT lastReadTimeChanged();
    if (!_finalList.isEmpty()) {
        Q_EMIT dataChanged(index(0, 0), index(rowCount() - 1, 0), {IsUnreadRole});
    }
}

void ActivityListModel::openActivityAppInBrowser()
{
    if (_accountState && _accountState->account()) {
        Utility::openBrowser(Utility::concatUrlPath(_accountState->account()->url(), u"index.php/apps/activity"_s));
    }
}

QString ActivityListModel::categoryForActivity(const Activity &activity)
{
    switch (activity._type) {
    case Activity::NotificationType:
    case Activity::OpenSettingsNotificationType:
        return u"message"_s;
    case Activity::SyncResultType:
        return u"issue"_s;
    case Activity::SyncFileItemType:
        if (activity._syncFileItemStatus != SyncFileItem::NoStatus && activity._syncFileItemStatus != SyncFileItem::Success) {
            return u"issue"_s;
        }
        return u"file"_s;
    case Activity::ActivityType: {
        const auto kind = changeKindForActivity(activity);
        if (kind == u"shared"_s) {
            return u"share"_s;
        }
        if (activity._objectType == u"files"_s) {
            return u"file"_s;
        }
        return u"other"_s;
    }
    case Activity::DummyFetchingActivityType:
    case Activity::DummyMoreActivitiesAvailableType:
        break;
    }
    return u"other"_s;
}

bool ActivityListModel::activityNeedsAttention(const Activity &activity)
{
    switch (activity._type) {
    case Activity::SyncResultType:
        return activity._syncResultStatus == SyncResult::Error || activity._syncResultStatus == SyncResult::SetupError
            || activity._syncResultStatus == SyncResult::Problem;
    case Activity::SyncFileItemType:
        return activity._syncFileItemStatus != SyncFileItem::NoStatus && activity._syncFileItemStatus != SyncFileItem::Success
            && activity._syncFileItemStatus != SyncFileItem::FileIgnored;
    case Activity::OpenSettingsNotificationType:
        return true;
    case Activity::NotificationType:
        // Notifications that wait for a decision, e.g. accepting a share
        return std::any_of(activity._links.cbegin(), activity._links.cend(), [](const ActivityLink &link) {
            return link._verb == QByteArrayLiteral("POST");
        });
    default:
        return false;
    }
}

QString ActivityListModel::timeSectionForDateTime(const QDateTime &dateTime, const QDateTime &now)
{
    if (!dateTime.isValid()) {
        return u"older"_s;
    }
    const auto days = dateTime.toLocalTime().date().daysTo(now.toLocalTime().date());
    if (days <= 0) {
        return u"today"_s;
    }
    if (days == 1) {
        return u"yesterday"_s;
    }
    if (days < 7) {
        return u"week"_s;
    }
    if (days < 30) {
        return u"month"_s;
    }
    // One section per calendar month, e.g. "older:2026-11"
    return u"older:"_s + dateTime.toLocalTime().date().toString(u"yyyy-MM"_s);
}

QString ActivityListModel::relativeTimeText(const QDateTime &dateTime, const QDateTime &now)
{
    if (!dateTime.isValid()) {
        return QString();
    }
    const auto secs = dateTime.secsTo(now);
    if (secs < 60) {
        return tr("just now");
    }
    // Separate singular strings so English reads well without a plural translation file
    if (secs < 3600) {
        //: %1 is the number of minutes since the activity, 1 to 59
        return tr("%1 min ago").arg(secs / 60);
    }
    if (secs < 86400) {
        const auto hours = secs / 3600;
        //: %1 is the number of hours since the activity, 2 to 23
        return hours == 1 ? tr("1 hour ago") : tr("%1 hours ago").arg(hours);
    }
    const auto days = secs / 86400;
    if (days < 30) {
        //: %1 is the number of days since the activity, 2 to 29
        return days == 1 ? tr("1 day ago") : tr("%1 days ago").arg(days);
    }
    return QLocale::system().toString(dateTime.toLocalTime().date(), u"d MMM yyyy"_s);
}

QString ActivityListModel::changeKindForActivity(const Activity &activity)
{
    const auto &action = activity._fileAction;

    if (activity._type == Activity::ActivityType) {
        const auto oldFile = richParameter(activity, u"oldfile"_s);
        const auto newFile = richParameter(activity, u"newfile"_s);
        if (!oldFile.path.isEmpty() && !newFile.path.isEmpty()) {
            return parentOf(oldFile.path) == parentOf(newFile.path) ? u"renamed"_s : u"moved"_s;
        }
    }

    if (action == u"file_created"_s) {
        return u"created"_s;
    }
    if (action == u"file_changed"_s) {
        return u"edited"_s;
    }
    if (action == u"file_deleted"_s) {
        return u"deleted"_s;
    }
    if (action == u"file_restored"_s) {
        return u"restored"_s;
    }
    if (action == u"file_renamed"_s) {
        return u"renamed"_s;
    }
    if (action == u"shared"_s || action == u"remote_share"_s || action == u"public_links"_s) {
        return u"shared"_s;
    }
    if (action == u"comments"_s) {
        return u"commented"_s;
    }
    if (action == u"file_favorite_changed"_s || action == u"favorite"_s) {
        return u"favorite"_s;
    }
    if (action == u"systemtags"_s) {
        return u"tagged"_s;
    }
    return QString();
}

QString ActivityListModel::parentFolderForActivity(const Activity &activity)
{
    const auto newFile = richParameter(activity, u"newfile"_s);
    if (!newFile.path.isEmpty()) {
        return parentOf(newFile.path);
    }
    const auto fileName = activity._fileAction == u"file_renamed"_s && !activity._renamedFile.isEmpty() ? activity._renamedFile : activity._file;
    return parentOf(fileName);
}

QString ActivityListModel::remotePathForActivity(const Activity &activity) const
{
    if (activity._objectType != u"files"_s && activity._type != Activity::SyncFileItemType) {
        return QString();
    }

    const auto newFile = richParameter(activity, u"newfile"_s);
    auto fileName = !newFile.path.isEmpty()                                             ? newFile.path
        : activity._fileAction == u"file_renamed"_s && !activity._renamedFile.isEmpty() ? activity._renamedFile
                                                                                        : activity._file;
    if (fileName.isEmpty()) {
        return QString();
    }

    if (!activity._folder.isEmpty()) {
        if (const auto folder = FolderMan::instance()->folder(activity._folder)) {
            fileName = folder->remotePathTrailingSlash() + fileName;
        }
    }
    if (!fileName.startsWith(QLatin1Char('/'))) {
        fileName.prepend(QLatin1Char('/'));
    }
    return fileName;
}

bool ActivityListModel::isFileProviderAccount() const
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (!_accountState || !_accountState->account()) {
        return false;
    }
    return Mac::FileProviderSettingsController::instance()->vfsEnabledForAccount(_accountState->account()->userIdAtHostWithPort());
#else
    return false;
#endif
}

QString ActivityListModel::localPathForActivity(const Activity &activity) const
{
    if (!isFileProviderAccount() || changeKindForActivity(activity) == u"deleted"_s) {
        return QString();
    }
    return localPathForRemotePath(remotePathForActivity(activity));
}

QString ActivityListModel::localPathForRemotePath(const QString &remotePath) const
{
    if (remotePath.isEmpty() || !_accountState || !_accountState->account()) {
        return QString();
    }
    if (!isFileProviderAccount()) {
        const auto localFiles = FolderMan::instance()->findFileInLocalFolders(remotePath, _accountState->account());
        return localFiles.isEmpty() ? QString() : localFiles.constFirst();
    }
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (_fileProviderRootPath.isEmpty()) {
        // Blocking XPC call, so only done once per model. It also opens the sandbox access to the domain;
        // without it macOS refuses to open the files ("does not have permission to open").
        _fileProviderRootPath = Mac::FileProviderUtils::accessibleDomainRootPath(_accountState->account()->fileProviderDomainIdentifier());
    }
    if (_fileProviderRootPath.isEmpty()) {
        return QString();
    }
    // No existence check: looking up a path in the domain makes the system enumerate its folders
    // through the extension first, which blocked the main thread for minutes. Deleted files are
    // filtered out by the callers instead.
    return QDir::cleanPath(_fileProviderRootPath + remotePath);
#else
    return QString();
#endif
}

ActivityListModel::FileTarget ActivityListModel::fileTarget(const int activityIndex, const int objectIndex) const
{
    FileTarget target;
    if (activityIndex < 0 || activityIndex >= _finalList.size()) {
        qCWarning(lcActivity) << "Invalid activity index" << activityIndex << "/ list size:" << _finalList.size();
        return target;
    }
    const auto &activity = _finalList.at(activityIndex);
    const auto account = _accountState ? _accountState->account() : AccountPtr{};

    if (objectIndex >= 0) {
        if (objectIndex >= activity._objects.size() || !account) {
            qCWarning(lcActivity) << "Invalid object index" << objectIndex << "for activity" << activity._id;
            return target;
        }
        const auto &[fileId, path] = activity._objects.at(objectIndex);
        target.remotePath = path.startsWith(u'/') ? path : u'/' + path;
        target.fileId = fileId;
        target.deleted = changeKindForActivity(activity) == u"deleted"_s;
        target.localPath = target.deleted ? QString() : localPathForRemotePath(target.remotePath);
        target.link = target.deleted ? deletedFilesUrl(fileId) : fileId > 0 ? account->internalLinkUrl(QByteArray::number(fileId)) : QUrl{};
        target.time = activity._dateTime.isValid() ? activity._dateTime.toSecsSinceEpoch() : 0;
        if (target.link.isEmpty() && !target.deleted) {
            target.link = folderUrlShowing(target.remotePath);
        }
        return target;
    }

    target.remotePath = remotePathForActivity(activity);
    target.fileId = activity._objectType == u"files"_s ? activity._objectId : 0;
    target.localPath = data(index(activityIndex, 0), OpenablePathRole).toString();
    target.deleted = changeKindForActivity(activity) == u"deleted"_s;
    target.time = activity._dateTime.isValid() ? activity._dateTime.toSecsSinceEpoch() : 0;
    // The link of a deleted file says "not found"; it is in the deleted files (trash bin) now
    target.link = target.deleted && account ? deletedFilesUrl(target.fileId) : internalLinkForActivity(activity);
    // Errors about local items keep their path in the link; only a web address can be opened on the server
    if (target.link.isEmpty() && (activity._link.scheme() == u"http"_s || activity._link.scheme() == u"https"_s)) {
        target.link = activity._link;
    }
    // An app whose id the server did not send (its activities name the files inside it): the folder it is in
    if (target.link.isEmpty() && !target.deleted && activity._type == Activity::ActivityType) {
        target.link = folderUrlShowing(target.remotePath);
    }
    return target;
}

QUrl ActivityListModel::fileDetailsUrl(QUrl internalLink)
{
    // The server's /f/<id> redirect passes these on to the files app: open the details sidebar, not the viewer
    internalLink.setQuery(QUrlQuery{{u"opendetails"_s, u"true"_s}, {u"openfile"_s, u"false"_s}});
    return internalLink;
}

bool ActivityListModel::serverLinksUseIndexPhp() const
{
    // The files app only opens a view when its address matches the server's own links: with "/index.php"
    // exactly when the server has no pretty URLs. Server activities carry such links.
    return std::any_of(_finalList.cbegin(), _finalList.cend(), [](const Activity &activity) {
        return activity._type == Activity::ActivityType && activity._link.path().contains(u"/index.php/apps/"_s);
    });
}

QUrl ActivityListModel::deletedFilesUrl(const qint64 fileId) const
{
    if (!_accountState || !_accountState->account()) {
        return {};
    }
    // Deleted files keep their file id, so the files app selects the file in the deleted files view
    auto path = serverLinksUseIndexPhp() ? u"/index.php/apps/files/trashbin"_s : u"/apps/files/trashbin"_s;
    if (fileId > 0) {
        path += u'/' + QString::number(fileId);
    }
    return Utility::concatUrlPath(_accountState->account()->url(), path, QUrlQuery{{u"dir"_s, u"/"_s}});
}

QUrl ActivityListModel::folderUrlShowing(const QString &remotePath) const
{
    if (!_accountState || !_accountState->account() || remotePath.isEmpty()) {
        return {};
    }
    const auto fileInfo = QFileInfo(remotePath);
    auto folder = fileInfo.path();
    if (folder.isEmpty() || folder == u"."_s) {
        folder = u"/"_s;
    }
    const auto path = serverLinksUseIndexPhp() ? u"/index.php/apps/files/files"_s : u"/apps/files/files"_s;
    return Utility::concatUrlPath(_accountState->account()->url(), path, QUrlQuery{{u"dir"_s, folder}, {u"scrollto"_s, fileInfo.fileName()}});
}

QString ActivityListModel::activitySummaryText(const Activity &activity) const
{
    switch (activity._type) {
    case Activity::SyncFileItemType:
        if (categoryForActivity(activity) == u"issue"_s) {
            return activity._subject;
        }
        break;
    case Activity::SyncResultType:
    case Activity::NotificationType:
    case Activity::OpenSettingsNotificationType:
        return activity._message;
    case Activity::DummyFetchingActivityType:
    case Activity::DummyMoreActivitiesAvailableType:
        return QString();
    case Activity::ActivityType:
        break;
    }

    const auto kind = changeKindForActivity(activity);
    const auto isOwn = activity._type == Activity::SyncFileItemType || activity._isCurrentUserFileActivity;
    const auto actor = isOwn ? QString() : richParameter(activity, u"user"_s).name;
    // "by you" for own changes, "by <name>" when the server names someone else, nothing when unknown
    const auto pick = [&](const QString &own, const QString &other, const QString &unknown) {
        return isOwn ? own : (actor.isEmpty() ? unknown : other);
    };

    if (kind == u"created"_s) {
        //: %1 is the display name of the person who created the file, e.g. "Jana Novak"
        return pick(tr("Created by you"), tr("Created by %1").arg(actor), tr("Created"));
    }
    if (kind == u"edited"_s) {
        //: %1 is the display name of the person who edited the file, e.g. "Jana Novak"
        return pick(tr("Edited by you"), tr("Edited by %1").arg(actor), tr("Edited"));
    }
    if (kind == u"deleted"_s) {
        //: %1 is the display name of the person who deleted the file, e.g. "Jana Novak"
        return pick(tr("Deleted by you"), tr("Deleted by %1").arg(actor), tr("Deleted"));
    }
    if (kind == u"restored"_s) {
        //: %1 is the display name of the person who restored the file, e.g. "Jana Novak"
        return pick(tr("Restored by you"), tr("Restored by %1").arg(actor), tr("Restored"));
    }
    if (kind == u"moved"_s) {
        const auto folder = parentFolderForActivity(activity);
        const auto target = folder.isEmpty() ? tr("the top folder") : folder;
        //: %1 is the folder the file was moved to, e.g. "Photos/2026"
        const auto movedTo = tr("Moved to %1").arg(target);
        //: %1 is the folder the file was moved to, e.g. "Photos/2026"; %2 is the person's display name
        return pick(movedTo, tr("Moved to %1 by %2").arg(target, actor), movedTo);
    }
    if (kind == u"renamed"_s) {
        const auto oldName = QFileInfo(richParameter(activity, u"oldfile"_s).path).fileName();
        if (!oldName.isEmpty()) {
            //: %1 is the previous file name, e.g. "draft.docx"
            const auto renamedFrom = tr("Renamed from %1").arg(oldName);
            //: %1 is the previous file name, e.g. "draft.docx"; %2 is the person's display name
            return pick(renamedFrom, tr("Renamed from %1 by %2").arg(oldName, actor), renamedFrom);
        }
        //: %1 is the display name of the person who renamed the file, e.g. "Jana Novak"
        return pick(tr("Renamed by you"), tr("Renamed by %1").arg(actor), tr("Renamed"));
    }
    if (kind == u"favorite"_s) {
        return tr("Favorites changed");
    }

    // Shares, comments, tags and other apps: the server's sentence says it best
    return activity._subjectDisplay.isEmpty() ? activity._subject : activity._subjectDisplay;
}

QUrl ActivityListModel::internalLinkForActivity(const Activity &activity) const
{
    if (!_accountState || !_accountState->account() || activity._objectType != u"files"_s || activity._objectId <= 0) {
        return {};
    }
    return _accountState->account()->internalLinkUrl(QByteArray::number(activity._objectId));
}

bool ActivityListModel::validActivityIndex(const int activityIndex) const
{
    if (activityIndex < 0 || activityIndex >= _finalList.size()) {
        qCWarning(lcActivity) << "Invalid activity index" << activityIndex << "/ list size:" << _finalList.size();
        return false;
    }
    return true;
}

void ActivityListModel::openActivityFile(const int activityIndex, const int objectIndex)
{
    // Local files only, never the web page of the file by surprise; deleted files are shown in the server's deleted files
    const auto target = fileTarget(activityIndex, objectIndex);
    if (!target.localPath.isEmpty()) {
        QDesktopServices::openUrl(QUrl::fromLocalFile(target.localPath));
    } else if (target.deleted && !target.link.isEmpty()) {
        openActivityInBrowser(activityIndex, objectIndex);
    }
}

QVariantList ActivityListModel::openWithApps(const int activityIndex, const int objectIndex) const
{
    return appsForOpeningFile(fileTarget(activityIndex, objectIndex).localPath);
}

void ActivityListModel::openActivityFileWith(const int activityIndex, const int objectIndex, const QString &appPath)
{
    if (const auto target = fileTarget(activityIndex, objectIndex); !target.localPath.isEmpty()) {
        openFileWithApp(target.localPath, appPath);
    }
}

void ActivityListModel::showActivityInFileManager(const int activityIndex, const int objectIndex)
{
    const auto target = fileTarget(activityIndex, objectIndex);
    if (target.localPath.isEmpty()) {
        return;
    }
    if (target.fileId <= 0) {
        showInFileManager(target.localPath);
        return;
    }
    // The file may have been moved or renamed since this activity; it keeps its id on the server. If it is not
    // there any more, the Finder shows the nearest folder that still exists.
    const QPointer<ActivityListModel> self = this;
    lookUpFile(target.fileId, target.remotePath, target.time, true, [self, target](const FileLookup &lookup) {
        if (!self) {
            return;
        }
        if (lookup.location == FileLocation::Live && lookup.currentPath != QDir::cleanPath(target.remotePath)) {
            if (const auto currentLocalPath = self->localPathForRemotePath(lookup.currentPath); !currentLocalPath.isEmpty()) {
                showInFileManager(currentLocalPath);
                return;
            }
        }
        showInFileManager(target.localPath);
    });
}

void ActivityListModel::shareActivityFile(const int activityIndex, const int objectIndex)
{
    const auto target = fileTarget(activityIndex, objectIndex);
    if (target.localPath.isEmpty()) {
        return;
    }
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (isFileProviderAccount()) {
        Systray::instance()->slotShowFileProviderUnifiedSharingDialog(QString::number(target.fileId),
                                                                      target.localPath,
                                                                      target.remotePath,
                                                                      _accountState->account()->fileProviderDomainIdentifier());
        return;
    }
#endif
    Systray::instance()->createShareDialog(target.localPath);
}

void ActivityListModel::copyActivityLink(const int activityIndex, const int objectIndex)
{
    if (const auto target = fileTarget(activityIndex, objectIndex); !target.link.isEmpty()) {
        QGuiApplication::clipboard()->setText(target.link.toString(QUrl::FullyEncoded));
    }
}

void ActivityListModel::openActivityInBrowser(const int activityIndex, const int objectIndex)
{
    const auto target = fileTarget(activityIndex, objectIndex);
    if (!target.link.isValid() || target.link.isEmpty()) {
        return;
    }
    // The file may have been moved, deleted or restored since this activity; its own link then says "not found".
    // File Provider paths are not checked for existence (that blocks), so the server is asked by the file's id.
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    if (target.fileId > 0 && account) {
        openLinkOrDeletedFile(target.fileId, target.remotePath, target.time, account->internalLinkUrl(QByteArray::number(target.fileId)));
        return;
    }
    Utility::openBrowser(target.link);
}

qint64 ActivityListModel::deletedItemForFile(const qint64 fileId, const QString &remotePath, const QVector<TrashEntry> &trash)
{
    const auto it = std::find_if(trash.cbegin(), trash.cend(), [fileId](const TrashEntry &entry) {
        return entry.fileId == fileId;
    });
    if (it != trash.cend()) {
        return fileId;
    }

    // Not deleted on its own: maybe a folder above it was. The most recent deletion wins.
    const auto path = QDir::cleanPath(u'/' + remotePath);
    const TrashEntry *best = nullptr;
    for (const auto &entry : trash) {
        const auto folder = QDir::cleanPath(u'/' + entry.originalLocation);
        if (entry.fileId > 0 && folder != u"/"_s && path.startsWith(folder + u'/') && (!best || entry.deletionTime > best->deletionTime)) {
            best = &entry;
        }
    }
    return best ? best->fileId : 0;
}

namespace
{
// Each step of finding a file on the server; the user waits for the result of a click
constexpr qint64 lookupTimeoutMs = 10 * 1000;
}

QVector<ActivityListModel::TrashEntry>
ActivityListModel::renamedTrashItemsPossiblyHolding(const QString &remotePath, const qint64 notBefore, const QVector<TrashEntry> &trash)
{
    const auto path = QDir::cleanPath(u'/' + remotePath);
    QVector<TrashEntry> candidates;
    for (const auto &entry : trash) {
        const auto location = QDir::cleanPath(u'/' + entry.originalLocation);
        const auto folder = QFileInfo(location).path();
        if (entry.fileId <= 0 || entry.name.isEmpty() || entry.deletionTime < notBefore || location == path) {
            continue;
        }
        // The item must be below a folder in the same place as the deleted one, not directly in that place
        const auto prefix = folder == u"/"_s ? folder : folder + u'/';
        if (path.startsWith(prefix) && path.mid(prefix.size()).contains(u'/')) {
            candidates.append(entry);
        }
    }
    // Most likely first: the same name before the Mac's addition, then the newest
    const auto topName = [&path](const QString &prefix) {
        return path.mid(prefix.size()).section(u'/', 0, 0);
    };
    const auto sameStem = [&](const TrashEntry &entry) {
        const auto location = QDir::cleanPath(u'/' + entry.originalLocation);
        const auto folder = QFileInfo(location).path();
        const auto original = topName(folder == u"/"_s ? folder : folder + u'/');
        return QFileInfo(location).fileName().startsWith(QFileInfo(original).completeBaseName() + u' ');
    };
    std::stable_sort(candidates.begin(), candidates.end(), [&](const TrashEntry &left, const TrashEntry &right) {
        const auto leftStem = sameStem(left);
        const auto rightStem = sameStem(right);
        return leftStem != rightStem ? leftStem : left.deletionTime > right.deletionTime;
    });
    return candidates;
}

QHash<qint64, QString> ActivityListModel::pathsByFileId(const QByteArray &xml, const QString &davPath)
{
    QHash<QString, ExtraFolderInfo> infos;
    LsColXMLParser parser;
    const auto expectedPath = QDir::cleanPath(davPath);
    if (!parser.parse(xml, &infos, expectedPath)) {
        return {};
    }
    QHash<qint64, QString> paths;
    for (auto it = infos.constBegin(); it != infos.constEnd(); ++it) {
        const auto fileId = it.value().fileId.toLongLong();
        if (fileId <= 0) {
            continue;
        }
        auto path = QDir::cleanPath(u'/' + it.key().mid(expectedPath.size()));
        paths.insert(fileId, path);
    }
    return paths;
}

void ActivityListModel::lookUpFile(const qint64 fileId,
                                   const QString &remotePath,
                                   const qint64 notBefore,
                                   const bool onlyLive,
                                   const std::function<void(const FileLookup &)> &done)
{
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    if (!account || fileId <= 0) {
        done({});
        return;
    }

    // Files keep their id when they are moved or renamed, so the server finds them wherever they are now
    const auto user = account->davUser();
    const auto request = QStringLiteral(R"(<?xml version="1.0" encoding="UTF-8"?>
<d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
<d:basicsearch><d:select><d:prop><oc:fileid/></d:prop></d:select>
<d:from><d:scope><d:href>/files/%1</d:href><d:depth>infinity</d:depth></d:scope></d:from>
<d:where><d:eq><d:prop><oc:fileid/></d:prop><d:literal>%2</d:literal></d:eq></d:where>
</d:basicsearch></d:searchrequest>)")
                             .arg(user.toHtmlEscaped(), QString::number(fileId));
    auto body = new QBuffer;
    body->setData(request.toUtf8());
    QNetworkRequest networkRequest;
    networkRequest.setHeader(QNetworkRequest::ContentTypeHeader, u"text/xml; charset=utf-8"_s);
    auto job = new SimpleNetworkJob(account);
    body->setParent(job);
    // A click waits for this; without an answer soon the file is shown where the activity says
    job->setTimeout(lookupTimeoutMs);
    const auto davPath = QDir::cleanPath(account->url().path() + u"/remote.php/dav/files/"_s + user);
    const QPointer<ActivityListModel> self = this;
    connect(job, &SimpleNetworkJob::finishedSignal, this, [self, fileId, remotePath, notBefore, onlyLive, done, davPath](QNetworkReply *reply) {
        if (!self) {
            return;
        }
        const auto status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        if (reply->error() != QNetworkReply::NoError || status != 207) {
            qCWarning(lcActivity) << "Could not ask the server where file" << fileId << "is now:" << status << reply->errorString();
            done({});
            return;
        }
        const auto paths = pathsByFileId(reply->readAll(), davPath);
        if (const auto it = paths.constFind(fileId); it != paths.constEnd()) {
            qCInfo(lcActivity) << "File" << fileId << "is at" << it.value() << "on the server, the activity says" << remotePath;
            done({FileLocation::Live, it.value(), 0, 0});
            return;
        }
        if (onlyLive) {
            done({FileLocation::Gone, {}, 0, 0});
            return;
        }
        self->lookUpDeletedFile(fileId, remotePath, notBefore, done);
    });
    job->startRequest(QByteArrayLiteral("SEARCH"), Utility::concatUrlPath(account->url(), u"/remote.php/dav/"_s), networkRequest, body);
}

void ActivityListModel::lookUpDeletedFile(const qint64 fileId,
                                          const QString &remotePath,
                                          const qint64 notBefore,
                                          const std::function<void(const FileLookup &)> &done)
{
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    if (!account) {
        done({});
        return;
    }

    // Deleted files keep their file id in the trash bin; files inside a deleted folder are found by the folder's original location
    const auto trashPath = u"/remote.php/dav/trashbin/"_s + account->davUser() + u"/trash"_s;
    auto job = new LsColJob(account, trashPath);
    job->setTimeout(lookupTimeoutMs);
    job->setProperties({QByteArrayLiteral("http://owncloud.org/ns:fileid"),
                        QByteArrayLiteral("http://nextcloud.org/ns:trashbin-original-location"),
                        QByteArrayLiteral("http://nextcloud.org/ns:trashbin-deletion-time")});
    const auto trash = std::make_shared<QVector<TrashEntry>>();
    connect(job, &LsColJob::directoryListingIterated, this, [trash](const QString &href, const QMap<QString, QString> &properties) {
        trash->append({properties.value(u"fileid"_s).toLongLong(),
                       properties.value(u"trashbin-original-location"_s),
                       properties.value(u"trashbin-deletion-time"_s).toLongLong(),
                       QDir::cleanPath(href).section(u'/', -1)});
    });
    const QPointer<ActivityListModel> self = this;
    connect(job, &LsColJob::finishedWithoutError, this, [self, trash, fileId, remotePath, notBefore, done] {
        if (!self) {
            return;
        }
        if (const auto deletedId = deletedItemForFile(fileId, remotePath, *trash); deletedId > 0) {
            qCInfo(lcActivity) << "File" << fileId << remotePath << "is in the deleted files as" << deletedId << "among" << trash->size() << "entries";
            done({FileLocation::Deleted, {}, deletedId, 0});
            return;
        }
        self->lookUpInRenamedTrashItems(fileId, remotePath, renamedTrashItemsPossiblyHolding(remotePath, notBefore, *trash), done);
    });
    connect(job, &LsColJob::finishedWithError, this, [done](QNetworkReply *reply) {
        qCWarning(lcActivity) << "Could not look in the deleted files:" << (reply ? reply->errorString() : QString());
        done({});
    });
    job->start();
}

void ActivityListModel::lookUpInRenamedTrashItems(const qint64 fileId,
                                                  const QString &remotePath,
                                                  QVector<TrashEntry> candidates,
                                                  const std::function<void(const FileLookup &)> &done)
{
    // Each look lists a whole deleted folder; a few are enough for the likely ones
    constexpr auto maxCandidates = 3;
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    if (!account || candidates.isEmpty()) {
        lookUpNearestFolder(remotePath, done);
        return;
    }
    if (candidates.size() > maxCandidates) {
        candidates.resize(maxCandidates);
    }
    const auto candidate = candidates.takeFirst();
    const auto trashPath = u"/remote.php/dav/trashbin/"_s + account->davUser() + u"/trash/"_s + candidate.name;
    QNetworkRequest request;
    request.setRawHeader("Depth", "infinity");
    request.setHeader(QNetworkRequest::ContentTypeHeader, u"text/xml; charset=utf-8"_s);
    auto body = new QBuffer;
    body->setData(QByteArrayLiteral(
        R"(<?xml version="1.0" encoding="UTF-8"?><d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop><oc:fileid/></d:prop></d:propfind>)"));
    auto job = new SimpleNetworkJob(account);
    body->setParent(job);
    job->setTimeout(lookupTimeoutMs);
    const auto davPath = QDir::cleanPath(account->url().path() + trashPath);
    const QPointer<ActivityListModel> self = this;
    connect(job, &SimpleNetworkJob::finishedSignal, this, [self, fileId, remotePath, candidates, candidate, davPath, done](QNetworkReply *reply) {
        if (!self) {
            return;
        }
        if (reply->error() == QNetworkReply::NoError && pathsByFileId(reply->readAll(), davPath).contains(fileId)) {
            qCInfo(lcActivity) << "File" << fileId << remotePath << "is in the deleted folder" << candidate.originalLocation
                               << "which was renamed when deleted";
            done({FileLocation::Deleted, {}, candidate.fileId, 0});
            return;
        }
        self->lookUpInRenamedTrashItems(fileId, remotePath, candidates, done);
    });
    job->startRequest(QByteArrayLiteral("PROPFIND"), Utility::concatUrlPath(account->url(), trashPath), request, body);
}

void ActivityListModel::lookUpNearestFolder(const QString &remotePath, const std::function<void(const FileLookup &)> &done)
{
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    const auto parent = QFileInfo(QDir::cleanPath(u'/' + remotePath)).path();
    if (!account || remotePath.isEmpty() || remotePath == u"/"_s) {
        done({FileLocation::Gone, {}, 0, 0});
        return;
    }
    auto job = new PropfindJob(account, parent, this);
    job->setTimeout(lookupTimeoutMs);
    job->setProperties({QByteArrayLiteral("http://owncloud.org/ns:fileid")});
    const QPointer<ActivityListModel> self = this;
    connect(job, &PropfindJob::result, this, [parent, done](const QVariantMap &values) {
        qCInfo(lcActivity) << "The file was deleted for good, its nearest folder is" << parent;
        done({FileLocation::Gone, parent, 0, values.value(u"fileid"_s).toLongLong()});
    });
    connect(job, &PropfindJob::finishedWithError, this, [self, parent, done](QNetworkReply *reply) {
        if (!self) {
            return;
        }
        const auto status = reply ? reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() : 0;
        if (status == 404 && parent != u"/"_s) {
            self->lookUpNearestFolder(parent, done);
            return;
        }
        done({FileLocation::Gone, {}, 0, 0});
    });
    job->start();
}

void ActivityListModel::openLinkOrDeletedFile(const qint64 fileId, const QString &remotePath, const qint64 notBefore, const QUrl &link)
{
    const auto account = _accountState ? _accountState->account() : AccountPtr{};
    const QPointer<ActivityListModel> self = this;
    lookUpFile(fileId, remotePath, notBefore, false, [self, link, account](const FileLookup &lookup) {
        if (!self) {
            return;
        }
        switch (lookup.location) {
        case FileLocation::Deleted:
            Utility::openBrowser(self->deletedFilesUrl(lookup.deletedId));
            return;
        case FileLocation::Gone:
            // Its own link says "not found"; the folder it was in is more useful
            if (lookup.nearestFolderId > 0 && account) {
                Utility::openBrowser(account->internalLinkUrl(QByteArray::number(lookup.nearestFolderId)));
                return;
            }
            break;
        case FileLocation::Live:
        case FileLocation::Unknown:
            break;
        }
        Utility::openBrowser(link);
    });
}

void ActivityListModel::showActivityFileHistory(const int activityIndex, const int objectIndex)
{
    const auto target = fileTarget(activityIndex, objectIndex);
    if (!target.localPath.isEmpty() && FolderMan::instance()->folderForPath(target.localPath)) {
        Systray::instance()->createFileActivityDialog(target.localPath);
        return;
    }
    // File Provider items have no local activity dialog; the web details sidebar has the Activity and Versions tabs
    if (target.deleted || target.fileId <= 0) {
        openActivityInBrowser(activityIndex, objectIndex);
        return;
    }
    if (target.link.isValid() && !target.link.isEmpty()) {
        // Deleted since this activity: the deleted files view; otherwise the details sidebar
        openLinkOrDeletedFile(target.fileId, target.remotePath, target.time, fileDetailsUrl(target.link));
    }
}

void ActivityListModel::copyActivityLocalPath(const int activityIndex, const int objectIndex)
{
    if (const auto target = fileTarget(activityIndex, objectIndex); !target.localPath.isEmpty()) {
        QGuiApplication::clipboard()->setText(QDir::toNativeSeparators(target.localPath));
    }
}

void ActivityListModel::copyActivityText(const int activityIndex)
{
    if (!validActivityIndex(activityIndex)) {
        return;
    }
    const auto &activity = _finalList.at(activityIndex);
    const auto subject = activity._subjectDisplay.isEmpty() ? activity._subject : activity._subjectDisplay;
    QStringList parts;
    if (!subject.isEmpty()) {
        parts << subject;
    }
    if (!activity._message.isEmpty()) {
        parts << activity._message;
    }
    QGuiApplication::clipboard()->setText(parts.join(QLatin1Char('\n')));
}

void ActivityListModel::deleteMessage(const int activityIndex)
{
    if (!validActivityIndex(activityIndex)) {
        return;
    }
    const auto &activity = _finalList.at(activityIndex);
    if (activity._type != Activity::NotificationType || activity._id <= 0 || !_accountState) {
        return;
    }
    slotTriggerDismiss(activityIndex);
}

void ActivityListModel::deleteAllMessages()
{
    if (!_accountState || !_accountState->account()) {
        return;
    }
    // The notifications app deletes all of the user's notifications with one request.
    // Row -1 tells the request handler to drop every server notification on success.
    Q_EMIT sendNotificationRequest(_accountState->account()->displayName(),
                                   Utility::concatUrlPath(_accountState->account()->url(), "ocs/v2.php/apps/notifications/api/v2/notifications").toString(),
                                   QByteArrayLiteral("DELETE"),
                                   -1);
}

QString ActivityListModel::activityFileDownloadState(const int activityIndex, const int objectIndex) const
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (!isFileProviderAccount()) {
        return QString();
    }
    // Asking the system for the state would hit the same blocking lookup as an existence check
    return fileTarget(activityIndex, objectIndex).localPath.isEmpty() ? QString() : u"unknown"_s;
#else
    Q_UNUSED(activityIndex)
    Q_UNUSED(objectIndex)
    return QString();
#endif
}

QVariantMap ActivityListModel::activityFileInfo(const int activityIndex, const int objectIndex) const
{
    const auto target = fileTarget(activityIndex, objectIndex);
    return {
        {u"hasLocalFile"_s, !target.localPath.isEmpty()},
        {u"hasLink"_s, !target.link.isEmpty()},
        {u"isDeleted"_s, target.deleted},
        {u"downloadState"_s, activityFileDownloadState(activityIndex, objectIndex)},
    };
}

void ActivityListModel::downloadActivityFile(const int activityIndex, const int objectIndex)
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (const auto target = fileTarget(activityIndex, objectIndex); !target.localPath.isEmpty() && isFileProviderAccount()) {
        Mac::FileProviderUtils::startDownloadingItem(target.localPath);
    }
#else
    Q_UNUSED(activityIndex)
    Q_UNUSED(objectIndex)
#endif
}

void ActivityListModel::removeActivityFileDownload(const int activityIndex, const int objectIndex)
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (const auto target = fileTarget(activityIndex, objectIndex); !target.localPath.isEmpty() && isFileProviderAccount()) {
        Mac::FileProviderUtils::evictItem(target.localPath);
    }
#else
    Q_UNUSED(activityIndex)
    Q_UNUSED(objectIndex)
#endif
}
}
