/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "fileproviderservice.h"

#import <Foundation/Foundation.h>
#import "../../../shell_integration/MacOSX/NextcloudFileProviderKit/Sources/NextcloudFileProviderXPC/include/NextcloudFileProviderXPC.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLoggingCategory>
#include <QReadLocker>
#include <QWriteLocker>
#include <QMetaObject>

#include "accountmanager.h"

static_assert(__has_feature(objc_arc), "File Provider service requires ARC.");

namespace OCC {

Q_LOGGING_CATEGORY(lcMacFileProviderService, "nextcloud.gui.macfileproviderservice", QtInfoMsg)

} // namespace OCC

/**
 * @brief Objective-C delegate that implements the AppProtocol.
 */
@interface FileProviderServiceDelegate : NSObject<AppProtocol>
@property (nonatomic, assign) OCC::Mac::FileProviderService *service;
@end

@implementation FileProviderServiceDelegate

- (void)presentFileActions:(NSString *)fileId path:(NSString *)path remoteItemPath:(NSString *)remoteItemPath withDomainIdentifier:(NSString *)domainIdentifier
{
    qCDebug(OCC::lcMacFileProviderService) << "Should present file actions for item with fileId:"
                                           << fileId
                                           << "and path:"
                                           << path
                                           << "remote item path:"
                                           << remoteItemPath
                                           << "domain identifier:"
                                           << domainIdentifier;

    const auto qFileId = QString::fromNSString(fileId);
    const auto localPath = QString::fromNSString(path);
    const auto qRemoteItemPath = QString::fromNSString(remoteItemPath);
    const auto domainId = QString::fromNSString(domainIdentifier);
    
    // Use QMetaObject::invokeMethod to emit the signal on the correct thread
    // since this callback may be called on an XPC dispatch queue (non-main thread)
    QMetaObject::invokeMethod(_service, "showFileActionsDialog", Qt::QueuedConnection,
                              Q_ARG(QString, qFileId),
                              Q_ARG(QString, localPath),
                              Q_ARG(QString, qRemoteItemPath),
                              Q_ARG(QString, domainId));
}

- (void)presentUnifiedSharingForItem:(NSString *)fileId
                           localPath:(NSString *)localPath
                      remoteItemPath:(NSString *)remoteItemPath
                 forDomainIdentifier:(NSString *)domainIdentifier
{
    qCDebug(OCC::lcMacFileProviderService) << "Should present unified sharing for item with fileId:"
                                           << fileId
                                           << "and path:"
                                           << localPath
                                           << "remote item path:"
                                           << remoteItemPath
                                           << "domain identifier:"
                                           << domainIdentifier;

    const auto qFileId = QString::fromNSString(fileId);
    const auto qLocalPath = QString::fromNSString(localPath);
    const auto qRemoteItemPath = QString::fromNSString(remoteItemPath);
    const auto domainId = QString::fromNSString(domainIdentifier);

    QMetaObject::invokeMethod(_service, "showUnifiedSharingDialog", Qt::QueuedConnection,
                              Q_ARG(QString, qFileId),
                              Q_ARG(QString, qLocalPath),
                              Q_ARG(QString, qRemoteItemPath),
                              Q_ARG(QString, domainId));
}

- (void)openItemInBrowser:(NSString *)fileId
           remoteItemPath:(NSString *)remoteItemPath
      forDomainIdentifier:(NSString *)domainIdentifier
{
    qCDebug(OCC::lcMacFileProviderService) << "Should open item in browser with fileId:"
                                           << fileId
                                           << "remote item path:"
                                           << remoteItemPath
                                           << "domain identifier:"
                                           << domainIdentifier;

    const auto qFileId = QString::fromNSString(fileId);
    const auto qRemoteItemPath = QString::fromNSString(remoteItemPath);
    const auto domainId = QString::fromNSString(domainIdentifier);

    // The XPC callback may arrive on a non-main thread; use a queued connection so observers
    // running on the GUI thread (e.g. `OwncloudGui`) receive the signal there.
    QMetaObject::invokeMethod(_service, "openItemInBrowserRequested", Qt::QueuedConnection,
                              Q_ARG(QString, qFileId),
                              Q_ARG(QString, qRemoteItemPath),
                              Q_ARG(QString, domainId));
}

