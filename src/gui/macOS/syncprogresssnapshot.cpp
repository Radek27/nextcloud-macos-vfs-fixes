/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncprogresssnapshot.h"

using namespace Qt::StringLiterals;

namespace OCC::Mac
{

bool SyncProgressSnapshot::isActive() const
{
    if (cancelled) {
        return false;
    }
    return completedUnits < totalUnits || (totalFiles > 0 && completedFiles >= 0 && completedFiles < totalFiles);
}

bool SyncProgressSnapshot::countsFiles() const
{
    return totalFiles > 0 && totalUnits == totalFiles;
}

qint64 SyncProgressSnapshot::remainingFiles() const
{
    if (!isActive()) {
        return 0;
    }
    if (totalFiles >= 0 && completedFiles >= 0 && completedFiles < totalFiles) {
        return totalFiles - completedFiles;
    }
    // The file count is missing, or already complete while the bytes of the last file are still moving.
    return 1;
}

QString SyncProgressSnapshot::logText() const
{
    auto text = u"%1 units %2/%3 files %4/%5 throughput %6 secondsLeft %7"_s.arg(kind == Kind::Uploading ? u"upload"_s : u"download"_s)
                    .arg(completedUnits)
                    .arg(totalUnits)
                    .arg(completedFiles)
                    .arg(totalFiles)
                    .arg(throughput)
                    .arg(secondsLeft);
    if (indeterminate) {
        text += u" indeterminate"_s;
    }
    if (paused) {
        text += u" paused"_s;
    }
    if (cancelled) {
        text += u" cancelled"_s;
    }
    return text;
}

} // namespace OCC::Mac
