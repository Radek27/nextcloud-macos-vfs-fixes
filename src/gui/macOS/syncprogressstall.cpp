/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogressstall.h"

namespace OCC::Mac
{

void SyncProgressStall::addReading(const SyncProgressSnapshot &reading, const Clock::time_point now)
{
    if (!_lastChange || reading.completedUnits != _latest.completedUnits || reading.totalUnits != _latest.totalUnits
        || reading.completedFiles != _latest.completedFiles || reading.totalFiles != _latest.totalFiles || reading.cancelled != _latest.cancelled) {
        _lastChange = now;
    }
    _latest = reading;
}

bool SyncProgressStall::isStale(const Clock::time_point now, const bool extensionIdle) const
{
    return extensionIdle && _latest.isActive() && _lastChange && now - *_lastChange >= staleAfter;
}

} // namespace OCC::Mac
