/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogressmonitor.h"

#include "account.h"
#include "accountmanager.h"
#include "accountstate.h"
#include "fileprovider.h"
#include "fileproviderservice.h"
#include "fileprovidersettingscontroller.h"
#include "fileproviderutils.h"
#include "materialiseditems.h"
#include "syncprogresshold.h"
#include "syncprogresslogthrottle.h"
#include "syncprogresssnapshot_mac.h"
#include "syncprogressstall.h"
#include "syncspeedestimator.h"

#import "progressobserver.h"

#include <QCoreApplication>
#include <QHash>
#include <QLoggingCategory>
#include <QPointer>

#include <QSet>
#include <optional>

#import <FileProvider/FileProvider.h>

#include <memory>

static_assert(__has_feature(objc_arc), "syncprogressmonitor_mac requires ARC.");

Q_LOGGING_CATEGORY(lcMacSyncProgress, "nextcloud.gui.macsyncprogress", QtInfoMsg)

namespace OCC::Mac
{

namespace
{

using namespace std::chrono_literals;

// Picks up added and removed accounts.
constexpr auto domainsCheckInterval = 10s;
// At most one log line per domain and kind in this time.
constexpr auto logInterval = 1s;
// While something transfers the listeners hear this often, also without new readings (to show a stall).
constexpr auto tickInterval = 1s;
// The size of the downloaded files is measured again at most this often; it lists every downloaded file.
constexpr auto downloadedSizeInterval = 1min;

/// Runs @p function on the main thread if the app still exists.
void runOnMainThread(std::function<void()> function)
{
    const QPointer<QCoreApplication> app = QCoreApplication::instance();
    if (!app) {
        return;
    }
    QMetaObject::invokeMethod(app, std::move(function), Qt::QueuedConnection);
}

} // namespace

class SyncProgressMonitor::MacImplementation
{
public:
    struct KindWatch {
        ProgressObserver *observer = nil;
        SyncProgressLogThrottle throttle{logInterval};
        SyncProgressSnapshot latest;
        SyncSpeedEstimator speed;
        SyncProgressHold hold;
        SyncProgressStall stall;
        bool staleLogged = false;

        void record(const SyncProgressSnapshot &snapshot, const SyncSpeedEstimator::Clock::time_point now)
        {
            // A new batch starts from 0; the estimator itself starts over when the count drops (a retry).
            if (snapshot.isActive()) {
                speed.addReading(snapshot.completedUnits, now);
            } else {
                speed.reset();
            }
            hold.addReading(snapshot, now);
            stall.addReading(snapshot, now);
            latest = snapshot;
        }

        /// Something moves; a reading stuck for good (items deleted while downloading) doesn't count.
        [[nodiscard]] bool isActive(const SyncSpeedEstimator::Clock::time_point now, const bool extensionIdle) const
        {
            return latest.isActive() && !stall.isStale(now, extensionIdle);
        }

        [[nodiscard]] SyncStatusLine::Transfer transfer(const SyncSpeedEstimator::Clock::time_point now, const bool extensionIdle) const
        {
            if (stall.isStale(now, extensionIdle)) {
                return {};
            }
            const auto shown = hold.shown(now);
            return {shown.snapshot, speed.unitsPerSecond(now), shown.held, shown.finishing};
        }
    };

    struct DomainWatch {
        NSFileProviderManager *manager = nil;
        KindWatch upload;
        KindWatch download;
        bool transferring = false;

        [[nodiscard]] bool isTransferring(const SyncSpeedEstimator::Clock::time_point now, const bool extensionIdle) const
        {
            return upload.isActive(now, extensionIdle) || download.isActive(now, extensionIdle);
        }
    };

    struct DownloadedSize {
        qint64 bytes = -1;
        std::optional<SyncSpeedEstimator::Clock::time_point> measuredAt;
        bool measuring = false;
    };

    QHash<QString, std::shared_ptr<DomainWatch>> domains;
    QSet<QString> domainsBeingSetUp;
    QHash<QString, int> failedItems;
    QHash<QString, DownloadedSize> downloadedSizes;
    QHash<QString, QList<SyncFileTransfer>> fileTransfers;
    //! Domains whose synchronization the user paused (the extension reported SYNC_PAUSED).
    QSet<QString> pausedDomains;

