/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogresssnapshot_mac.h"

static_assert(__has_feature(objc_arc), "syncprogresssnapshot_mac requires ARC.");

namespace OCC::Mac
{

namespace
{

qint64 countOrUnset(NSNumber *number)
{
    return number != nil ? number.longLongValue : -1;
}

} // namespace

SyncProgressSnapshot snapshotFromProgress(NSProgress *progress, const SyncProgressSnapshot::Kind kind)
{
    SyncProgressSnapshot snapshot;
    snapshot.kind = kind;
    if (progress == nil) {
        return snapshot;
    }
    snapshot.completedUnits = progress.completedUnitCount;
    snapshot.totalUnits = progress.totalUnitCount;
    snapshot.completedFiles = countOrUnset(progress.fileCompletedCount);
    snapshot.totalFiles = countOrUnset(progress.fileTotalCount);
    snapshot.throughput = countOrUnset(progress.throughput);
    snapshot.secondsLeft = countOrUnset(progress.estimatedTimeRemaining);
    snapshot.indeterminate = progress.indeterminate;
    snapshot.paused = progress.paused;
    snapshot.cancelled = progress.cancelled;
    return snapshot;
}

} // namespace OCC::Mac
