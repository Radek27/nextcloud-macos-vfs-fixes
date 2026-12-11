/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "syncfiletransfersmodel.h"

#include "common/utility.h"

#include <QSet>

using namespace Qt::StringLiterals;

namespace OCC
{

int SyncFileTransfersModel::rowCount(const QModelIndex &parent) const
{
    return parent.isValid() ? 0 : static_cast<int>(_transfers.size());
}

QVariant SyncFileTransfersModel::data(const QModelIndex &index, const int role) const
{
    if (!checkIndex(index, CheckIndexOption::IndexIsValid | CheckIndexOption::ParentIsInvalid)) {
        return {};
    }
    const auto &transfer = _transfers.at(index.row());
    switch (role) {
    case Qt::DisplayRole:
    case FileNameRole:
        return transfer.fileName;
    case FolderRole: {
        const auto slash = transfer.relativePath.lastIndexOf(u'/');
        return slash > 0 ? transfer.relativePath.left(slash) : QString();
    }
    case UploadRole:
        return transfer.upload;
    case FractionRole:
        if (transfer.totalBytes <= 0) {
            return -1.0;
        }
        return std::min(1.0, static_cast<double>(transfer.completedBytes) / static_cast<double>(transfer.totalBytes));
    case DetailRole:
        if (transfer.totalBytes <= 0) {
            return Utility::octetsToString(transfer.completedBytes);
        }
        //: Bytes moved of one file that is uploading or downloading, for example "34 MB of 100 MB". %1 = done so far, %2 = file size.
        return tr("%1 of %2").arg(Utility::octetsToString(transfer.completedBytes), Utility::octetsToString(transfer.totalBytes));
    default:
        return {};
    }
}

QHash<int, QByteArray> SyncFileTransfersModel::roleNames() const
{
    return {
        {FileNameRole, "fileName"_ba},
        {FolderRole, "folder"_ba},
        {UploadRole, "upload"_ba},
        {FractionRole, "fraction"_ba},
        {DetailRole, "detail"_ba},
    };
}

int SyncFileTransfersModel::count() const
{
    return static_cast<int>(_transfers.size());
}

const QList<SyncFileTransfer> &SyncFileTransfersModel::transfers() const
{
    return _transfers;
}

void SyncFileTransfersModel::setTransfers(const QList<SyncFileTransfer> &transfers)
{
    const auto oldCount = count();

    QSet<QString> wanted;
    for (const auto &transfer : transfers) {
        wanted.insert(transfer.identifier);
    }
    for (auto row = count() - 1; row >= 0; --row) {
        if (!wanted.contains(_transfers.at(row).identifier)) {
            beginRemoveRows({}, row, row);
            _transfers.removeAt(row);
            endRemoveRows();
        }
    }

    // What is left keeps the extension's order (oldest first), so new rows go in between.
    for (auto row = 0; row < transfers.size(); ++row) {
        const auto &transfer = transfers.at(row);
        if (row < _transfers.size() && _transfers.at(row).identifier == transfer.identifier) {
            if (_transfers.at(row) != transfer) {
                _transfers[row] = transfer;
                Q_EMIT dataChanged(index(row), index(row));
            }
            continue;
        }
        beginInsertRows({}, row, row);
        _transfers.insert(row, transfer);
        endInsertRows();
    }

    // Left over only when the order changed: rows that were moved down are now listed twice.
    if (_transfers.size() > transfers.size()) {
        beginRemoveRows({}, static_cast<int>(transfers.size()), count() - 1);
        _transfers.resize(transfers.size());
        endRemoveRows();
    }

    if (count() != oldCount) {
        Q_EMIT countChanged();
    }
}

} // namespace OCC