- (void)copyInternalLinkForItem:(NSString *)fileId
                 remoteItemPath:(NSString *)remoteItemPath
            forDomainIdentifier:(NSString *)domainIdentifier
{
    qCDebug(OCC::lcMacFileProviderService) << "Should copy internal link for fileId:"
                                           << fileId
                                           << "remote item path:"
                                           << remoteItemPath
                                           << "domain identifier:"
                                           << domainIdentifier;

    const auto qFileId = QString::fromNSString(fileId);
    const auto qRemoteItemPath = QString::fromNSString(remoteItemPath);
    const auto domainId = QString::fromNSString(domainIdentifier);

    // The XPC callback may arrive on a non-main thread; use a queued connection so observers
    // running on the GUI thread (e.g. `OwncloudGui`) receive the signal there.
    QMetaObject::invokeMethod(_service, "copyInternalLinkRequested", Qt::QueuedConnection,
                              Q_ARG(QString, qFileId),
                              Q_ARG(QString, qRemoteItemPath),
                              Q_ARG(QString, domainId));
}

- (void)reportItemExcludedFromSync:(NSString *)relativePath
                          fileName:(NSString *)fileName
                            reason:(NSString *)reason
               forDomainIdentifier:(NSString *)domainIdentifier
{
    const auto qDomainIdentifier = QString::fromNSString(domainIdentifier);
    const auto qRelativePath = QString::fromNSString(relativePath);
    const auto qFileName = QString::fromNSString(fileName);
    const auto qReason = QString::fromNSString(reason);

    qCInfo(OCC::lcMacFileProviderService) << "File provider extension reported item excluded from sync:"
                                          << qFileName
                                          << "for domain:" << qDomainIdentifier;

    // The XPC callback may arrive on a non-main thread; use a queued connection so observers
    // running on the GUI thread (e.g. `OCC::User`) receive the signal there.
    QMetaObject::invokeMethod(_service, "itemExcludedFromSync", Qt::QueuedConnection,
                              Q_ARG(QString, qDomainIdentifier),
                              Q_ARG(QString, qRelativePath),
                              Q_ARG(QString, qFileName),
                              Q_ARG(QString, qReason));
}

- (void)reportInsufficientQuotaForItem:(NSString *)relativePath
                              fileName:(NSString *)fileName
                             fileBytes:(NSNumber *)fileBytes
                        availableBytes:(NSNumber *)availableBytes
                   forDomainIdentifier:(NSString *)domainIdentifier
{
    const auto qDomainIdentifier = QString::fromNSString(domainIdentifier);
    const auto qRelativePath = QString::fromNSString(relativePath);
    const auto qFileName = QString::fromNSString(fileName);
    const qint64 qFileBytes = fileBytes ? fileBytes.longLongValue : -1;
    const qint64 qAvailableBytes = availableBytes ? availableBytes.longLongValue : -1;

    qCInfo(OCC::lcMacFileProviderService) << "File provider extension reported insufficient-quota item:"
                                          << qFileName
                                          << "for domain:" << qDomainIdentifier;

    QMetaObject::invokeMethod(_service, "insufficientQuotaForItem", Qt::QueuedConnection,
                              Q_ARG(QString, qDomainIdentifier),
                              Q_ARG(QString, qRelativePath),
                              Q_ARG(QString, qFileName),
                              Q_ARG(qint64, qFileBytes),
                              Q_ARG(qint64, qAvailableBytes));
}

- (void)reportInsufficientQuotaSummaryForDomainIdentifier:(NSString *)domainIdentifier
{
    const auto qDomainIdentifier = QString::fromNSString(domainIdentifier);

    qCInfo(OCC::lcMacFileProviderService) << "File provider extension reported insufficient-quota summary for domain:"
                                          << qDomainIdentifier;

    QMetaObject::invokeMethod(_service, "insufficientQuotaSummary", Qt::QueuedConnection,
                              Q_ARG(QString, qDomainIdentifier));
}

