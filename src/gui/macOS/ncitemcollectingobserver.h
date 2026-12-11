/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "materialiseditems.h"

#include <QString>
#include <QVector>

#import <FileProvider/FileProvider.h>

/// Collects every item of a File Provider enumeration, following all pages.
@interface NCItemCollectingObserver : NSObject <NSFileProviderEnumerationObserver>
@property (nonatomic, strong) id<NSFileProviderEnumerator> enumerator;
@property (nonatomic, copy) void (^completion)(NSError *error);
/// Ends the enumeration once; later callbacks are ignored.
- (void)finishWithError:(NSError *)error;
- (QVector<OCC::Mac::MaterialisedItems::Item>)takeItems;
@end

namespace OCC::Mac
{

/**
 * Lists every item of @p enumerator, following all pages, and invalidates it.
 * Blocks until the enumeration ends or @p timeoutSeconds pass; call it off the main thread.
 * On failure @p error gets a description and the items found so far are returned.
 */
QVector<MaterialisedItems::Item> enumerateAllItems(id<NSFileProviderEnumerator> enumerator, int64_t timeoutSeconds, QString *error);

} // namespace OCC::Mac
