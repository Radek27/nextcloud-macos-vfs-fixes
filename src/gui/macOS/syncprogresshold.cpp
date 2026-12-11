/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogresshold.h"

namespace OCC::Mac
{

namespace
{

using namespace std::chrono_literals;

// Readings climbing this long after a fall are a real restart, not a hiccup.
constexpr auto restartClimbTime = 5s;
// Held this long without any reading: show the real value again.
constexpr auto holdLimit = 2min;
// A held transfer at least this far counts as finishing.
constexpr auto finishingFraction = 0.99;

/// All bytes sent, but the files not all done yet.
bool bytesDoneFilesOpen(const SyncProgressSnapshot &snapshot)
{
    return !snapshot.countsFiles() && snapshot.totalUnits > 0 && snapshot.completedUnits >= snapshot.totalUnits && snapshot.totalFiles > 0
        && snapshot.completedFiles >= 0 && snapshot.completedFiles < snapshot.totalFiles;
}

bool nearlyDone(const SyncProgressSnapshot &snapshot)
{
    return snapshot.totalUnits > 0 && static_cast<double>(snapshot.completedUnits) >= finishingFraction * static_cast<double>(snapshot.totalUnits);
}

} // namespace

void SyncProgressHold::startTransfer(const SyncProgressSnapshot &reading)
{
    _highest = reading;
    _held = false;
    _climbingSince.reset();
}

void SyncProgressHold::addReading(const SyncProgressSnapshot &reading, const Clock::time_point now)
{
    _latest = reading;
    _lastReadingTime = now;

    if (!reading.isActive()) {
        _highest.reset();
        _held = false;
        _climbingSince.reset();
        return;
    }

    // Another total is another transfer (or the file grew while it was being written).
    if (!_highest || reading.totalUnits != _highest->totalUnits || reading.countsFiles() != _highest->countsFiles()) {
        startTransfer(reading);
        return;
    }

    if (reading.completedUnits >= _highest->completedUnits) {
        startTransfer(reading);
        return;
    }

    if (!_held) {
        _held = true;
        _climbingSince.reset();
    } else if (reading.completedUnits > _previousHeldUnits) {
        if (!_climbingSince) {
            _climbingSince = now;
        } else if (now - *_climbingSince >= restartClimbTime) {
            // A real restart from the beginning: follow it.
            startTransfer(reading);
            return;
        }
    } else {
        _climbingSince.reset();
    }
    _previousHeldUnits = reading.completedUnits;
}

SyncProgressHold::Shown SyncProgressHold::shown(const Clock::time_point now) const
{
    if (_held && _highest && now - _lastReadingTime < holdLimit) {
        // After the last chunk the system reports 0 until the server has put the file together (seen in the
        // extension log: last chunk done, 0, "File successfully uploaded in chunks" 7 s later). All bytes are sent.
        if (_latest.completedUnits == 0 && !_highest->countsFiles()) {
            auto finished = *_highest;
            finished.completedUnits = finished.totalUnits;
            return {finished, true, true};
        }
        return {*_highest, true, nearlyDone(*_highest) || bytesDoneFilesOpen(*_highest)};
    }
    return {_latest, false, bytesDoneFilesOpen(_latest)};
}

} // namespace OCC::Mac
