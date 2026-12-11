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
 * For example "Uploading 2 files" / "3 minutes left" / "↑ 86 of 100 files (1.2 MB/s)", plus how full the bar is.
 * Only made from the system's progress, so it can't tell a failed transfer from a finished one (both end as "done").
 */
struct SyncStatusLine {
    Q_DECLARE_TR_FUNCTIONS(SyncStatusLine)

public:
    /// One direction of transfer: the latest reading and its measured speed (units per second), if known.
    struct Transfer {
        SyncProgressSnapshot snapshot;
        std::optional<double> unitsPerSecond;
    };

    /// False when nothing is transferred; the row is then hidden.
    bool visible = false;
    QString title;
    /// Empty when unknown.
    QString timeLeft;
    QString detail;
    /// 0 to 1, or -1 when it can't be told.
    double fraction = -1.0;

    [[nodiscard]] static SyncStatusLine fromTransfers(const Transfer &upload, const Transfer &download);
};

} // namespace OCC::Mac
