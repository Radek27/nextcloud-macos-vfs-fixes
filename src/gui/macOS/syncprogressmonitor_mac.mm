/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogressmonitor.h"

#include "account.h"
#include "accountmanager.h"
#include "accountstate.h"
#include "fileprovidersettingscontroller.h"
#include "fileproviderutils.h"
#include "syncprogresslogthrottle.h"
#include "syncprogresssnapshot_mac.h"
#include "syncspeedestimator.h"

#import "progressobserver.h"

#include <QCoreApplication>
#include <QHash>
#include <QLoggingCategory>
#include <QPointer>
#include <QSet>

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

        void record(const SyncProgressSnapshot &snapshot, const SyncSpeedEstimator::Clock::time_point now)
        {
            // A new batch starts from 0; the estimator itself starts over when the count drops (a retry).
            if (snapshot.isActive()) {
                speed.addReading(snapshot.completedUnits, now);
            } else {
                speed.reset();
            }
            latest = snapshot;
        }

        [[nodiscard]] SyncStatusLine::Transfer transfer(const SyncSpeedEstimator::Clock::time_point now) const
        {
            return {latest, speed.unitsPerSecond(now)};
        }
    };

    struct DomainWatch {
        NSFileProviderManager *manager = nil;
        KindWatch upload;
        KindWatch download;
    };

    QHash<QString, std::shared_ptr<DomainWatch>> domains;
    QSet<QString> domainsBeingSetUp;
};

SyncProgressMonitor::SyncProgressMonitor(QObject *parent)
    : QObject(parent)
    , _impl(std::make_unique<MacImplementation>())
{
    _domainsTimer.setInterval(domainsCheckInterval);
    connect(&_domainsTimer, &QTimer::timeout, this, &SyncProgressMonitor::updateWatchedDomains);
}

SyncProgressMonitor::~SyncProgressMonitor() = default;

void SyncProgressMonitor::start()
{
    updateWatchedDomains();
    _domainsTimer.start();
}

SyncStatusLine SyncProgressMonitor::statusLine(const QString &domainIdentifier) const
{
    const auto domain = _impl->domains.value(domainIdentifier);
    if (!domain) {
        return {};
    }
    const auto now = SyncSpeedEstimator::Clock::now();
    return SyncStatusLine::fromTransfers(domain->upload.transfer(now), domain->download.transfer(now));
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
        it = _impl->domains.erase(it);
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
                        Q_EMIT guard->progressChanged(domainIdentifier, snapshot);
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
                    Q_EMIT guard->progressChanged(domainIdentifier, snapshot);
                }
            });
        });
    }
}

} // namespace OCC::Mac
