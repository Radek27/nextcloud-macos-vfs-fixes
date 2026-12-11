/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>
#include <QtGlobal>

namespace OCC::Mac
{

/**
 * @brief One reading of the system's upload or download progress of a File Provider domain.
 *
 * Copied from `NSFileProviderManager globalProgressForKind:`. Values the system doesn't report are -1.
 */
struct SyncProgressSnapshot {
    enum class Kind {
        Uploading,
        Downloading,
    };

    Kind kind = Kind::Uploading;
    qint64 completedUnits = 0; ///< NSProgress completedUnitCount; what a unit is (bytes or files) is what we measure.
    qint64 totalUnits = 0;
    qint64 completedFiles = -1;
    qint64 totalFiles = -1;
    qint64 throughput = -1; ///< Bytes per second.
    qint64 secondsLeft = -1;
    bool indeterminate = false;
    bool paused = false;
    bool cancelled = false;

    /// Something is still being transferred.
    [[nodiscard]] bool isActive() const;
    /// The units are a file count, not bytes. The system counts files for folder and package downloads, and then
    /// reports the same numbers as units and as files.
    [[nodiscard]] bool countsFiles() const;
    /// Files not finished yet. 1 when something is transferred but the system gives no file count.
    [[nodiscard]] qint64 remainingFiles() const;
    /// One line for the log, e.g. "upload units 10/40 files 1/2 throughput 5 secondsLeft 6".
    [[nodiscard]] QString logText() const;

    friend bool operator==(const SyncProgressSnapshot &, const SyncProgressSnapshot &) = default;
};

} // namespace OCC::Mac
