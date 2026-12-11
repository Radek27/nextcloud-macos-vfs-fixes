/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "openwith.h"

#include <QDesktopServices>
#include <QUrl>

namespace OCC
{

QVariantList appsForOpeningFile(const QString &localPath)
{
    Q_UNUSED(localPath)
    return {};
}

void openFileWithApp(const QString &localPath, const QString &appPath)
{
    Q_UNUSED(appPath)
    QDesktopServices::openUrl(QUrl::fromLocalFile(localPath));
}

QQuickImageProvider *createAppIconProvider()
{
    return nullptr;
}

}
