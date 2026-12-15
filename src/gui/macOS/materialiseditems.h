/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QDateTime>
#include <QString>
#include <QStringList>
#include <QVector>

#include <functional>

namespace OCC::Mac::MaterialisedItems
{

/// An item of the system's materialised set. The system only fills in these fields, not size or dates.
struct Item {
    QString identifier;
    QString parentIdentifier;
    QString filename;
    bool isFolder = false;
};

/// A file with local content in a File Provider domain.
struct DownloadedFile {
    QString relativePath; ///< Path below the domain root, starting with "/".
    QString localPath;
    QString identifier; ///< The system's item identifier; for Nextcloud the file's ocId, e.g. "00000123ocabcdef".
    qint64 size = 0;
    QDateTime modified;
};

struct Result {
    QString domainIdentifier;
    QVector<DownloadedFile> files;
    QString error;
};

/// The identifier the system uses for a domain's root folder.
QString rootContainerIdentifier();

/// The identifier the system uses for a domain's trash.
QString trashContainerIdentifier();

/**
 * @brief Builds the path below the domain root of every file in @p items.
 *
 * A materialised item's parents are materialised too, so the chain up to the root is part of the set.
 * Folders are left out, and so are files whose chain is broken or leads into the trash.
 * @return The relative paths, such as "/Pictures/photo.jpg".
 */
QStringList relativeFilePaths(const QVector<Item> &items);

struct FilePath {
    QString relativePath;
    QString identifier;
};

/// Like relativeFilePaths(), but keeps the identifier of each file.
QVector<FilePath> relativeFiles(const QVector<Item> &items);

/**
 * @brief Lists the files of a File Provider domain that have local content.
 *
 * Reads the system's materialised set (NSFileProviderManager enumeratorForMaterializedItems), then the size and
 * modification date of each file on disk. Files without local content (dataless) are left out.
 * Runs off the main thread; @p done is called once, on the main thread.
 */
void fetchDownloadedFiles(const QString &domainIdentifier, std::function<void(const Result &)> done);

} // namespace OCC::Mac::MaterialisedItems
