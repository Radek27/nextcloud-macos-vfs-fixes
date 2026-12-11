/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QtGlobal>

#include <chrono>
#include <optional>

namespace OCC::Mac
{

/**
 * @brief Estimates how fast a transfer moves, from successive completed-unit readings.
 *
 * The system's progress never reports throughput or time left, so they are computed here. The speed is smoothed over
 * a few seconds so a single slow or fast reading doesn't make the "time left" jump. When the completed count goes
 * down (a retry starts again from 0), the estimate starts over.
 */
class SyncSpeedEstimator
{
public:
    using Clock = std::chrono::steady_clock;

    /// Records that @p completedUnits were done at @p now.
    void addReading(qint64 completedUnits, Clock::time_point now);
    /// Units per second, or nothing until enough time has been measured. 0 while the transfer is stalled.
    [[nodiscard]] std::optional<double> unitsPerSecond(Clock::time_point now) const;
    /// Forgets all readings.
    void reset();

private:
    std::optional<Clock::time_point> _lastReadingTime;
    Clock::time_point _lastProgressTime;
    qint64 _lastUnits = 0;
    double _rate = 0.0;
    std::chrono::duration<double> _measured{0.0};
};

} // namespace OCC::Mac
