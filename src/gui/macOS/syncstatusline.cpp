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

    if (!snapshot.countsFiles() && !transfer.held && !transfer.finishing && transfer.unitsPerSecond && *transfer.unitsPerSecond > 0.0) {
        //: Transfer speed after the progress in the menu-bar popup. %1 = progress, %2 = size (e.g. "1.2 MB").
        text = SyncStatusLine::tr("%1 (%2/s)").arg(text, Utility::octetsToString(static_cast<qint64>(*transfer.unitsPerSecond)));
    }
    return text;
}

/// Seconds until @p transfer is done, if its bytes are counted and it moves.
std::optional<double> secondsLeft(const SyncStatusLine::Transfer &transfer)
{
    const auto &snapshot = transfer.snapshot;
    if (snapshot.countsFiles() || snapshot.indeterminate || transfer.held || transfer.finishing || !transfer.unitsPerSecond
        || *transfer.unitsPerSecond <= 0.0) {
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
    return fromTransfers(upload, download, AccountInfo{});
}

SyncStatusLine SyncStatusLine::fromTransfers(const Transfer &upload, const Transfer &download, const AccountInfo &account)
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
    qint64 waitingFiles = 0;
    auto finishing = false;
    // Nothing moved for a while in any direction (SyncSpeedEstimator reports 0), e.g. macOS waits to retry a file.
    auto allStalled = true;
    QStringList details;
    std::optional<double> longestSecondsLeft;
    double fractionSum = 0.0;
    int fractionCount = 0;
    for (const auto *transfer : std::as_const(active)) {
        remainingFiles += transfer->snapshot.remainingFiles();
        // The system tells how many files are not done, not how many are moving. Without the extension's list one
        // file per direction is taken as moving, so this is an estimate.
        waitingFiles += std::max<qint64>(0, transfer->snapshot.remainingFiles() - 1);
        finishing = finishing || transfer->finishing;
        const auto stalled = transfer->unitsPerSecond && *transfer->unitsPerSecond <= 0.0 && !transfer->held && !transfer->finishing;
        allStalled = allStalled && stalled;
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
    // Separate strings for one file: the English text then needs no plural forms in translations/ (not edited here).
    const auto oneFile = fileCount == 1;
    if (active.size() > 1) {
        if (oneFile) {
            //: Title of the sync row in the menu-bar popup while files go both up and down, with one file left.
            line.title = tr("Syncing 1 file");
        } else {
            //: Title of the sync row in the menu-bar popup while files go both up and down. %1 = files not done yet (not 1).
            line.title = tr("Syncing %1 files").arg(fileCount);
        }
    } else if (active.constFirst()->snapshot.kind == Kind::Uploading) {
        if (oneFile) {
            //: Title of the sync row in the menu-bar popup with one file left to upload.
            line.title = tr("Uploading 1 file");
        } else {
            //: Title of the sync row in the menu-bar popup. %1 = files still to upload (not 1).
            line.title = tr("Uploading %1 files").arg(fileCount);
        }
    } else {
        if (oneFile) {
            //: Title of the sync row in the menu-bar popup with one file left to download.
            line.title = tr("Downloading 1 file");
        } else {
            //: Title of the sync row in the menu-bar popup. %1 = files still to download (not 1).
            line.title = tr("Downloading %1 files").arg(fileCount);
        }
    }

    if (finishing && !longestSecondsLeft) {
        //: Shown instead of the time left in the menu-bar popup, while the server puts uploaded files together.
        line.timeLeft = tr("Finishing…");
    } else if (allStalled) {
        //: Shown instead of the time left in the menu-bar popup, while nothing has moved for a while.
        line.timeLeft = tr("Waiting…");
    } else if (longestSecondsLeft) {
        const auto milliseconds = static_cast<quint64>(*longestSecondsLeft * std::milli::den);
        //: Time until the transfers in the menu-bar popup are done. %1 = a duration, e.g. "3 minutes".
        line.timeLeft = tr("%1 left").arg(Utility::durationToDescriptiveString1(milliseconds));
    }

    //: Separates the parts of a line in the menu-bar popup, e.g. the upload and the download progress.
    const auto separator = tr(" · ");
    line.detail = details.join(separator);

    QStringList summary;
    if (account.filesMoving) {
        waitingFiles = std::max<qint64>(0, remainingFiles - *account.filesMoving);
    }
    if (waitingFiles > 0) {
        //: Files not started yet, in the menu-bar popup. %n = number of files.
        summary.append(tr("%n waiting", nullptr, static_cast<int>(std::min<qint64>(waitingFiles, std::numeric_limits<int>::max()))));
    }
    if (account.bytesOnThisMac >= 0) {
        //: Size of the downloaded files of the account, in the menu-bar popup. %1 = a size, e.g. "151 MB".
        summary.append(tr("%1 on this Mac").arg(Utility::octetsToString(account.bytesOnThisMac)));
    }
    line.summary = summary.join(separator);
    if (account.failedItems > 0) {
        //: Items that could not be synchronized, in the menu-bar popup. %n = number of items.
        line.failed = tr("%n failed", nullptr, account.failedItems);
    }
    if (fractionCount > 0) {
        line.fraction = fractionSum / fractionCount;
    }
    return line;
}

} // namespace OCC::Mac
