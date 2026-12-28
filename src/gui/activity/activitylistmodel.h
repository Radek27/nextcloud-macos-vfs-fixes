/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2016 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef ACTIVITYLISTMODEL_H
#define ACTIVITYLISTMODEL_H

#include <QtCore>

#include "activitydata.h"

#include <functional>

class QJsonDocument;

namespace ActivityListModelTestUtils {
class TestingALM;
}

namespace OCC {

Q_DECLARE_LOGGING_CATEGORY(lcActivity)

class AccountState;
class ConflictDialog;
class InvalidFilenameDialog;
class CaseClashFilenameDialog;

/**
 * @brief The ActivityListModel
 * @ingroup gui
 *
 * Simple list model to provide the list view with data.
 */

class ActivityListModel : public QAbstractListModel
{
    Q_OBJECT
    Q_PROPERTY(quint32 maxActionButtons READ maxActionButtons CONSTANT)
    Q_PROPERTY(AccountState *accountState READ accountState WRITE setAccountState NOTIFY accountStateChanged)
    Q_PROPERTY(bool hasSyncConflicts READ hasSyncConflicts NOTIFY hasSyncConflictsChanged)
    Q_PROPERTY(OCC::ActivityList allConflicts READ allConflicts NOTIFY allConflictsChanged)
    Q_PROPERTY(QDateTime lastReadTime READ lastReadTime NOTIFY lastReadTimeChanged)
    // Paging of server activity, for the footer of the activity window
    Q_PROPERTY(bool loadingActivities READ loadingActivities NOTIFY pagingStateChanged)
    Q_PROPERTY(bool olderActivitiesAvailable READ olderActivitiesAvailable NOTIFY pagingStateChanged)
    Q_PROPERTY(bool activityLoadFailed READ activityLoadFailed NOTIFY pagingStateChanged)
    Q_PROPERTY(bool allActivitiesLoaded READ allActivitiesLoaded NOTIFY pagingStateChanged)
    Q_PROPERTY(QDateTime oldestLoadedActivityTime READ oldestLoadedActivityTime NOTIFY pagingStateChanged)

public:
    enum DataRole {
        IconRole = Qt::UserRole + 1,
        AccountRole,
        ObjectTypeRole,
        ObjectIdRole,
        ObjectNameRole,
        ActionsLinksRole,
        ActionsLinksContextMenuRole,
        ActionsLinksForActionButtonsRole,
        ActionTextRole,
        ActionTextColorRole,
        ActionRole,
        MessageRole,
        DisplayPathRole,
        PathRole,
        OpenablePathRole,
        DisplayLocationRole, // Provides the display path to a file's parent folder, relative to Nextcloud root
        LinkRole,
        PointInTimeRole,
        AccountConnectedRole,
        DisplayActions,
        ShowFileDetailsRole,
        ShareableRole,
        DismissableRole,
        IsCurrentUserFileActivityRole,
        ThumbnailRole,
        TalkNotificationConversationTokenRole,
        TalkNotificationMessageIdRole,
        TalkNotificationMessageSentRole,
        TalkNotificationUserAvatarRole,
        ActivityIndexRole,
        ActivityRole,
        ActivityIntegrationRole,
        FileNameRole, // Base name of the file the activity is about, empty if it is not about one file
        ActivitySummaryRole, // Short description of what happened, e.g. "Edited by you" or "Moved to Photos"
        RelativeTimeRole, // e.g. "2 hours ago", a date for activities older than 30 days
        TimeSectionRole, // "attention", "today", "yesterday", "week", "month", "older:<yyyy-MM>" (one per month) or "older"
        CategoryRole, // "file", "share", "message", "issue" or "other"
        NeedsAttentionRole,
        IsDeletableMessageRole, // Server notification that can be deleted on the server
        IsUnreadRole,
        FileIdRole, // Numeric server file id, 0 if unknown
        IsFileProviderItemRole,
        ParentFolderRole, // Folder of the file for display, empty when the summary already names it
        ChangeKindRole, // See changeKindForActivity()
        ObjectCountRole, // Number of files a server activity covers (1 for single-file activities)
        FullSubjectRole, // The complete server sentence, e.g. for a tooltip
        ObjectsRole, // For activities about several files: list of {objectIndex, fileName, folder, fileId}
        ExactTimeRole, // Date and time in the user's locale, e.g. for a tooltip next to the relative time
    };
    Q_ENUM(DataRole)