    /// The extension moves no files of the domain and it is not paused.
    [[nodiscard]] bool isExtensionIdle(const QString &domainIdentifier) const
    {
        return !fileTransfers.contains(domainIdentifier) && !pausedDomains.contains(domainIdentifier);
    }
};

SyncProgressMonitor::SyncProgressMonitor(QObject *parent)
    : QObject(parent)
    , _impl(std::make_unique<MacImplementation>())
{
    _domainsTimer.setInterval(domainsCheckInterval);
    connect(&_domainsTimer, &QTimer::timeout, this, &SyncProgressMonitor::updateWatchedDomains);
    _tickTimer.setInterval(tickInterval);
    connect(&_tickTimer, &QTimer::timeout, this, [this] {
        QStringList transferring;
        for (auto it = _impl->domains.cbegin(); it != _impl->domains.cend(); ++it) {
            if (it.value()->transferring) {
                transferring.append(it.key());
            }
        }
        // Checks again, so a reading that stopped changing for good ends the transfer.
        for (const auto &domainIdentifier : std::as_const(transferring)) {
            afterReading(domainIdentifier);
        }
        if (transferring.isEmpty()) {
            _tickTimer.stop();
        }
    });
}

SyncProgressMonitor::~SyncProgressMonitor() = default;

void SyncProgressMonitor::start()
{
    if (const auto service = FileProvider::instance()->service()) {
        connect(service,
                &FileProviderService::itemSyncErrorsChanged,
                this,
                [this](const QString &domainIdentifier, const QVariantList &, const int totalCount) {
                    setFailedItems(domainIdentifier, totalCount);
                });
        connect(service, &FileProviderService::transfersChanged, this, &SyncProgressMonitor::setFileTransfers);
        connect(service, &FileProviderService::syncStateChanged, this, [this](const AccountPtr &account, const SyncResult::Status status) {
            const auto domainIdentifier = account ? account->fileProviderDomainIdentifier() : QString();
            if (domainIdentifier.isEmpty()) {
                return;
            }
            const auto paused = status == SyncResult::Paused;
            if (_impl->pausedDomains.contains(domainIdentifier) == paused) {
                return;
            }
            if (paused) {
                _impl->pausedDomains.insert(domainIdentifier);
            } else {
                _impl->pausedDomains.remove(domainIdentifier);
            }
            Q_EMIT lineChanged(domainIdentifier);
        });
    }
    updateWatchedDomains();
    _domainsTimer.start();
}

void SyncProgressMonitor::setFailedItems(const QString &domainIdentifier, const int count)
{
    if (_impl->failedItems.value(domainIdentifier) == count) {
        return;
    }
    _impl->failedItems.insert(domainIdentifier, count);
    Q_EMIT lineChanged(domainIdentifier);
}

void SyncProgressMonitor::setFileTransfers(const QString &domainIdentifier, const QString &transfersJson)
{
    const auto transfers = SyncFileTransfer::listFromJson(transfersJson.toUtf8());
    if (!transfers) {
        qCWarning(lcMacSyncProgress) << "Could not parse the transfers reported for domain" << domainIdentifier;
        return;
    }
    if (_impl->fileTransfers.value(domainIdentifier) == *transfers) {
        return;
    }
    qCDebug(lcMacSyncProgress) << "Extension of domain" << domainIdentifier << "transfers" << transfers->size() << "files";
    if (transfers->isEmpty()) {
        _impl->fileTransfers.remove(domainIdentifier);
    } else {
        _impl->fileTransfers.insert(domainIdentifier, *transfers);
    }
    Q_EMIT fileTransfersChanged(domainIdentifier);
    // The waiting count in the status line counts the moving files; whether the extension is idle decides a stall.
    afterReading(domainIdentifier);
}

QList<SyncFileTransfer> SyncProgressMonitor::fileTransfers(const QString &domainIdentifier) const
{
    return _impl->fileTransfers.value(domainIdentifier);
}

void SyncProgressMonitor::afterReading(const QString &domainIdentifier)
{
    if (const auto domain = _impl->domains.value(domainIdentifier)) {
        const auto now = SyncSpeedEstimator::Clock::now();
        const auto extensionIdle = _impl->isExtensionIdle(domainIdentifier);
        for (auto *kindWatch : {&domain->upload, &domain->download}) {
            const auto stale = kindWatch->latest.isActive() && !kindWatch->isActive(now, extensionIdle);
            if (stale && !kindWatch->staleLogged) {
                qCInfo(lcMacSyncProgress) << "Ignoring stale global" << kindWatch->latest.logText() << "of domain" << domainIdentifier
                                          << "- unchanged for" << SyncProgressStall::staleAfter.count() << "min while the extension moves no files";
            }
            kindWatch->staleLogged = stale;
        }
        const auto transferring = domain->isTransferring(now, extensionIdle);
        if (domain->transferring != transferring) {
            domain->transferring = transferring;
            Q_EMIT transferringChanged(domainIdentifier, transferring);
            // Uploaded and downloaded files stay on this Mac, so the size measured while they moved is out of date.
            if (!transferring && _impl->downloadedSizes.contains(domainIdentifier)) {
                _impl->downloadedSizes[domainIdentifier].measuredAt.reset();
                refreshDownloadedSize(domainIdentifier);
            }
        }
        if (transferring && !_tickTimer.isActive()) {
            _tickTimer.start();
        }
    }
    Q_EMIT lineChanged(domainIdentifier);
}

bool SyncProgressMonitor::isTransferring(const QString &domainIdentifier) const
{
    const auto domain = _impl->domains.value(domainIdentifier);
    return domain && domain->transferring;
}

void SyncProgressMonitor::refreshDownloadedSize(const QString &domainIdentifier)
{
    auto &size = _impl->downloadedSizes[domainIdentifier];
    const auto now = SyncSpeedEstimator::Clock::now();
    if (size.measuring || (size.measuredAt && now - *size.measuredAt < downloadedSizeInterval)) {
        return;
    }
    size.measuring = true;

    const QPointer<SyncProgressMonitor> guard(this);
    MaterialisedItems::fetchDownloadedFiles(domainIdentifier, [guard, domainIdentifier](const MaterialisedItems::Result &result) {
        if (!guard) {
            return;
        }
        auto &size = guard->_impl->downloadedSizes[domainIdentifier];
        size.measuring = false;
        // Also after an error, so a failing domain isn't listed again at every reading.
        size.measuredAt = SyncSpeedEstimator::Clock::now();
        if (!result.error.isEmpty()) {
            qCWarning(lcMacSyncProgress) << "Could not measure the downloaded files of domain" << domainIdentifier << result.error;
            return;
        }
        qint64 bytes = 0;
        for (const auto &file : result.files) {
            bytes += file.size;
        }
        if (size.bytes != bytes) {
            size.bytes = bytes;
            Q_EMIT guard->lineChanged(domainIdentifier);
        }
    });
}

SyncStatusLine SyncProgressMonitor::statusLine(const QString &domainIdentifier) const
{
    const auto domain = _impl->domains.value(domainIdentifier);
    // While paused the system still counts the files it holds back; the account shows "Sync paused" instead.
    if (!domain || _impl->pausedDomains.contains(domainIdentifier)) {
        return {};
    }
    const auto now = SyncSpeedEstimator::Clock::now();
    SyncStatusLine::AccountInfo account{_impl->failedItems.value(domainIdentifier), _impl->downloadedSizes.value(domainIdentifier).bytes};
    if (const auto moving = _impl->fileTransfers.value(domainIdentifier).size(); moving > 0) {
        account.filesMoving = moving;
    }
    const auto extensionIdle = _impl->isExtensionIdle(domainIdentifier);
    return SyncStatusLine::fromTransfers(domain->upload.transfer(now, extensionIdle), domain->download.transfer(now, extensionIdle), account);
}

void SyncProgressMonitor::updateWatchedDomains()
{
    QSet<QString> wanted;
    const auto settingsController = FileProviderSettingsController::instance();
    for (const auto &accountState : AccountManager::instance()->accounts()) {
        const auto account = accountState ? accountState->account() : AccountPtr();
        if (!account || !settingsController->vfsEnabledForAccount(account->userIdAtHostWithPort())) {
            continue;
        }
        const auto domainIdentifier = account->fileProviderDomainIdentifier();
        if (!domainIdentifier.isEmpty()) {
            wanted.insert(domainIdentifier);
        }
    }

    for (auto it = _impl->domains.begin(); it != _impl->domains.end();) {
        if (wanted.contains(it.key())) {
            ++it;
            continue;
        }
        qCInfo(lcMacSyncProgress) << "Stopped watching the progress of domain" << it.key();
        const auto wasTransferring = it.value()->transferring;
        const auto removedDomain = it.key();
        it = _impl->domains.erase(it);
        if (wasTransferring) {
            Q_EMIT transferringChanged(removedDomain, false);
        }
        if (_impl->fileTransfers.remove(removedDomain) > 0) {
            Q_EMIT fileTransfersChanged(removedDomain);
        }
        Q_EMIT lineChanged(removedDomain);
    }

    for (const auto &wantedDomain : std::as_const(wanted)) {
        if (_impl->domains.contains(wantedDomain) || _impl->domainsBeingSetUp.contains(wantedDomain)) {
            continue;
        }
        // A block keeps a C++ reference as a reference, so it gets its own copy.
        const auto domainIdentifier = wantedDomain;
        _impl->domainsBeingSetUp.insert(domainIdentifier);

        const QPointer<SyncProgressMonitor> guard(this);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            // Waits for the system, so it must not run on the main thread.
            NSFileProviderManager *const manager = FileProviderUtils::managerForDomainIdentifier(domainIdentifier);
            runOnMainThread([guard, domainIdentifier, manager] {
                if (!guard) {
                    return;
                }
                auto &impl = *guard->_impl;
                impl.domainsBeingSetUp.remove(domainIdentifier);
                if (manager == nil) {
                    qCWarning(lcMacSyncProgress) << "No File Provider manager for domain" << domainIdentifier << "- trying again later";
                    return;
                }

                auto watch = std::make_shared<MacImplementation::DomainWatch>();
                watch->manager = manager;
                const std::pair<SyncProgressSnapshot::Kind, NSProgressFileOperationKind> kinds[] = {
                    {SyncProgressSnapshot::Kind::Uploading, NSProgressFileOperationKindUploading},
                    {SyncProgressSnapshot::Kind::Downloading, NSProgressFileOperationKindDownloading},
                };
                for (const auto &[kind, operationKind] : kinds) {
                    auto &kindWatch = kind == SyncProgressSnapshot::Kind::Uploading ? watch->upload : watch->download;
                    NSProgress *const progress = [manager globalProgressForKind:operationKind];
                    kindWatch.observer = [[ProgressObserver alloc] initWithProgress:progress];

                    const auto handle = [guard, domainIdentifier](const SyncProgressSnapshot &snapshot, const bool onMainThread) {
                        if (!guard) {
                            return;
                        }
                        const auto domain = guard->_impl->domains.value(domainIdentifier);
                        if (!domain) {
                            return;
                        }
                        auto &kindWatch = snapshot.kind == SyncProgressSnapshot::Kind::Uploading ? domain->upload : domain->download;
                        const auto now = SyncSpeedEstimator::Clock::now();
                        kindWatch.record(snapshot, now);
                        if (kindWatch.throttle.shouldLog(snapshot, now)) {
                            qCDebug(lcMacSyncProgress).noquote() << domainIdentifier << snapshot.logText() << "readings"
                                                                 << kindWatch.throttle.readingsSinceLastLog() << "mainThread" << onMainThread;
                        }
                        guard->afterReading(domainIdentifier);
                    };

                    const auto observedKind = kind;
                    kindWatch.observer.progressKVOChangeHandler = ^(NSProgress *changed) {
                        const auto snapshot = snapshotFromProgress(changed, observedKind);
                        const bool onMainThread = NSThread.isMainThread;
                        runOnMainThread([handle, snapshot, onMainThread] {
                            handle(snapshot, onMainThread);
                        });
                    };
                }

                impl.domains.insert(domainIdentifier, watch);
                qCInfo(lcMacSyncProgress) << "Watching the progress of domain" << domainIdentifier;
                const auto now = SyncSpeedEstimator::Clock::now();
                for (const auto &[kind, operationKind] : kinds) {
                    const auto snapshot = snapshotFromProgress([manager globalProgressForKind:operationKind], kind);
                    (kind == SyncProgressSnapshot::Kind::Uploading ? watch->upload : watch->download).record(snapshot, now);
                    qCInfo(lcMacSyncProgress).noquote() << domainIdentifier << "initial" << snapshot.logText();
                }
                guard->afterReading(domainIdentifier);
            });
        });
    }
}

} // namespace OCC::Mac
