/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>
#include <QSet>

#include <optional>

#include "fileproviderdomainmanager.h"
#include "fileproviderresponsivenesstracker.h"
#include "fileproviderservice.h"
#include "fileproviderxpc.h"
#include "syncprogressmonitor.h"

namespace OCC {

class Application;

namespace Mac {

// NOTE: For the file provider extension to work, the app bundle will
// need to be correctly codesigned!

class FileProvider : public QObject
{
    Q_OBJECT

public:
    static FileProvider *instance();
    ~FileProvider() override;

    /**
     * @brief Whether the macOS file provider feature is usable on the current OS.
     *
     * Returns false on macOS 13 Ventura, where the extension is incompatible
     * (see nextcloud/desktop#9927). This runtime check can be removed once
     * macOS 13 Ventura is no longer supported.
     */
    [[nodiscard]] static bool available();

    void configureXPC();

    [[nodiscard]] FileProviderXPC *xpc() const;
    [[nodiscard]] FileProviderDomainManager *domainManager() const;
    [[nodiscard]] FileProviderService *service() const;
    //! Upload and download progress of every File Provider account, as reported by the system.
    [[nodiscard]] SyncProgressMonitor *syncProgressMonitor() const;

    [[nodiscard]] std::optional<bool> fileProviderDomainHasDirtyUserData(const QString &fileProviderDomainIdentifier);

    //! Called by FileProviderXPC after each real reachability check of a domain's extension.
    void recordExtensionCheck(const QString &fileProviderDomainIdentifier, bool answered);
    [[nodiscard]] bool extensionReportedUnresponsive(const QString &fileProviderDomainIdentifier) const;
    //! Called by FileProviderXPC when an account's domain no longer exists, e.g. removed behind the app's back.
    void reportDomainMissing(const QString &fileProviderDomainIdentifier);

public Q_SLOTS:
    //! Disconnect and reconnect the domain, so fileproviderd starts its extension again, then reconnect XPC.
    void restartDomain(const QString &fileProviderDomainIdentifier);

Q_SIGNALS:
    void extensionNotResponding(const QString &fileProviderDomainIdentifier);
    void extensionRespondingAgain(const QString &fileProviderDomainIdentifier);
    void domainMissing(const QString &fileProviderDomainIdentifier);

private:
    std::unique_ptr<FileProviderDomainManager> _domainManager;
    std::unique_ptr<FileProviderXPC> _xpc;
    std::unique_ptr<FileProviderService> _service;
    //! Upload and download progress of every domain, as reported by the system.
    std::unique_ptr<SyncProgressMonitor> _syncProgressMonitor;
    //! Lives here, not in FileProviderXPC, because configureXPC() replaces that object.
    FileProviderResponsivenessTracker _extensionResponsiveness;
    //! Domains reported missing: their extension cannot answer, and they come back under a new identifier.
    QSet<QString> _missingDomains;

    static FileProvider *_instance;
    explicit FileProvider(QObject * const parent = nullptr);

    friend class OCC::Application;
};

} // namespace Mac
} // namespace OCC
