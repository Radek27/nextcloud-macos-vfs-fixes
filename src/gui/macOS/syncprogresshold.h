/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "syncprogresssnapshot.h"

#include <chrono>
#include <optional>

namespace OCC::Mac
{

/**
 * @brief Keeps the shown progress of one direction from jumping back while a transfer goes on.
 *
 * After the last chunk of an upload the system's progress falls back to 0 until the server has put the file together
 * (knowledge/plan-sync-progress-b.md). A reading that falls back is "held": the highest reading of the transfer stays
 * shown, and a fall to 0 counts as finishing with a full bar. The real value is shown again when it passes the held one,
 * when it climbs steadily for a few seconds (a real restart, e.g. after a lost connection), or when nothing has been
 * reported for a long time.
 *
 * It also tells when all bytes are sent but the file is not done yet ("finishing").
 */
class SyncProgressHold
{
public:
    using Clock = std::chrono::steady_clock;

    /// What to show for a direction.
    struct Shown {
        SyncProgressSnapshot snapshot;
        /// The reading fell back; snapshot is the highest one of the transfer.
        bool held = false;
        /// All bytes are sent (or almost, while held), but the system hasn't finished the file.
        bool finishing = false;
    };

    /// Records a new reading from the system.
    void addReading(const SyncProgressSnapshot &reading, Clock::time_point now);
    /// What to show at @p now.
    [[nodiscard]] Shown shown(Clock::time_point now) const;

private:
    void startTransfer(const SyncProgressSnapshot &reading);

    SyncProgressSnapshot _latest;
    std::optional<SyncProgressSnapshot> _highest;
    Clock::time_point _lastReadingTime;
    bool _held = false;
    qint64 _previousHeldUnits = 0;
    std::optional<Clock::time_point> _climbingSince;
};

} // namespace OCC::Mac
