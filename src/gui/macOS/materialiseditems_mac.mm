/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "materialiseditems.h"

#include "fileproviderutils.h"

#include <QCoreApplication>
#include <QLoggingCategory>
#include <QMetaObject>
#include <QPointer>

#include <sys/stat.h>

#import <FileProvider/FileProvider.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static_assert(__has_feature(objc_arc), "Materialised items enumeration requires ARC.");

using namespace Qt::StringLiterals;

Q_LOGGING_CATEGORY(lcMaterialisedItems, "nextcloud.gui.macmaterialiseditems", QtInfoMsg)

namespace
{
// Stop waiting for a domain that never finishes its enumeration.
constexpr int64_t enumerationTimeoutSeconds = 60;
}

using OCC::Mac::MaterialisedItems::Item;

@interface NCMaterialisedItemsObserver : NSObject <NSFileProviderEnumerationObserver>
@property (nonatomic, strong) id<NSFileProviderEnumerator> enumerator;
@property (nonatomic, copy) void (^completion)(NSError *error);
- (void)finishWithError:(NSError *)error;
- (QVector<Item>)takeItems;
@end

@implementation NCMaterialisedItemsObserver {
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

namespace OCC::Mac::MaterialisedItems
{

namespace
{

/// Lists the materialised set of a domain, following every page. Blocks; call it off the main thread.
QVector<Item> enumerateMaterialisedItems(NSFileProviderManager *manager, QString *error)
{
    const auto observer = [NCMaterialisedItemsObserver new];
    observer.enumerator = [manager enumeratorForMaterializedItems];

    const auto semaphore = dispatch_semaphore_create(0);
    __block NSError *enumerationError = nil;
    observer.completion = ^(NSError *completionError) {
        enumerationError = completionError;
        dispatch_semaphore_signal(semaphore);
    };

    [observer.enumerator enumerateItemsForObserver:observer startingAtPage:NSFileProviderInitialPageSortedByName];

    const auto deadline = dispatch_time(DISPATCH_TIME_NOW, enumerationTimeoutSeconds * NSEC_PER_SEC);
    if (dispatch_semaphore_wait(semaphore, deadline) != 0) {
        // Ends the enumeration, so callbacks that arrive later are ignored.
        [observer finishWithError:nil];
        *error = u"Timed out while listing downloaded items"_s;
    } else if (enumerationError != nil) {
        *error = QString::fromNSString(enumerationError.localizedDescription);
    }
    return [observer takeItems];
}

/// Reads size and modification date from disk. Returns false for anything that isn't a regular file with local content.
bool readLocalFile(DownloadedFile &file)
{
    struct stat info{};
    if (lstat(file.localPath.toUtf8().constData(), &info) != 0 || !S_ISREG(info.st_mode) || (info.st_flags & SF_DATALESS) != 0) {
        return false;
    }
    file.size = info.st_size;
    file.modified = QDateTime::fromSecsSinceEpoch(info.st_mtimespec.tv_sec);
    return true;
}

} // namespace

QString rootContainerIdentifier()
{
    return QString::fromNSString(NSFileProviderRootContainerItemIdentifier);
}

QString trashContainerIdentifier()
{
    return QString::fromNSString(NSFileProviderTrashContainerItemIdentifier);
}

void fetchDownloadedFiles(const QString &domainIdentifier, std::function<void(const Result &)> done)
{
    // Deliver on the main thread; skip delivery if the app is already shutting down.
    const QPointer<QCoreApplication> app = QCoreApplication::instance();
    const auto deliver = [app, done](const Result &result) {
        if (!app) {
            return;
        }
        QMetaObject::invokeMethod(
            app,
            [done, result] {
                done(result);
            },
            Qt::QueuedConnection);
    };

    // A block keeps a C++ reference as a reference, so copy the identifier before this function returns.
    const auto ownedDomainIdentifier = domainIdentifier;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        Result result;
        result.domainIdentifier = ownedDomainIdentifier;

        // Both calls wait for the system, so they must not run on the main thread.
        NSFileProviderManager *const manager = FileProviderUtils::managerForDomainIdentifier(ownedDomainIdentifier);
        const auto rootPath = FileProviderUtils::accessibleDomainRootPath(ownedDomainIdentifier);
        if (manager == nil || rootPath.isEmpty()) {
            result.error = u"The File Provider domain is not available"_s;
            deliver(result);
            return;
        }

        const auto items = enumerateMaterialisedItems(manager, &result.error);
        for (const auto &relativePath : relativeFilePaths(items)) {
            DownloadedFile file;
            file.relativePath = relativePath;
            file.localPath = rootPath + relativePath;
            if (readLocalFile(file)) {
                result.files.append(file);
            }
        }

        qCInfo(lcMaterialisedItems) << "Found" << result.files.size() << "downloaded files among" << items.size() << "materialised items of domain"
                                    << ownedDomainIdentifier << "error:" << result.error;
        deliver(result);
    });
}

} // namespace OCC::Mac::MaterialisedItems
