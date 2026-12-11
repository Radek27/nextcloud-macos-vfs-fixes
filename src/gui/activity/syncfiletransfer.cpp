/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncfiletransfer.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

using namespace Qt::StringLiterals;

namespace OCC
{

std::optional<QList<SyncFileTransfer>> SyncFileTransfer::listFromJson(const QByteArray &json)
{
    QJsonParseError parseError;
    const auto document = QJsonDocument::fromJson(json, &parseError);
    if (parseError.error != QJsonParseError::NoError || !document.isArray()) {
        return std::nullopt;
    }

    QList<SyncFileTransfer> transfers;
    const auto array = document.array();
    for (const auto &value : array) {
        const auto object = value.toObject();
        SyncFileTransfer transfer;
        transfer.identifier = object.value("identifier"_L1).toString();
        if (transfer.identifier.isEmpty()) {
            continue;
        }
        transfer.relativePath = object.value("relativePath"_L1).toString();
        transfer.fileName = object.value("fileName"_L1).toString();
        transfer.upload = object.value("direction"_L1).toString() == "upload"_L1;
        transfer.completedBytes = std::max<qint64>(object.value("completedBytes"_L1).toInteger(), 0);
        transfer.totalBytes = std::max<qint64>(object.value("totalBytes"_L1).toInteger(), 0);
        transfers.append(transfer);
    }
    return transfers;
}

} // namespace OCC
