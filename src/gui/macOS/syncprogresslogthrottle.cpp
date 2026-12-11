/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogresslogthrottle.h"

namespace OCC::Mac
{

SyncProgressLogThrottle::SyncProgressLogThrottle(const std::chrono::milliseconds interval)
    : _interval(interval)
{
}

bool SyncProgressLogThrottle::shouldLog(const SyncProgressSnapshot &snapshot, const Clock::time_point now)
{
    ++_readings;
    const auto log =
        !_lastLogged.has_value() || snapshot.isActive() != _lastLogged->isActive() || (snapshot != *_lastLogged && now - _lastLogTime >= _interval);
    if (!log) {
        return false;
    }
    _lastLogged = snapshot;
    _lastLogTime = now;
    _readingsSinceLastLog = _readings;
    _readings = 0;
    return true;
}

int SyncProgressLogThrottle::readingsSinceLastLog() const
{
    return _readingsSinceLastLog;
}

} // namespace OCC::Mac
