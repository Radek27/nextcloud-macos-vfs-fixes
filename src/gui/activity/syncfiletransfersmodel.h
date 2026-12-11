/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "syncfiletransfer.h"

#include <QAbstractListModel>

namespace OCC
{

/**
 * @brief The files of one account that are uploading or downloading right now, one row each, for the Activities window.
 *
 * setTransfers() keeps rows that stay in the list, so the view only updates the numbers of a running transfer.
 */
class SyncFileTransfersModel : public QAbstractListModel
{
    Q_OBJECT
    Q_PROPERTY(int count READ count NOTIFY countChanged)

public:
    enum Roles {
        FileNameRole = Qt::UserRole + 1,
        FolderRole,
        UploadRole,
        FractionRole,
        DetailRole,
    };
    Q_ENUM(Roles)

    using QAbstractListModel::QAbstractListModel;

    [[nodiscard]] int rowCount(const QModelIndex &parent = QModelIndex()) const override;
    [[nodiscard]] QVariant data(const QModelIndex &index, int role) const override;
    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    [[nodiscard]] int count() const;
    [[nodiscard]] const QList<SyncFileTransfer> &transfers() const;
    /// Replaces the list; rows with the same identifier stay and only change their numbers.
    void setTransfers(const QList<SyncFileTransfer> &transfers);

Q_SIGNALS:
    void countChanged();

private:
    QList<SyncFileTransfer> _transfers;
};

} // namespace OCC
