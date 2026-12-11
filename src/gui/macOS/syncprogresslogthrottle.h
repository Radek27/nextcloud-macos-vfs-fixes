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
 * @brief Decides which progress readings are written to the log, so a busy transfer doesn't flood it.
 *
 * Logs the first reading, every start and end of activity, and otherwise at most one changed reading per interval.
 * Counts the readings in between so the log still shows how often the system reported.
 */
class SyncProgressLogThrottle
{
public:
    using Clock = std::chrono::steady_clock;

    explicit SyncProgressLogThrottle(std::chrono::milliseconds interval);

    /// Records @p snapshot, read at @p now; true when it should be logged.
    [[nodiscard]] bool shouldLog(const SyncProgressSnapshot &snapshot, Clock::time_point now);
    /// Readings recorded since the last logged one, including that one.
    [[nodiscard]] int readingsSinceLastLog() const;

private:
    std::chrono::milliseconds _interval;
    std::optional<SyncProgressSnapshot> _lastLogged;
    Clock::time_point _lastLogTime;
    int _readings = 0;
    int _readingsSinceLastLog = 0;
};

} // namespace OCC::Mac
