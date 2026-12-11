/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "activity/syncfiletransfer.h"
#include "syncprogresssnapshot.h"
#include "syncstatusline.h"

#include <QObject>
#include <QTimer>

#include <memory>

namespace OCC::Mac
{

/**
 * @brief Follows the system's upload and download progress of every File Provider account.
 *
 * Watches `NSFileProviderManager globalProgressForKind:` of each domain and keeps the latest reading of each direction
 * with its measured speed. Together with the extension's failed items and the size of the downloaded files it makes the
 * popup's sync row (statusLine()); lineChanged() tells when that changes. Readings are also written to the debug log
 * (category nextcloud.gui.macsyncprogress), throttled. Findings about these numbers: knowledge/plan-sync-progress-a.md
 * and plan-sync-progress-b.md.
 */
class SyncProgressMonitor : public QObject
{
    Q_OBJECT

public:
    explicit SyncProgressMonitor(QObject *parent = nullptr);
    ~SyncProgressMonitor() override;

    /// Starts watching the current accounts and keeps the list up to date.
    void start();

    /// The popup's sync row for @p domainIdentifier; not visible for unknown domains or when nothing moves.
    [[nodiscard]] SyncStatusLine statusLine(const QString &domainIdentifier) const;
    /// Whether the system uploads or downloads anything for @p domainIdentifier right now.
    [[nodiscard]] bool isTransferring(const QString &domainIdentifier) const;
    /// Measures the size of the downloaded files of @p domainIdentifier again, unless that was done a short while ago.
    void refreshDownloadedSize(const QString &domainIdentifier);
    /// The files the extension of @p domainIdentifier reports as uploading or downloading right now, oldest first.
    [[nodiscard]] QList<SyncFileTransfer> fileTransfers(const QString &domainIdentifier) const;

Q_SIGNALS:
    /// statusLine() of @p domainIdentifier may have changed.
    void lineChanged(const QString &domainIdentifier);
    /// The domain started or stopped transferring (isTransferring()).
    void transferringChanged(const QString &domainIdentifier, bool transferring);
    /// fileTransfers() of @p domainIdentifier changed.
    void fileTransfersChanged(const QString &domainIdentifier);

private:
    void updateWatchedDomains();
    void setFailedItems(const QString &domainIdentifier, int count);
    void setFileTransfers(const QString &domainIdentifier, const QString &transfersJson);
    /// After a new reading of @p domainIdentifier: tells the listeners.
    void afterReading(const QString &domainIdentifier);

    class MacImplementation;
    std::unique_ptr<MacImplementation> _impl;
    QTimer _domainsTimer;
    //! Runs while something transfers, so time-based states (stalled, held) reach the listeners without new readings.
    QTimer _tickTimer;
};

} // namespace OCC::Mac
