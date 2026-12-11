/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "syncprogresssnapshot.h"

#import <Foundation/Foundation.h>

namespace OCC::Mac
{

/// Copies the current state of @p progress. Counts the system leaves unset (nil) become -1.
[[nodiscard]] SyncProgressSnapshot snapshotFromProgress(NSProgress *progress, SyncProgressSnapshot::Kind kind);

} // namespace OCC::Mac