- (void)reportSyncStatus:(NSString *)status forDomainIdentifier:(NSString *)domainIdentifier
{
    const auto statusString = QString::fromNSString(status);
    const auto domainIdString = QString::fromNSString(domainIdentifier);

    qCDebug(OCC::lcMacFileProviderService) << "Received sync status from file provider extension:"
                                           << statusString
                                           << "for domain:" << domainIdString;
    
    if (!_service) {
        qCWarning(OCC::lcMacFileProviderService) << "No service available to report sync state";
        return;
    }
    
    const auto accountState = OCC::AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdString);
    if (!accountState) {
        qCWarning(OCC::lcMacFileProviderService) << "No account state found for domain identifier:" << domainIdString;
        return;
    }
    
    const auto account = accountState->account();
    if (!account) {
        qCWarning(OCC::lcMacFileProviderService) << "No account found for domain identifier:" << domainIdString;
        return;
    }
    
    auto syncState = OCC::SyncResult::Status::Undefined;
    if (statusString == QStringLiteral("SYNC_PREPARING")) {
        syncState = OCC::SyncResult::Status::SyncPrepare;
    } else if (statusString == QStringLiteral("SYNC_STARTED")) {
        syncState = OCC::SyncResult::Status::SyncRunning;
    } else if (statusString == QStringLiteral("SYNC_FINISHED")) {
        syncState = OCC::SyncResult::Status::Success;
    } else if (statusString == QStringLiteral("SYNC_FAILED")) {
        // Map to `Error` (red icon) rather than `Problem` (yellow). Classic sync paints the
        // tray icon red whenever any item-level error blocks an upload (see e.g.
        // `SyncEngine::slotInsufficientRemoteStorage` → folder `Error` state); we want the
        // file provider domain path to drive the same red state. Yellow `Problem` is reserved
        // for soft warnings (e.g. unresolved conflicts coexisting with a successful sync) and
        // does not match the semantics of the FPE's `errorActions` set, which only fills when
        // an actual operation has failed. Reported on https://github.com/nextcloud/desktop/issues/9598.
        syncState = OCC::SyncResult::Status::Error;
    } else if (statusString == QStringLiteral("SYNC_PAUSED")) {
        syncState = OCC::SyncResult::Status::Paused;
    } else {
        qCWarning(OCC::lcMacFileProviderService) << "Unknown sync state received:" << statusString;
    }
    
    const auto userId = account->userIdAtHostWithPort();
    qCDebug(OCC::lcMacFileProviderService) << "Received sync state change for account" << userId << "state" << syncState;
    _service->setLatestReceivedSyncStatus(userId, syncState);
    
    // Use QMetaObject::invokeMethod to emit the signal on the correct thread
    // since this callback may be called on an XPC dispatch queue (non-main thread)
    QMetaObject::invokeMethod(_service, "syncStateChanged", Qt::QueuedConnection,
                              Q_ARG(OCC::AccountPtr, account),
                              Q_ARG(OCC::SyncResult::Status, syncState));
}

- (void)reportRemoteChangesStalled:(BOOL)stalled forDomainIdentifier:(NSString *)domainIdentifier
{
    const auto domainIdString = QString::fromNSString(domainIdentifier);

    if (!_service) {
        qCWarning(OCC::lcMacFileProviderService) << "No service available to report stalled remote changes";
        return;
    }

    const auto accountState = OCC::AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdString);
    const auto account = accountState ? accountState->account() : OCC::AccountPtr{};
    if (!account) {
        qCWarning(OCC::lcMacFileProviderService) << "No account found for domain identifier:" << domainIdString;
        return;
    }

    const auto userId = account->userIdAtHostWithPort();
    if (_service->remoteChangesStalledForAccount(account) == static_cast<bool>(stalled)) {
        return;
    }

    if (stalled) {
        qCWarning(OCC::lcMacFileProviderService) << "macOS stopped asking the file provider extension for server changes for account" << userId;
    } else {
        qCInfo(OCC::lcMacFileProviderService) << "macOS asks the file provider extension for server changes again for account" << userId;
    }

    _service->setRemoteChangesStalled(userId, stalled);

    // Recompute the tray status on the main thread, like a sync status report does.
    QMetaObject::invokeMethod(_service,
                              "syncStateChanged",
                              Qt::QueuedConnection,
                              Q_ARG(OCC::AccountPtr, account),
                              Q_ARG(OCC::SyncResult::Status, _service->latestReceivedSyncStatusForAccount(account)));
}

- (void)reportServerUnreachable:(BOOL)unreachable forDomainIdentifier:(NSString *)domainIdentifier
{
    const auto domainIdString = QString::fromNSString(domainIdentifier);

    if (!_service) {
        qCWarning(OCC::lcMacFileProviderService) << "No service available to report server reachability";
        return;
    }

    const auto accountState = OCC::AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdString);
    const auto account = accountState ? accountState->account() : OCC::AccountPtr{};
    if (!account) {
        qCWarning(OCC::lcMacFileProviderService) << "No account found for domain identifier:" << domainIdString;
        return;
    }

    const auto userId = account->userIdAtHostWithPort();
    if (_service->serverUnreachableForAccount(account) == static_cast<bool>(unreachable)) {
        return;
    }

    if (unreachable) {
        qCWarning(OCC::lcMacFileProviderService) << "The file provider extension cannot reach the server for account" << userId;
    } else {
        qCInfo(OCC::lcMacFileProviderService) << "The file provider extension reaches the server again for account" << userId;
    }

    _service->setServerUnreachable(userId, unreachable);

    // Recompute the tray status on the main thread, like a sync status report does.
    QMetaObject::invokeMethod(_service,
                              "syncStateChanged",
                              Qt::QueuedConnection,
                              Q_ARG(OCC::AccountPtr, account),
                              Q_ARG(OCC::SyncResult::Status, _service->latestReceivedSyncStatusForAccount(account)));
}

