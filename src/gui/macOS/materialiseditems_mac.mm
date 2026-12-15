/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "materialiseditems.h"

#include "fileproviderutils.h"
#include "ncitemcollectingobserver.h"

#include <QCoreApplication>
#include <QLoggingCategory>
#include <QMetaObject>
#include <QPointer>

#include <sys/stat.h>

#import <FileProvider/FileProvider.h>

static_assert(__has_feature(objc_arc), "Materialised items enumeration requires ARC.");

using namespace Qt::StringLiterals;

Q_LOGGING_CATEGORY(lcMaterialisedItems, "nextcloud.gui.macmaterialiseditems", QtInfoMsg)

namespace
{
// Stop waiting for a domain that never finishes its enumeration.
constexpr int64_t enumerationTimeoutSeconds = 60;
}

namespace OCC::Mac::MaterialisedItems
{

namespace
{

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

        const auto items = enumerateAllItems([manager enumeratorForMaterializedItems], enumerationTimeoutSeconds, &result.error);
        for (const auto &[relativePath, identifier] : relativeFiles(items)) {
            DownloadedFile file;
            file.relativePath = relativePath;
            file.localPath = rootPath + relativePath;
            file.identifier = identifier;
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
