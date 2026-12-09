/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "materialiseditems.h"

#include <QHash>
#include <QSet>

namespace OCC::Mac::MaterialisedItems
{

QStringList relativeFilePaths(const QVector<Item> &items)
{
    QHash<QString, const Item *> byIdentifier;
    byIdentifier.reserve(items.size());
    for (const auto &item : items) {
        byIdentifier.insert(item.identifier, &item);
    }

    const auto root = rootContainerIdentifier();
    const auto trash = trashContainerIdentifier();

    QStringList paths;
    for (const auto &item : items) {
        if (item.isFolder || item.identifier == root || item.identifier == trash) {
            continue;
        }

        auto path = QString(u'/' + item.filename);
        auto parentIdentifier = item.parentIdentifier;
        QSet<QString> visited{item.identifier};
        auto reachedRoot = false;
        while (true) {
            if (parentIdentifier == root) {
                reachedRoot = true;
                break;
            }
            const auto parent = byIdentifier.value(parentIdentifier);
            if (parent == nullptr || parentIdentifier == trash || visited.contains(parentIdentifier)) {
                break;
            }
            visited.insert(parentIdentifier);
            path.prepend(u'/' + parent->filename);
            parentIdentifier = parent->parentIdentifier;
        }

        if (reachedRoot) {
            paths.append(path);
        }
    }
    return paths;
}

} // namespace OCC::Mac::MaterialisedItems
