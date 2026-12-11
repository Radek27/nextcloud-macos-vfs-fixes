/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "ncitemcollectingobserver.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <utility>

static_assert(__has_feature(objc_arc), "NCItemCollectingObserver requires ARC.");

using namespace Qt::StringLiterals;
using OCC::Mac::MaterialisedItems::Item;

@implementation NCItemCollectingObserver {
    QVector<Item> _items;
    BOOL _finished;
}

- (void)didEnumerateItems:(NSArray<id<NSFileProviderItem>> *)updatedItems
{
    @synchronized(self) {
        for (id<NSFileProviderItem> item in updatedItems) {
            Item entry;
            entry.identifier = QString::fromNSString(item.itemIdentifier);
            entry.parentIdentifier = QString::fromNSString(item.parentItemIdentifier);
            entry.filename = QString::fromNSString(item.filename);
            if ([item respondsToSelector:@selector(contentType)]) {
                entry.isFolder = [item.contentType conformsToType:UTTypeFolder];
            }
            _items.append(entry);
        }
    }
}

- (void)finishEnumeratingUpToPage:(NSFileProviderPage)nextPage
{
    if (nextPage == nil) {
        [self finishWithError:nil];
        return;
    }
    [self.enumerator enumerateItemsForObserver:self startingAtPage:nextPage];
}

- (void)finishEnumeratingWithError:(NSError *)error
{
    [self finishWithError:error];
}

- (void)finishWithError:(NSError *)error
{
    void (^completion)(NSError *) = nil;
    @synchronized(self) {
        if (_finished) {
            return;
        }
        _finished = YES;
        completion = self.completion;
        self.completion = nil;
    }
    [self.enumerator invalidate];
    if (completion != nil) {
        completion(error);
    }
}

- (QVector<Item>)takeItems
{
    @synchronized(self) {
        return std::exchange(_items, {});
    }
}
@end

namespace OCC::Mac
{

QVector<MaterialisedItems::Item> enumerateAllItems(id<NSFileProviderEnumerator> enumerator, const int64_t timeoutSeconds, QString *error)
{
    const auto observer = [NCItemCollectingObserver new];
    observer.enumerator = enumerator;

    const auto semaphore = dispatch_semaphore_create(0);
    __block NSError *enumerationError = nil;
    observer.completion = ^(NSError *completionError) {
        enumerationError = completionError;
        dispatch_semaphore_signal(semaphore);
    };

    [enumerator enumerateItemsForObserver:observer startingAtPage:NSFileProviderInitialPageSortedByName];

    const auto deadline = dispatch_time(DISPATCH_TIME_NOW, timeoutSeconds * NSEC_PER_SEC);
    if (dispatch_semaphore_wait(semaphore, deadline) != 0) {
        // Ends the enumeration, so callbacks that arrive later are ignored.
        [observer finishWithError:nil];
        *error = u"Timed out while listing items"_s;
    } else if (enumerationError != nil) {
        *error = QString::fromNSString(enumerationError.localizedDescription);
    }
    return [observer takeItems];
}

} // namespace OCC::Mac
