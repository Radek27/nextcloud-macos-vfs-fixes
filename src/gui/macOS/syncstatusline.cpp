/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncstatusline.h"

#include "common/utility.h"

#include <QStringList>

#include <algorithm>
#include <chrono>
#include <limits>

namespace OCC::Mac
{

namespace
{

using Kind = SyncProgressSnapshot::Kind;

/// "↑ 237 MB of 1 GB" or "↓ 4 of 7 files", plus the speed when bytes are counted and it is known.
QString transferDetail(const SyncStatusLine::Transfer &transfer)
{
    const auto &snapshot = transfer.snapshot;
    const auto uploading = snapshot.kind == Kind::Uploading;
    const auto severalFiles = snapshot.totalFiles > 1 && snapshot.completedFiles >= 0;

    QString text;
    if (snapshot.countsFiles() || severalFiles) {
        const auto completed = snapshot.countsFiles() ? snapshot.completedUnits : snapshot.completedFiles;
        const auto total = snapshot.countsFiles() ? snapshot.totalUnits : snapshot.totalFiles;
        text = uploading
            //: Upload progress in the menu-bar popup. %1 = files uploaded, %2 = all files to upload. The arrow means "upload".
            ? SyncStatusLine::tr("↑ %1 of %2 files").arg(completed).arg(total)
            //: Download progress in the menu-bar popup. %1 = files downloaded, %2 = all files to download. The arrow means "download".
            : SyncStatusLine::tr("↓ %1 of %2 files").arg(completed).arg(total);
    } else {
        const auto completed = Utility::octetsToString(snapshot.completedUnits);
        const auto total = Utility::octetsToString(snapshot.totalUnits);
        text = uploading
            //: Upload progress in the menu-bar popup. %1 = size uploaded (e.g. "237 MB"), %2 = whole size. The arrow means "upload".
            ? SyncStatusLine::tr("↑ %1 of %2").arg(completed, total)
            //: Download progress in the menu-bar popup. %1 = size downloaded (e.g. "237 MB"), %2 = whole size. The arrow means "download".
            : SyncStatusLine::tr("↓ %1 of %2").arg(completed, total);
    }

    if (!snapshot.countsFiles() && transfer.unitsPerSecond && *transfer.unitsPerSecond > 0.0) {
        //: Transfer speed after the progress in the menu-bar popup. %1 = progress, %2 = size (e.g. "1.2 MB").
        text = SyncStatusLine::tr("%1 (%2/s)").arg(text, Utility::octetsToString(static_cast<qint64>(*transfer.unitsPerSecond)));
    }
    return text;
}

/// Seconds until @p transfer is done, if its bytes are counted and it moves.
std::optional<double> secondsLeft(const SyncStatusLine::Transfer &transfer)
{
    const auto &snapshot = transfer.snapshot;
    if (snapshot.countsFiles() || snapshot.indeterminate || !transfer.unitsPerSecond || *transfer.unitsPerSecond <= 0.0) {
        return std::nullopt;
    }
    const auto remainingUnits = std::max<qint64>(0, snapshot.totalUnits - snapshot.completedUnits);
    return static_cast<double>(remainingUnits) / *transfer.unitsPerSecond;
}

/// How far @p snapshot is, from 0 to 1, if it can be told.
std::optional<double> fractionDone(const SyncProgressSnapshot &snapshot)
{
    if (snapshot.indeterminate || snapshot.totalUnits <= 0) {
        return std::nullopt;
    }
    return std::clamp(static_cast<double>(snapshot.completedUnits) / static_cast<double>(snapshot.totalUnits), 0.0, 1.0);
}

} // namespace

SyncStatusLine SyncStatusLine::fromTransfers(const Transfer &upload, const Transfer &download)
{
    SyncStatusLine line;
    QList<const Transfer *> active;
    for (const auto *transfer : {&upload, &download}) {
        if (transfer->snapshot.isActive()) {
            active.append(transfer);
        }
    }
    if (active.isEmpty()) {
        return line;
    }
    line.visible = true;

    qint64 remainingFiles = 0;
    QStringList details;
    std::optional<double> longestSecondsLeft;
    double fractionSum = 0.0;
    int fractionCount = 0;
    for (const auto *transfer : std::as_const(active)) {
        remainingFiles += transfer->snapshot.remainingFiles();
        details.append(transferDetail(*transfer));
        if (const auto seconds = secondsLeft(*transfer)) {
            longestSecondsLeft = std::max(longestSecondsLeft.value_or(0.0), *seconds);
        }
        if (const auto fraction = fractionDone(transfer->snapshot)) {
            fractionSum += *fraction;
            ++fractionCount;
        }
    }

    const auto fileCount = static_cast<int>(std::min<qint64>(remainingFiles, std::numeric_limits<int>::max()));
    if (active.size() > 1) {
        //: Title of the sync row in the menu-bar popup while files go both up and down. %n = files not done yet.
        line.title = tr("Syncing %n file(s)", nullptr, fileCount);
    } else if (active.constFirst()->snapshot.kind == Kind::Uploading) {
        //: Title of the sync row in the menu-bar popup. %n = files still to upload.
        line.title = tr("Uploading %n file(s)", nullptr, fileCount);
    } else {
        //: Title of the sync row in the menu-bar popup. %n = files still to download.
        line.title = tr("Downloading %n file(s)", nullptr, fileCount);
    }

    if (longestSecondsLeft) {
        const auto milliseconds = static_cast<quint64>(*longestSecondsLeft * std::milli::den);
        //: Time until the transfers in the menu-bar popup are done. %1 = a duration, e.g. "3 minutes".
        line.timeLeft = tr("%1 left").arg(Utility::durationToDescriptiveString1(milliseconds));
    }

    //: Separates the upload and the download progress in the menu-bar popup.
    line.detail = details.join(tr(" · "));
    if (fractionCount > 0) {
        line.fraction = fractionSum / fractionCount;
    }
    return line;
}

} // namespace OCC::Mac
