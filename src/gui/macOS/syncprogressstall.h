/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "syncprogresssnapshot.h"

#include <chrono>
#include <optional>

namespace OCC::Mac
{

/**
 * @brief Tells when the system's progress of one direction is stuck below 100 % for good.
 *
 * When the user deletes items (e.g. a folder) while they download, fileproviderd drops them without crediting their
 * bytes, so its global progress stays at e.g. 99.98 % and never ends (knowledge/vfs-file-provider.md). A reading counts as
 * stale when it is active, has not changed for staleAfter, and the extension moves no files.
 */
class SyncProgressStall
{
public:
    using Clock = std::chrono::steady_clock;
    static constexpr auto staleAfter = std::chrono::minutes(2);

    /// Records a reading; only a changed count restarts the wait.
    void addReading(const SyncProgressSnapshot &reading, Clock::time_point now);
    /// @p extensionIdle: the extension reports no moving files and the domain is not paused.
    [[nodiscard]] bool isStale(Clock::time_point now, bool extensionIdle) const;

private:
    SyncProgressSnapshot _latest;
    std::optional<Clock::time_point> _lastChange;
};

} // namespace OCC::Mac