    enum class ErrorType {
        SyncError,
        NetworkError,
    };
    Q_ENUM(ErrorType)

    explicit ActivityListModel(QObject *parent = nullptr);
    explicit ActivityListModel(AccountState *accountState, QObject *parent = nullptr);

    [[nodiscard]] QVariant data(const QModelIndex &index, int role) const override;
    [[nodiscard]] int rowCount(const QModelIndex &parent = QModelIndex()) const override;

    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    [[nodiscard]] bool canFetchMore(const QModelIndex &) const override;

    [[nodiscard]] const ActivityList& activityList() const { return _finalList; }
    [[nodiscard]] const ActivityList& errorsList() const { return _notificationErrorsLists; }
    [[nodiscard]] QVariantList recentActivityPreviewData(int limit = 5) const;
    [[nodiscard]] QVariantList notificationPreviewData() const;

    [[nodiscard]] AccountState *accountState() const;

    [[nodiscard]] int currentItem() const;

    /// A request for server activity is running (a page of older ones or a check for new ones)
    [[nodiscard]] bool loadingActivities() const;
    /// The list stopped at its limit; loadOlderActivities() continues with the next page
    [[nodiscard]] bool olderActivitiesAvailable() const;
    /// The last request failed; loadOlderActivities() tries again
    [[nodiscard]] bool activityLoadFailed() const;
    /// The server has no activity older than the oldest one listed
    [[nodiscard]] bool allActivitiesLoaded() const;
    [[nodiscard]] QDateTime oldestLoadedActivityTime() const;

    static constexpr quint32 maxActionButtons()
    {
        return MaxActionButtons;
    }

    [[nodiscard]] QString replyMessageSent(const Activity &activity) const;

    [[nodiscard]] bool hasSyncConflicts() const;

    [[nodiscard]] OCC::ActivityList allConflicts() const;

    [[nodiscard]] QDateTime lastReadTime() const;

    /// Classification helpers shared with SortedActivityListModel
    [[nodiscard]] static QString categoryForActivity(const Activity &activity);
    [[nodiscard]] static bool activityNeedsAttention(const Activity &activity);
    [[nodiscard]] static QString timeSectionForDateTime(const QDateTime &dateTime, const QDateTime &now = QDateTime::currentDateTime());
    [[nodiscard]] static QString relativeTimeText(const QDateTime &dateTime, const QDateTime &now = QDateTime::currentDateTime());
    /// Kind of change without the actor: "created", "edited", "moved", "renamed", "deleted", "restored",
    /// "shared", "commented", "favorite", "tagged", "uploaded", "downloaded" or empty when unknown
    [[nodiscard]] static QString changeKindForActivity(const Activity &activity);
    /// Remote folder the activity's file is in (for moves: the target folder), without leading slash
    [[nodiscard]] static QString parentFolderForActivity(const Activity &activity);

