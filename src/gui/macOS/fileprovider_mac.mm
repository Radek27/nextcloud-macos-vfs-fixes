/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "fileprovider.h"

#include <QLoggingCategory>
#include <QMetaObject>
#include <QOperatingSystemVersion>
#include <QThread>
#include <QTimer>

#include "libsync/configfile.h"
#include "gui/macOS/fileproviderxpc.h"

#include "accountmanager.h"

#import <Foundation/Foundation.h>

static_assert(__has_feature(objc_arc), "fileprovider_mac requires ARC.");

namespace OCC {

Q_LOGGING_CATEGORY(lcMacFileProvider, "nextcloud.gui.macfileprovider", QtInfoMsg)

namespace Mac {

FileProvider* FileProvider::_instance = nullptr;

FileProvider::FileProvider(QObject * const parent)
    : QObject(parent)
{
    Q_ASSERT(!_instance);
    qCDebug(lcMacFileProvider) << "Initializing...";

    // Keep the XPC interface available while domain discovery or migration is pending.
    _xpc = std::make_unique<FileProviderXPC>();
    _domainManager = std::make_unique<FileProviderDomainManager>(this);

    if (_domainManager) {
        _domainManager->start();
    }

    _service = std::make_unique<FileProviderService>(this);

    if (_service) {
        qCDebug(lcMacFileProvider) << "Initialised file provider service.";
    }

    // Started from the event loop: it reads FileProviderSettingsController, which needs FileProvider::instance(),
    // and that is only set once this constructor has returned.
    _syncProgressMonitor = std::make_unique<SyncProgressMonitor>();
    QTimer::singleShot(0, _syncProgressMonitor.get(), &SyncProgressMonitor::start);
}

FileProvider *FileProvider::instance()
{
    if (!_instance) {
        _instance = new FileProvider();
    }

    return _instance;
}

bool FileProvider::available()
{
    return QOperatingSystemVersion::current() >= QOperatingSystemVersion::MacOSSonoma;
}

FileProvider::~FileProvider()
{
    _instance = nullptr;
}

void FileProvider::configureXPC()
{
    if (QThread::currentThread() != thread()) {
        QMetaObject::invokeMethod(
            this,
            [this] {
                configureXPC();
            },
            Qt::BlockingQueuedConnection);
        return;
    }

    if (!available()) {
        qCInfo(lcMacFileProvider) << "Skipping file provider XPC configuration on unsupported macOS version.";
        return;
    }

    _xpc = std::make_unique<FileProviderXPC>();

    if (_xpc) {
        qCInfo(lcMacFileProvider) << "Initialised file provider XPC.";
        _xpc->connectToFileProviderDomains();
        _xpc->authenticateFileProviderDomains();
        // Push the ignore list immediately after authenticating — the extension
        // treats a missing ignore list the same way it treats missing
        // credentials (rejecting callbacks with `.notAuthenticated`) so the
        // two must be injected together, not only when the user happens to
        // open the ignore-list settings UI.
        _xpc->setIgnoreList();
        _xpc->setBundleSyncEnabled();
    } else {
        qCWarning(lcMacFileProvider) << "Could not initialise file provider XPC.";
    }
}

std::optional<bool> FileProvider::fileProviderDomainHasDirtyUserData(const QString &fileProviderDomainIdentifier)
{
    if (QThread::currentThread() == thread()) {
        const auto xpc = _xpc.get();
        return xpc ? xpc->fileProviderDomainHasDirtyUserData(fileProviderDomainIdentifier) : std::nullopt;
    }

    std::optional<bool> hasDirtyUserData;
    const auto invoked = QMetaObject::invokeMethod(
        this,
        [this, &hasDirtyUserData, fileProviderDomainIdentifier] {
            const auto xpc = _xpc.get();
            hasDirtyUserData = xpc ? xpc->fileProviderDomainHasDirtyUserData(fileProviderDomainIdentifier) : std::nullopt;
        },
        Qt::BlockingQueuedConnection);

    if (!invoked) {
        qCWarning(lcMacFileProvider) << "Could not check file provider domain for dirty user data." << fileProviderDomainIdentifier;
        return std::nullopt;
    }

    return hasDirtyUserData;
}

void FileProvider::recordExtensionCheck(const QString &fileProviderDomainIdentifier, const bool answered)
{
    if (_missingDomains.contains(fileProviderDomainIdentifier)) {
        return;
    }
    switch (_extensionResponsiveness.recordCheck(fileProviderDomainIdentifier, answered)) {
    case FileProviderResponsivenessTracker::Change::BecameUnresponsive:
        qCWarning(lcMacFileProvider) << "File provider extension of domain" << fileProviderDomainIdentifier << "is not responding.";
        Q_EMIT extensionNotResponding(fileProviderDomainIdentifier);
        break;
    case FileProviderResponsivenessTracker::Change::BecameResponsive:
        qCInfo(lcMacFileProvider) << "File provider extension of domain" << fileProviderDomainIdentifier << "is responding again.";
        Q_EMIT extensionRespondingAgain(fileProviderDomainIdentifier);
        break;
    case FileProviderResponsivenessTracker::Change::None:
        break;
    }
}

bool FileProvider::extensionReportedUnresponsive(const QString &fileProviderDomainIdentifier) const
{
    return _extensionResponsiveness.isReportedUnresponsive(fileProviderDomainIdentifier);
}

void FileProvider::reportDomainMissing(const QString &fileProviderDomainIdentifier)
{
    qCWarning(lcMacFileProvider) << "File provider domain" << fileProviderDomainIdentifier << "no longer exists.";
    // The domain gets a new identifier when it is added again; a report about the old one would never be withdrawn.
    if (_extensionResponsiveness.isReportedUnresponsive(fileProviderDomainIdentifier)) {
        Q_EMIT extensionRespondingAgain(fileProviderDomainIdentifier);
    }
    _extensionResponsiveness.forget(fileProviderDomainIdentifier);
    _missingDomains.insert(fileProviderDomainIdentifier);
    Q_EMIT domainMissing(fileProviderDomainIdentifier);
}

void FileProvider::restartDomain(const QString &fileProviderDomainIdentifier)
{
    const auto accountState = AccountManager::instance()->accountFromFileProviderDomainIdentifier(fileProviderDomainIdentifier);
    if (!accountState || !_domainManager || !_xpc) {
        qCWarning(lcMacFileProvider) << "Cannot restart file provider domain" << fileProviderDomainIdentifier;
        return;
    }

    qCInfo(lcMacFileProvider) << "Restarting file provider domain" << fileProviderDomainIdentifier;
    _domainManager->restartDomainForAccount(accountState.data(), tr("Restarting…"));

    const auto answered = _xpc->reconnectFileProviderDomain(fileProviderDomainIdentifier);
    if (answered) {
        _xpc->_unreachableFileProviderDomains.remove(fileProviderDomainIdentifier);
    }
    qCInfo(lcMacFileProvider) << "File provider extension of domain" << fileProviderDomainIdentifier
                              << (answered ? "answered after the restart." : "still does not answer after the restart.");
    recordExtensionCheck(fileProviderDomainIdentifier, answered);
}

FileProviderXPC *FileProvider::xpc() const
{
    return _xpc.get();
}

FileProviderDomainManager *FileProvider::domainManager() const
{
    return _domainManager.get();
}

FileProviderService *FileProvider::service() const
{
    return _service.get();
}

SyncProgressMonitor *FileProvider::syncProgressMonitor() const
{
    return _syncProgressMonitor.get();
}

} // namespace Mac
} // namespace OCC
