/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "account.h"
#include "accountfwd.h"
#include "accountstate.h"
#include "folderman.h"
#include "syncfiletransfersmodel.h"

#include <theme.h>
#include <folder.h>

#include <QObject>

namespace OCC {

class SyncStatusSummary : public QObject
{
    Q_OBJECT

    Q_PROPERTY(double syncProgress READ syncProgress NOTIFY syncProgressChanged)
    Q_PROPERTY(QUrl syncIcon READ syncIcon NOTIFY syncIconChanged)
    Q_PROPERTY(bool syncing READ syncing NOTIFY syncingChanged)
    Q_PROPERTY(QString syncStatusString READ syncStatusString NOTIFY syncStatusStringChanged)
    Q_PROPERTY(QString syncStatusDetailString READ syncStatusDetailString NOTIFY syncStatusDetailStringChanged)
    Q_PROPERTY(qint64 totalFiles READ totalFiles NOTIFY totalFilesChanged)
    Q_PROPERTY(bool needsSandboxReapproval READ needsSandboxReapproval NOTIFY needsSandboxReapprovalChanged)
    Q_PROPERTY(bool transferActive READ transferActive NOTIFY transferChanged)
    Q_PROPERTY(QString transferTimeLeft READ transferTimeLeft NOTIFY transferChanged)
    Q_PROPERTY(QString transferSummary READ transferSummary NOTIFY transferChanged)
    Q_PROPERTY(QString transferFailed READ transferFailed NOTIFY transferChanged)
    Q_PROPERTY(QAbstractListModel *fileTransfers READ fileTransfers CONSTANT)

public:
    /// What the macOS File Provider uploads or downloads right now (the menu-bar popup's sync row).
    struct Transfer {
        bool active = false;
        QString title; ///< "Uploading 13 files"
        QString timeLeft; ///< "7 seconds left", "Finishing…", or empty
        QString detail; ///< "↑ 27 of 40 files (197 MB/s)"
        QString summary; ///< "12 waiting · 709 MB on this Mac", or empty
        QString failed; ///< "1 failed", or empty
        double fraction = -1.0; ///< 0 to 1, or -1 when unknown
    };

    explicit SyncStatusSummary(QObject *parent = nullptr);

    [[nodiscard]] double syncProgress() const;
    [[nodiscard]] QUrl syncIcon() const;
    [[nodiscard]] bool syncing() const;
    [[nodiscard]] QString syncStatusString() const;
    [[nodiscard]] QString syncStatusDetailString() const;
    [[nodiscard]] qint64 totalFiles() const;
    [[nodiscard]] bool needsSandboxReapproval() const;
    [[nodiscard]] bool transferActive() const;
    [[nodiscard]] QString transferTimeLeft() const;
    [[nodiscard]] QString transferSummary() const;
    [[nodiscard]] QString transferFailed() const;
    /// The files of the account that are uploading or downloading right now (macOS File Provider only).
    [[nodiscard]] SyncFileTransfersModel *fileTransfers() const;

    /**
     * @brief Shows @p transfer instead of the sync state while it is active, and goes back to the sync state after it.
     *
     * Sync state reports that arrive during a transfer do not replace it.
     */
    void setTransfer(const Transfer &transfer);

    /**
     * @brief Loads the sync status for an account.
     *
     * Does nothing when @p accountState is null.
     */
    void loadForAccount(const OCC::AccountStatePtr &accountState);

Q_SIGNALS:
    void syncProgressChanged();
    void syncIconChanged();
    void syncingChanged();
    void syncStatusStringChanged();
    void syncStatusDetailStringChanged();
    void totalFilesChanged();
    void needsSandboxReapprovalChanged();
    void transferChanged();

public Q_SLOTS:
    void load();

private:
    void connectToFoldersProgress(const Folder::Map &map);

    void onFolderListChanged(const OCC::Folder::Map &folderMap);
    void onFolderProgressInfo(const ProgressInfo &progress);
    void onFolderSyncStateChanged(const Folder *folder);
    void onIsConnectedChanged();

#ifdef BUILD_FILE_PROVIDER_MODULE
    void onFileProviderDomainSyncStateChanged(const AccountPtr &account, const SyncResult::Status status);
    /// Follows the File Provider's uploads and downloads of this account (Mac::SyncProgressMonitor).
    void onFileProviderTransferChanged(const QString &domainIdentifier);
    void onFileProviderFileTransfersChanged(const QString &domainIdentifier);
#endif

    void setSyncState(const SyncResult::Status state);
    void showTransfer();
    void setSyncStateForFolder(const Folder *folder);
    void markFolderAsError(const Folder *folder);
    void markFolderAsSuccess(const Folder *folder);
    [[nodiscard]] bool folderErrors() const;
    bool folderError(const Folder *folder) const;
    void clearFolderErrors();
    void setSyncStateToConnectedState();
    bool reloadNeeded(AccountState *accountState) const;
    void initSyncState();

    void setSyncProgress(double value);
    void setSyncing(bool value);
    void setSyncStatusString(const QString &value);
    void setSyncStatusDetailString(const QString &value);
    void setSyncIcon(const QUrl &value);
    void setAccountState(AccountStatePtr accountState);
    void setTotalFiles(const qint64 value);
    void setNeedsSandboxReapproval(bool value);
    void updateNeedsSandboxReapproval();

    AccountStatePtr _accountState;
    std::set<QString> _foldersWithErrors;
#ifdef BUILD_FILE_PROVIDER_MODULE
    std::set<QString> _fileProviderDomainsWithErrors;
#endif

    QUrl _syncIcon = Theme::instance()->syncStatusOk();
    double _progress = 1.0;
    bool _isSyncing = false;
    qint64 _totalFiles = 0;
    QString _syncStatusString = tr("All synced!");
    QString _syncStatusDetailString;
    bool _needsSandboxReapproval = false;
    Transfer _transfer;
    SyncFileTransfersModel *_fileTransfers = new SyncFileTransfersModel(this);
};
}