    // Per-row actions for the activity window. activityIndex is the row in this model; objectIndex picks one
    // file of an activity that covers several files (see ObjectsRole), -1 means the activity itself.
    Q_INVOKABLE void openActivityFile(int activityIndex, int objectIndex = -1);
    /// Apps that can open the local file, for the "Open With" menu; empty when the file is not on this computer
    Q_INVOKABLE QVariantList openWithApps(int activityIndex, int objectIndex = -1) const;
    /// Opens the local file with the app at appPath; with an empty appPath the user chooses the app
    Q_INVOKABLE void openActivityFileWith(int activityIndex, int objectIndex, const QString &appPath);
    Q_INVOKABLE void showActivityInFileManager(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void shareActivityFile(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void copyActivityLink(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void openActivityInBrowser(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void showActivityFileHistory(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void copyActivityLocalPath(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void copyActivityText(int activityIndex);
    Q_INVOKABLE void deleteMessage(int activityIndex);
    Q_INVOKABLE void deleteAllMessages();
    Q_INVOKABLE void markAllRead();
    /// The list stops after _maxActivities (or _maxActivitiesDays); this fetches the next _maxActivities, of any age.
    /// Also retries after a failed request.
    Q_INVOKABLE void loadOlderActivities();
    Q_INVOKABLE void openActivityAppInBrowser();
    /// "unknown" for File Provider files that may be downloaded or removed locally, empty otherwise
    Q_INVOKABLE QString activityFileDownloadState(int activityIndex, int objectIndex = -1) const;
    /// What the file menu can offer for a file: {hasLocalFile, hasLink, downloadState}
    Q_INVOKABLE QVariantMap activityFileInfo(int activityIndex, int objectIndex = -1) const;
    Q_INVOKABLE void downloadActivityFile(int activityIndex, int objectIndex = -1);
    Q_INVOKABLE void removeActivityFileDownload(int activityIndex, int objectIndex = -1);

    /// @p internalLink (…/f/123) changed to open the file's details sidebar (activity, versions) in the web UI.
    [[nodiscard]] static QUrl fileDetailsUrl(QUrl internalLink);

    struct TrashEntry {
        qint64 fileId = 0;
        QString originalLocation; ///< e.g. "Photos/_old", relative to the user's root
        qint64 deletionTime = 0;
        QString name; ///< Name in the trash bin, e.g. "_old.d1798388057"
    };
    /// The trash entry to show for the file @p fileId at @p remotePath: the file itself, else the most recently
    /// deleted folder that contained it; 0 if none.
    [[nodiscard]] static qint64 deletedItemForFile(qint64 fileId, const QString &remotePath, const QVector<TrashEntry> &trash);
    /// Deleted items, newest first, that may hold @p remotePath under another name: the Mac renames what it moves to
    /// its trash when the name is taken there ("Latest.app" becomes "Latest 17.14.12.app"). Only items deleted at
    /// @p notBefore (seconds since the epoch) or later, in a folder above @p remotePath.
    [[nodiscard]] static QVector<TrashEntry> renamedTrashItemsPossiblyHolding(const QString &remotePath, qint64 notBefore, const QVector<TrashEntry> &trash);
    /// The paths below @p davPath (each starting with "/", e.g. "/Photos/a.jpg") of the items in the WebDAV reply @p xml, by file id.
    [[nodiscard]] static QHash<qint64, QString> pathsByFileId(const QByteArray &xml, const QString &davPath);

public Q_SLOTS:
    void fetchMore(const QModelIndex &) override;

    void slotRefreshActivity();
    void slotRefreshActivityInitial();
    void slotRemoveAccount();
    void slotTriggerDefaultAction(const int activityIndex);
    void slotTriggerAction(const int activityIndex, const int actionIndex);
    void slotTriggerDismiss(const int activityIndex);

    /**
     * @brief Sends a Talk reply for an activity.
     *
     * Does nothing when no account is set or when @p conversationToken or @p message is empty.
     * @p replyTo is passed to Talk as the reply target; an empty value is passed unchanged.
     */
    Q_INVOKABLE void sendReplyMessage(const int activityIndex, const QString &conversationToken, const QString &message, const QString &replyTo);

    void addNotificationToActivityList(const OCC::Activity &activity);
    void addErrorToActivityList(const OCC::Activity &activity, const OCC::ActivityListModel::ErrorType type);
    void addSyncFileItemToActivityList(const OCC::Activity &activity);
    void removeActivityFromActivityList(int row);
    void removeActivityFromActivityList(const OCC::Activity &activity);
    void removeActivitiesFromActivityList(const OCC::ActivityList &activities);
    void removeAllServerNotifications();

    void removeOutdatedNotifications(const OCC::ActivityList &receivedNotifications);

    void setAccountState(OCC::AccountState *state);
    void setReplyMessageSent(const int activityIndex, const QString &message);
    void setCurrentItem(const int currentItem);

#ifdef BUILD_FILE_PROVIDER_MODULE
    /// Stable activity `_id` for the per-domain insufficient-quota summary entry. Used by
    /// both `OCC::User` (when constructing the entry) and this model (when removing it on
    /// retry). See https://github.com/nextcloud/desktop/issues/9598.
    [[nodiscard]] static qint64 fileProviderQuotaSummaryActivityId(const QString &domainIdentifier);

    /// Stable activity `_id` for a per-item insufficient-quota entry. Identical hashing on
    /// both producer and consumer keeps `removeFileProviderQuotaActivitiesForDomain(...)`
    /// able to find rows it didn't author.
    [[nodiscard]] static qint64 fileProviderQuotaItemActivityId(const QString &domainIdentifier, const QString &relativePath, const QString &fileName);

    /// Remove the per-folder summary entry plus every per-item quota entry that belongs to
    /// the given domain from the activity list. Called when the user clicks "Retry all
    /// uploads" so the UI gives immediate feedback that the click did something.
    void removeFileProviderQuotaActivitiesForDomain(const QString &domainIdentifier);
#endif

Q_SIGNALS:
    void accountStateChanged();
    void hasSyncConflictsChanged();
    void allConflictsChanged();
    void lastReadTimeChanged();
    void recentActivityPreviewDataChanged();
    void notificationPreviewDataChanged();
    void activityListChanged();
    void pagingStateChanged();

    void activityJobStatusCode(int statusCode);
    void sendNotificationRequest(const QString &accountName, const QString &link, const QByteArray &verb, int row);

    void interactiveActivityReceived();

    void showSettingsDialog();

#ifdef BUILD_FILE_PROVIDER_MODULE
    /**
     * @brief Emitted when the user clicks the "Retry all uploads" button on a file provider
     * insufficient-quota summary entry. The argument is the file provider domain identifier;
     * the slot in `OCC::User` calls `signalErrorResolved` + `signalEnumerator` for that domain.
     * See https://github.com/nextcloud/desktop/issues/9598.
     */
    void fileProviderRetryUploadsRequested(const QString &domainIdentifier);
    //! Emitted when the user clicks "Restart" on the entry of a file provider extension that does not respond.
    void fileProviderRestartExtensionRequested(const QString &domainIdentifier);
#endif

protected:
    [[nodiscard]] bool currentlyFetching() const;

protected Q_SLOTS:
    void activitiesReceived(const QJsonDocument &json, int statusCode);
    void setAndRefreshCurrentlyFetching(bool value);
    void setDoneFetching(bool value);
    void setHideOldActivities(bool value);
    void setDisplayActions(bool value);

    virtual void startFetchJob();

private Q_SLOTS:
    void addEntriesToActivityList(const OCC::ActivityList &activityList);
    void accountStateHasChanged();
    void ingestActivities(const QJsonArray &activities);
    void appendMoreActivitiesAvailableEntry();
    void insertOrRemoveDummyFetchingActivity();
    void removeMoreActivitiesAvailableEntries();
    void finishRefreshingNewest();
    void triggerCaseClashAction(OCC::Activity activity);

private:
    static QVariantList convertLinksToMenuEntries(const Activity &activity);
    static QVariantList convertLinksToActionButtons(const Activity &activity);
    static QVariant convertLinkToActionButton(const ActivityLink &activityLink, int actionIndex);

    [[nodiscard]] bool canFetchActivities() const;

    void displaySingleConflictDialog(const Activity &activity);
    void setHasSyncConflicts(bool conflictsFound);
    [[nodiscard]] QVariantList buildRecentActivityPreviewData(int limit) const;
    [[nodiscard]] QVariantList buildNotificationPreviewData() const;
    void refreshPreviewData();

    struct FileTarget {
        QString remotePath;
        qint64 fileId = 0;
        QString localPath; // Empty when the file is not on this computer
        QUrl link; // Link to the file (or activity) on the server; deleted files link to the server's deleted files
        bool deleted = false;
        qint64 time = 0; // Of the activity, in seconds since the epoch
    };

    enum class FileLocation {
        Unknown, // The server could not be asked
        Live, // At currentPath
        Deleted, // In the trash bin, as or inside the item deletedId
        Gone, // Deleted for good; nearestFolderId is the nearest folder above it that still exists, if any
    };
    struct FileLookup {
        FileLocation location = FileLocation::Unknown;
        QString currentPath; // Starting with "/", relative to the user's root
        qint64 deletedId = 0;
        qint64 nearestFolderId = 0;
    };
    /// Asks the server where the file @p fileId, once at @p remotePath, is now. With @p onlyLive, only whether it is
    /// still there and where; a missing file is then Gone without a folder.
    void lookUpFile(qint64 fileId, const QString &remotePath, qint64 notBefore, bool onlyLive, const std::function<void(const FileLookup &)> &done);
    void lookUpDeletedFile(qint64 fileId, const QString &remotePath, qint64 notBefore, const std::function<void(const FileLookup &)> &done);
    void
    lookUpInRenamedTrashItems(qint64 fileId, const QString &remotePath, QVector<TrashEntry> candidates, const std::function<void(const FileLookup &)> &done);
    void lookUpNearestFolder(const QString &remotePath, const std::function<void(const FileLookup &)> &done);

    [[nodiscard]] QString localPathForActivity(const Activity &activity) const;
    [[nodiscard]] QString localPathForRemotePath(const QString &remotePath) const;
    [[nodiscard]] QUrl deletedFilesUrl(qint64 fileId) const;
    /// The files app at the folder holding @p remotePath, for items whose server id is unknown
    [[nodiscard]] QUrl folderUrlShowing(const QString &remotePath) const;
    [[nodiscard]] bool serverLinksUseIndexPhp() const;
    /// Opens @p link if the file @p fileId is still on the server; the deleted files view if it, or a folder above
    /// @p remotePath, is in the trash bin; else the nearest folder that still exists.
    void openLinkOrDeletedFile(qint64 fileId, const QString &remotePath, qint64 notBefore, const QUrl &link);
    [[nodiscard]] FileTarget fileTarget(int activityIndex, int objectIndex) const;
    [[nodiscard]] QString remotePathForActivity(const Activity &activity) const;
    [[nodiscard]] QString activitySummaryText(const Activity &activity) const;
    [[nodiscard]] bool isFileProviderAccount() const;
    [[nodiscard]] QUrl internalLinkForActivity(const Activity &activity) const;
    [[nodiscard]] bool validActivityIndex(int activityIndex) const;
    void loadLastReadTime();

    mutable QString _fileProviderRootPath;
    QDateTime _lastReadTime;

    Activity _notificationIgnoredFiles;
    Activity _dummyFetchingActivities;

    ActivityList _activityLists;
    ActivityList _notificationErrorsLists;
    ActivityList _conflictsList;
    ActivityList _finalList;
    QVariantList _recentActivityPreviewData;
    QVariantList _notificationPreviewData;

    QSet<qint64> _presentedActivities;
    QSet<qint64> _activeNotificationIds;

    bool _displayActions = true;

    // Paging. Server activity ids grow over time and a request returns the ones below `since`, newest first.
    // Pages of older activities continue below _oldestActivityId. A refresh starts again at the newest
    // activity and stops at the first one already listed, so it never moves the paging position.
    qint64 _currentItem = 0; // `since` of the next request
    qint64 _oldestActivityId = 0; // 0 while no server activity was received
    QDateTime _oldestActivityTime;
    static constexpr int _maxActivities = 100;
    static constexpr int _maxActivitiesDays = 30;
    /// A refresh that finds this many new activities in a row stops; the rest come with the next refresh
    static constexpr int _maxRefreshPages = 10;
    int _activitiesInPage = 0; // Received since the list was (re)started or loadOlderActivities()
    bool _refreshingNewest = false;
    int _refreshPages = 0;
    qint64 _refreshOldestId = 0;
    QDateTime _refreshOldestTime;
    bool _refreshPending = false; // Asked for while another request was running
    bool _activityLoadFailed = false;
    bool _allActivitiesLoaded = false;
    bool _showMoreActivitiesAvailableEntry = false;

    QPointer<ConflictDialog> _currentConflictDialog;
    QPointer<InvalidFilenameDialog> _currentInvalidFilenameDialog;
    QPointer<CaseClashFilenameDialog> _currentCaseClashFilenameDialog;

    AccountState *_accountState = nullptr;
    bool _currentlyFetching = false;
    bool _doneFetching = false;
    bool _hideOldActivities = true;

    bool _hasSyncConflicts = false;

    bool _accountStateWasConnected = false;

    QElapsedTimer _durationSinceDisconnection;

    static constexpr quint32 MaxActionButtons = 3;

    friend class ActivityListModelTestUtils::TestingALM;
};
}

#endif // ACTIVITYLISTMODEL_H
