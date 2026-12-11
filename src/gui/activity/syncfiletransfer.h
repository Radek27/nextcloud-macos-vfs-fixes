/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QByteArray>
#include <QList>
#include <QString>

#include <optional>

namespace OCC
{

/**
 * @brief One file the File Provider extension is uploading or downloading right now.
 *
 * The extension sends the full list of these as JSON (AppProtocol `reportTransfers:forDomainIdentifier:`); the
 * Activities window shows a row with progress for each. See knowledge/plan-sync-progress-d.md.
 */
struct SyncFileTransfer {
    QString identifier;
    /// Path relative to the domain root, including the file name.
    QString relativePath;
    QString fileName;
    bool upload = false;
    qint64 completedBytes = 0;
    /// 0 while the size is not known yet.
    qint64 totalBytes = 0;

    bool operator==(const SyncFileTransfer &other) const = default;

    /// Parses the extension's JSON array. Entries without an identifier are skipped; std::nullopt when it is not a JSON array.
    [[nodiscard]] static std::optional<QList<SyncFileTransfer>> listFromJson(const QByteArray &json);
};

} // namespace OCC
