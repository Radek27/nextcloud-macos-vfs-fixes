/*
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>
#include <QStringList>

namespace OCC {
/**
 * @brief Open the file manager with the specified file pre-selected
 * @ingroup gui
 */
void showInFileManager(const QString &localPath);

/**
 * @brief The path itself if it exists, otherwise its nearest existing parent folder; empty if none exists.
 * @ingroup gui
 */
QString nearestExistingPath(const QString &localPath);

/**
 * @brief The arguments for "/usr/bin/open" that show @p localPath in the Finder: the item selected in its folder, or
 * the nearest existing folder when the item is gone. Empty if nothing of the path exists.
 * @ingroup gui
 */
QStringList finderArgumentsToShow(const QString &localPath);
}
