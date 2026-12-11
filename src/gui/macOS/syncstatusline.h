/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "syncprogresssnapshot.h"

#include <QCoreApplication>
#include <QString>

#include <optional>

namespace OCC::Mac
{

/**
 * @brief The text of the sync row in the menu-bar popup, made from one account's upload and download progress.
 *
 * For example "Uploading 2 files" / "3 minutes left" / "↑ 86 of 100 files (1.2 MB/s)" / "12 waiting · 151 MB on this
 * Mac", plus how full the bar is and how many items failed. The system's progress can't tell a failed transfer from a
 * finished one, so failures come from the extension's list of items that could not be synchronized.
 */
struct SyncStatusLine {
    Q_DECLARE_TR_FUNCTIONS(SyncStatusLine)

public:
    /// One direction of transfer: the reading to show and its measured speed (units per second), if known.
    struct Transfer {
        SyncProgressSnapshot snapshot;
        std::optional<double> unitsPerSecond;
        /// The system's reading fell back; snapshot is the highest one so far (SyncProgressHold).
        bool held = false;
        /// All bytes are sent; the server is putting the file together.
        bool finishing = false;
    };

    /// About the account rather than one transfer.
    struct AccountInfo {
        /// Items the extension could not synchronize.
        int failedItems = 0;
        /// Bytes of downloaded files, or -1 while unknown.
        qint64 bytesOnThisMac = -1;
        /// Files the extension reports as moving right now (both directions), or std::nullopt when it reported none.
        std::optional<qint64> filesMoving;
    };

    /// False when nothing is transferred; the row is then hidden.
    bool visible = false;
    QString title;
    /// Time left, "Finishing…", or empty when unknown.
    QString timeLeft;
    /// What moves: "↑ 279 MB of 1 GB (37 MB/s)".
    QString detail;
    /// The rest: "12 waiting · 151 MB on this Mac". May be empty.
    QString summary;
    /// "2 failed", shown as a warning, or empty.
    QString failed;
    /// 0 to 1, or -1 when it can't be told.
    double fraction = -1.0;

    /// Not visible while nothing moves: failed items are then shown by the account's alert row instead.
    [[nodiscard]] static SyncStatusLine fromTransfers(const Transfer &upload, const Transfer &download, const AccountInfo &account);
    /// The same without anything known about the account.
    [[nodiscard]] static SyncStatusLine fromTransfers(const Transfer &upload, const Transfer &download);
};

} // namespace OCC::Mac
