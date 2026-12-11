/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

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
 * Watches `NSFileProviderManager globalProgressForKind:` of each domain, keeps the latest reading of each direction with
 * its measured speed, and reports every change through progressChanged(). Readings are also written to the debug log
 * (category nextcloud.gui.macsyncprogress), throttled. Findings about these numbers: knowledge/plan-sync-progress-a.md.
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

Q_SIGNALS:
    void progressChanged(const QString &domainIdentifier, const OCC::Mac::SyncProgressSnapshot &snapshot);

private:
    void updateWatchedDomains();

    class MacImplementation;
    std::unique_ptr<MacImplementation> _impl;
    QTimer _domainsTimer;
};

} // namespace OCC::Mac
