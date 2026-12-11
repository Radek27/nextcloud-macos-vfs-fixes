/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>
#include <QVariantList>

class QQuickImageProvider;

namespace OCC
{

/**
 * @brief The apps that can open a local file, for an "Open With" menu like Finder's
 *
 * Each entry is a map with "name", "path" (the app bundle) and "isDefault". The default app comes first,
 * the others follow sorted by name. Empty on platforms without support and when the file does not exist.
 * @ingroup gui
 */
QVariantList appsForOpeningFile(const QString &localPath);

/**
 * @brief Open a local file with the given app; with an empty appPath, let the user choose an app first
 * @ingroup gui
 */
void openFileWithApp(const QString &localPath, const QString &appPath);

/**
 * @brief Image provider "appicon": image://appicon/<app bundle path> gives the app's icon
 *
 * nullptr on platforms without support.
 * @ingroup gui
 */
QQuickImageProvider *createAppIconProvider();

}