- (void)reportItemSyncErrors:(NSString *)errorsJson totalCount:(NSInteger)totalCount forDomainIdentifier:(NSString *)domainIdentifier
{
    const auto qDomainIdentifier = QString::fromNSString(domainIdentifier);

    QJsonParseError parseError;
    const auto document = QJsonDocument::fromJson(QString::fromNSString(errorsJson).toUtf8(), &parseError);
    if (parseError.error != QJsonParseError::NoError || !document.isArray()) {
        qCWarning(OCC::lcMacFileProviderService) << "Could not parse failed items reported for domain" << qDomainIdentifier << parseError.errorString();
        return;
    }

    QVariantList errors;
    const auto array = document.array();
    for (const auto &value : array) {
        const auto object = value.toObject();
        const auto identifier = object.value(QStringLiteral("identifier")).toString();
        if (identifier.isEmpty()) {
            continue;
        }
        errors.append(QVariantMap{
            {QStringLiteral("identifier"), identifier},
            {QStringLiteral("relativePath"), object.value(QStringLiteral("relativePath")).toString()},
            {QStringLiteral("fileName"), object.value(QStringLiteral("fileName")).toString()},
            {QStringLiteral("reason"), object.value(QStringLiteral("reason")).toString()},
        });
    }

    qCInfo(OCC::lcMacFileProviderService) << "File provider extension reported" << totalCount << "failed items for domain" << qDomainIdentifier;

    QMetaObject::invokeMethod(_service, "itemSyncErrorsChanged", Qt::QueuedConnection,
                              Q_ARG(QString, qDomainIdentifier),
                              Q_ARG(QVariantList, errors),
                              Q_ARG(int, static_cast<int>(totalCount)));
}

- (void)reportTransfers:(NSString *)transfersJson forDomainIdentifier:(NSString *)domainIdentifier
{
    // Sent up to twice per second while files move, so parsing is left to the listener on the main thread.
    QMetaObject::invokeMethod(_service,
                              "transfersChanged",
                              Qt::QueuedConnection,
                              Q_ARG(QString, QString::fromNSString(domainIdentifier)),
                              Q_ARG(QString, QString::fromNSString(transfersJson)));
}

@end

namespace OCC {

namespace Mac {

class FileProviderService::MacImplementation
{
public:
    FileProviderServiceDelegate *delegate = nil;
    
    MacImplementation()
    {
        qCDebug(lcMacFileProviderService) << "Initializing file provider service";
    }
    
    ~MacImplementation()
    {
        delegate.service = nullptr;
        delegate = nil;
    }
};

FileProviderService::FileProviderService(QObject *parent)
    : QObject(parent)
    , d(std::make_unique<MacImplementation>())
{
    qCDebug(lcMacFileProviderService) << "FileProviderService created";
    
    d->delegate = [[FileProviderServiceDelegate alloc] init];
    d->delegate.service = this;
}

FileProviderService::~FileProviderService()
{
    qCDebug(lcMacFileProviderService) << "FileProviderService destroyed";
}

void *FileProviderService::delegate() const
{
    return d ? (__bridge void *)d->delegate : nullptr;
}

SyncResult::Status FileProviderService::latestReceivedSyncStatusForAccount(const AccountPtr &account) const
{
    Q_ASSERT(account);
    QReadLocker locker(&_syncStatusLock);
    return _latestReceivedSyncStatus.value(account->userIdAtHostWithPort(), SyncResult::Undefined);
}

void FileProviderService::setLatestReceivedSyncStatus(const QString &userId, SyncResult::Status status)
{
    QWriteLocker locker(&_syncStatusLock);
    _latestReceivedSyncStatus.insert(userId, status);
}

bool FileProviderService::remoteChangesStalledForAccount(const AccountPtr &account) const
{
    Q_ASSERT(account);
    QReadLocker locker(&_syncStatusLock);
    return _remoteChangesStalled.contains(account->userIdAtHostWithPort());
}

void FileProviderService::setRemoteChangesStalled(const QString &userId, bool stalled)
{
    QWriteLocker locker(&_syncStatusLock);
    if (stalled) {
        _remoteChangesStalled.insert(userId);
    } else {
        _remoteChangesStalled.remove(userId);
    }
}

bool FileProviderService::serverUnreachableForAccount(const AccountPtr &account) const
{
    Q_ASSERT(account);
    QReadLocker locker(&_syncStatusLock);
    return _serverUnreachable.contains(account->userIdAtHostWithPort());
}

void FileProviderService::setServerUnreachable(const QString &userId, bool unreachable)
{
    QWriteLocker locker(&_syncStatusLock);
    if (unreachable) {
        _serverUnreachable.insert(userId);
    } else {
        _serverUnreachable.remove(userId);
    }
}

} // namespace Mac

} // namespace OCC
