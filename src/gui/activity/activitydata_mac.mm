/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "activitydata.h"

#include <QHash>
#include <QMutex>

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

namespace OCC
{

bool Activity::isPackageName(const QStringView name)
{
    const auto dot = name.lastIndexOf(u'.');
    // A name that is only an extension (".app") is a hidden folder, not a package
    if (dot <= 0 || dot == name.size() - 1) {
        return false;
    }
    const auto extension = name.sliced(dot + 1).toString().toLower();

    static QMutex mutex;
    static QHash<QString, bool> packageExtensions;
    const QMutexLocker locker(&mutex);
    if (const auto known = packageExtensions.constFind(extension); known != packageExtensions.cend()) {
        return *known;
    }
    // As the File Provider presents a server folder (Item.contentType): the type macOS gives a folder with this
    // extension. Packages are what Finder shows as one file; a mere bundle (.framework) is shown as a folder.
    @autoreleasepool {
        UTType *const type = [UTType typeWithFilenameExtension:extension.toNSString() conformingToType:UTTypeDirectory];
        const auto isPackage = type != nil && [type conformsToType:UTTypePackage];
        packageExtensions.insert(extension, isPackage);
        return isPackage;
    }
}

}
