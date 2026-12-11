/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncspeedestimator.h"

#include <cmath>

namespace OCC::Mac
{

namespace
{

using namespace std::chrono_literals;

// How long older readings still count: about the last 5 s weigh most.
constexpr std::chrono::duration<double> smoothingTime = 5s;
// No speed is shown before this much has been measured; the first readings are too noisy.
constexpr std::chrono::duration<double> minimumMeasuredTime = 2s;
// Without progress for this long the transfer counts as stalled.
constexpr auto stallTime = 10s;

} // namespace

void SyncSpeedEstimator::addReading(const qint64 completedUnits, const Clock::time_point now)
{
    if (!_lastReadingTime || completedUnits < _lastUnits || now < *_lastReadingTime) {
        reset();
        _lastReadingTime = now;
        _lastProgressTime = now;
        _lastUnits = completedUnits;
        return;
    }

    const std::chrono::duration<double> elapsed = now - *_lastReadingTime;
    if (elapsed.count() <= 0.0) {
        // Same moment: keep the newest count, it is measured with the next reading.
        if (completedUnits > _lastUnits) {
            _lastProgressTime = now;
        }
        return;
    }

    const auto instantRate = static_cast<double>(completedUnits - _lastUnits) / elapsed.count();
    if (_measured.count() <= 0.0) {
        _rate = instantRate;
    } else {
        // Exponential smoothing that weighs each reading by the time it covers, so uneven reading intervals are fine.
        const auto weight = 1.0 - std::exp(-elapsed / smoothingTime);
        _rate += weight * (instantRate - _rate);
    }
    _measured += elapsed;

    if (completedUnits > _lastUnits) {
        _lastProgressTime = now;
    }
    _lastReadingTime = now;
    _lastUnits = completedUnits;
}

std::optional<double> SyncSpeedEstimator::unitsPerSecond(const Clock::time_point now) const
{
    if (!_lastReadingTime || _measured < minimumMeasuredTime) {
        return std::nullopt;
    }
    if (now - _lastProgressTime > stallTime || _rate <= 0.0) {
        return 0.0;
    }
    return _rate;
}

void SyncSpeedEstimator::reset()
{
    _lastReadingTime.reset();
    _lastProgressTime = {};
    _lastUnits = 0;
    _rate = 0.0;
    _measured = std::chrono::duration<double>{0.0};
}

} // namespace OCC::Mac
