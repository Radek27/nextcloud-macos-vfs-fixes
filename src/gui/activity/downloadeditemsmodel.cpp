/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "downloadeditemsmodel.h"

#include "activitylistmodel.h"
#include "common/utility.h"
#include "guiutility.h"
#include "openfilemanager.h"
#include "openwith.h"
#include "systray.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "account.h"
#include "accountmanager.h"
#include "accountstate.h"
#include "gui/macOS/fileprovidersettingscontroller.h"
#include "gui/macOS/fileproviderutils.h"
#include "gui/macOS/materialiseditems.h"
#endif

#include <QClipboard>
#include <QDesktopServices>
#include <QDir>
#include <QFileInfo>
#include <QGuiApplication>
#include <QLoggingCategory>
#include <QPointer>
#include <QUrl>

#include <algorithm>

using namespace Qt::StringLiterals;

namespace OCC
{

Q_LOGGING_CATEGORY(lcDownloadedItemsModel, "nextcloud.gui.activity.downloadeditems", QtInfoMsg)

DownloadedItemsModel::DownloadedItemsModel(QObject *parent)
    : QAbstractListModel(parent)
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    _removeDownload = [](const QString &localPath) {
        return Mac::FileProviderUtils::evictItem(localPath);
    };
#else
    _removeDownload = [](const QString &) {
        return false;
    };
#endif
}

int DownloadedItemsModel::rowCount(const QModelIndex &parent) const
{
    return parent.isValid() ? 0 : static_cast<int>(_rows.size());
}

QVariant DownloadedItemsModel::data(const QModelIndex &index, const int role) const
{
    if (!checkIndex(index, CheckIndexOption::IndexIsValid | CheckIndexOption::ParentIsInvalid)) {
        return {};
    }

    const auto &row = _rows.at(index.row());
    const auto &accountFiles = _accounts.at(row.accountIndex);
    const auto &file = accountFiles.files.at(row.fileIndex);

    switch (role) {
    case Qt::DisplayRole:
    case FileNameRole:
        return QFileInfo(file.relativePath).fileName();
    case ParentPathRole:
        return parentPathText(file.relativePath);
    case LocalPathRole:
        return file.localPath;
    case SizeRole:
        return file.size;
    case SizeTextRole:
        return Utility::octetsToString(file.size);
    case ModifiedTextRole: {
        const auto when = ActivityListModel::relativeTimeText(file.modified);
        //: %1 is when the file was last changed, such as "5 min ago", "3 days ago" or "2 Oct 2026"
        return when.isEmpty() ? QString() : tr("Changed %1").arg(when);
    }
    case AccountIdRole:
        return accountFiles.account.id;
    case AccountSectionRole:
        return QStringList{accountFiles.account.name, accountFiles.account.server, Utility::octetsToString(accountFiles.totalBytes)}.join(u" · "_s);
    default:
        return {};
    }
}

QHash<int, QByteArray> DownloadedItemsModel::roleNames() const
{
    return {
        {FileNameRole, "fileName"},
        {ParentPathRole, "parentPath"},
        {LocalPathRole, "localPath"},
        {SizeRole, "size"},
        {SizeTextRole, "sizeText"},
        {ModifiedTextRole, "modifiedText"},
        {AccountIdRole, "accountId"},
        {AccountSectionRole, "accountSection"},
    };
}

QString DownloadedItemsModel::currentAccountId() const
{
    return _currentAccountId;
}

void DownloadedItemsModel::setCurrentAccountId(const QString &accountId)
{
    if (_currentAccountId == accountId) {
        return;
    }
    _currentAccountId = accountId;
    Q_EMIT currentAccountIdChanged();
    rebuildRows();
}

bool DownloadedItemsModel::allAccounts() const
{
    return _allAccounts;
}

void DownloadedItemsModel::setAllAccounts(const bool allAccounts)
{
    if (_allAccounts == allAccounts) {
        return;
    }
    _allAccounts = allAccounts;
    Q_EMIT allAccountsChanged();
    rebuildRows();
}

QString DownloadedItemsModel::searchText() const
{
    return _searchText;
}

void DownloadedItemsModel::setSearchText(const QString &searchText)
{
    if (_searchText == searchText) {
        return;
    }
    _searchText = searchText;
    Q_EMIT searchTextChanged();
    rebuildRows();
}

int DownloadedItemsModel::fileCount() const
{
    return static_cast<int>(_rows.size());
}

qint64 DownloadedItemsModel::totalBytes() const
{
    auto total = qint64{0};
    for (const auto &row : _rows) {
        total += _accounts.at(row.accountIndex).files.at(row.fileIndex).size;
    }
    return total;
}

QString DownloadedItemsModel::totalText() const
{
    return Utility::octetsToString(totalBytes());
}

int DownloadedItemsModel::accountCount() const
{
    return static_cast<int>(_accounts.size());
}

bool DownloadedItemsModel::loading() const
{
    return _pendingFetches > 0;
}

QString DownloadedItemsModel::errorText() const
{
    return _errorText;
}

DownloadedItemsModel::SortKey DownloadedItemsModel::sortKey() const
{
    return _sortKey;
}

void DownloadedItemsModel::setSortKey(const SortKey sortKey)
{
    const auto sortAscending = sortKey == SortByName;
    if (_sortKey == sortKey && _sortAscending == sortAscending) {
        return;
    }
    _sortKey = sortKey;
    _sortAscending = sortAscending;
    rebuildRows();
    Q_EMIT sortChanged();
}

bool DownloadedItemsModel::sortAscending() const
{
    return _sortAscending;
}

void DownloadedItemsModel::setSortAscending(const bool sortAscending)
{
    if (_sortAscending == sortAscending) {
        return;
    }
    _sortAscending = sortAscending;
    rebuildRows();
    Q_EMIT sortChanged();
}

void DownloadedItemsModel::setAccountFiles(const AccountInfo &account, const QVector<File> &files)
{
    AccountFiles accountFiles{account, files, 0};
    for (const auto &file : std::as_const(accountFiles.files)) {
        accountFiles.totalBytes += file.size;
    }

    const auto existing = std::find_if(_accounts.begin(), _accounts.end(), [&account](const AccountFiles &candidate) {
        return candidate.account.id == account.id;
    });
    if (existing != _accounts.end()) {
        *existing = accountFiles;
    } else {
        _accounts.append(accountFiles);
    }

    std::stable_sort(_accounts.begin(), _accounts.end(), [](const AccountFiles &left, const AccountFiles &right) {
        return left.account.name.localeAwareCompare(right.account.name) < 0;
    });
    rebuildRows();
}

void DownloadedItemsModel::keepOnlyAccounts(const QStringList &accountIds)
{
    const auto removed = std::remove_if(_accounts.begin(), _accounts.end(), [&accountIds](const AccountFiles &accountFiles) {
        return !accountIds.contains(accountFiles.account.id);
    });
    if (removed == _accounts.end()) {
        return;
    }
    _accounts.erase(removed, _accounts.end());
    rebuildRows();
}

void DownloadedItemsModel::setRemoveDownloadFunction(std::function<bool(const QString &)> removeDownload)
{
    _removeDownload = std::move(removeDownload);
}

QString DownloadedItemsModel::parentPathText(const QString &relativePath)
{
    auto folders = relativePath.split(u'/', Qt::SkipEmptyParts);
    if (!folders.isEmpty()) {
        folders.removeLast();
    }
    return folders.join(u" › "_s);
}

void DownloadedItemsModel::refresh()
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (loading()) {
        return;
    }

    const auto settingsController = Mac::FileProviderSettingsController::instance();
    QStringList fileProviderAccountIds;
    QVector<std::pair<AccountInfo, QString>> toFetch;
    for (const auto &accountState : AccountManager::instance()->accounts()) {
        const auto account = accountState ? accountState->account() : AccountPtr();
        if (!account || !settingsController->vfsEnabledForAccount(account->userIdAtHostWithPort())) {
            continue;
        }
        const auto domainIdentifier = account->fileProviderDomainIdentifier();
        if (domainIdentifier.isEmpty()) {
            continue;
        }
        fileProviderAccountIds.append(account->id());
        toFetch.append({AccountInfo{account->id(), account->prettyName(), account->url().host(), domainIdentifier}, domainIdentifier});
    }

    keepOnlyAccounts(fileProviderAccountIds);
    setErrorText({});
    if (toFetch.isEmpty()) {
        return;
    }

    _pendingFetches = static_cast<int>(toFetch.size());
    Q_EMIT loadingChanged();

    const QPointer<DownloadedItemsModel> self = this;
    for (const auto &[accountInfo, domainIdentifier] : std::as_const(toFetch)) {
        Mac::MaterialisedItems::fetchDownloadedFiles(domainIdentifier, [self, accountInfo](const Mac::MaterialisedItems::Result &result) {
            if (!self) {
                return;
            }
            if (!result.error.isEmpty()) {
                qCWarning(lcDownloadedItemsModel) << "Could not list all downloaded files of" << accountInfo.name << result.error;
                //: %1 is the account name, %2 is the reason given by macOS
                self->setErrorText(tr("Could not list all downloaded files of %1: %2").arg(accountInfo.name, result.error));
            }

            QVector<File> files;
            files.reserve(result.files.size());
            for (const auto &downloaded : result.files) {
                files.append(File{downloaded.relativePath, downloaded.localPath, downloaded.size, downloaded.modified, downloaded.identifier});
            }
            self->setAccountFiles(accountInfo, files);
            self->fetchFinished();
        });
    }
#endif
}

void DownloadedItemsModel::openFile(const int row) const
{
    if (const auto file = fileAt(row)) {
        QDesktopServices::openUrl(QUrl::fromLocalFile(file->localPath));
    }
}

QVariantList DownloadedItemsModel::openWithApps(const int row) const
{
    if (const auto file = fileAt(row)) {
        return appsForOpeningFile(file->localPath);
    }
    return {};
}

void DownloadedItemsModel::openFileWith(const int row, const QString &appPath) const
{
    if (const auto file = fileAt(row)) {
        openFileWithApp(file->localPath, appPath);
    }
}

void DownloadedItemsModel::showInFinder(const int row) const
{
    if (const auto file = fileAt(row)) {
        showInFileManager(file->localPath);
    }
}

void DownloadedItemsModel::removeDownload(const int row)
{
    const auto file = fileAt(row);
    if (!file) {
        return;
    }

    const auto localPath = file->localPath;
    if (!_removeDownload || !_removeDownload(localPath)) {
        //: %1 is the file name
        setErrorText(tr("Could not remove the download of %1.").arg(QFileInfo(localPath).fileName()));
        return;
    }

    const auto [accountIndex, fileIndex] = _rows.at(row);
    auto &accountFiles = _accounts[accountIndex];
    accountFiles.totalBytes -= accountFiles.files.at(fileIndex).size;
    accountFiles.files.removeAt(fileIndex);
    rebuildRows();
}

void DownloadedItemsModel::rebuildRows()
{
    // The current account comes first, the others keep their order by name.
    QVector<int> accountOrder;
    for (auto index = 0; index < _accounts.size(); ++index) {
        const auto isCurrent = _accounts.at(index).account.id == _currentAccountId;
        if (!_allAccounts && !isCurrent) {
            continue;
        }
        if (isCurrent) {
            accountOrder.prepend(index);
        } else {
            accountOrder.append(index);
        }
    }

    beginResetModel();
    _rows.clear();
    for (const auto accountIndex : std::as_const(accountOrder)) {
        const auto &files = _accounts.at(accountIndex).files;
        const auto accountStart = _rows.size();
        for (auto fileIndex = 0; fileIndex < files.size(); ++fileIndex) {
            if (!_searchText.isEmpty() && !QFileInfo(files.at(fileIndex).relativePath).fileName().contains(_searchText, Qt::CaseInsensitive)) {
                continue;
            }
            _rows.append(Row{accountIndex, fileIndex});
        }
        std::stable_sort(_rows.begin() + accountStart, _rows.end(), [this, &files](const Row &left, const Row &right) {
            return fileLessThan(files.at(left.fileIndex), files.at(right.fileIndex));
        });
    }
    endResetModel();
    Q_EMIT summaryChanged();
}

bool DownloadedItemsModel::fileLessThan(const File &left, const File &right) const
{
    // Ties keep a stable order: by path, A to Z, whatever the direction.
    const auto pathOrder = left.relativePath.localeAwareCompare(right.relativePath);
    auto order = 0;
    switch (_sortKey) {
    case SortBySize:
        order = left.size < right.size ? -1 : (left.size > right.size ? 1 : 0);
        break;
    case SortByName:
        order = QFileInfo(left.relativePath).fileName().localeAwareCompare(QFileInfo(right.relativePath).fileName());
        break;
    case SortByModified:
        order = left.modified < right.modified ? -1 : (left.modified > right.modified ? 1 : 0);
        break;
    }
    if (order == 0) {
        return pathOrder < 0;
    }
    return _sortAscending ? order < 0 : order > 0;
}

void DownloadedItemsModel::fetchFinished()
{
    if (_pendingFetches == 0) {
        return;
    }
    if (--_pendingFetches == 0) {
        Q_EMIT loadingChanged();
    }
}

void DownloadedItemsModel::setErrorText(const QString &errorText)
{
    if (_errorText == errorText) {
        return;
    }
    _errorText = errorText;
    Q_EMIT errorTextChanged();
}

const DownloadedItemsModel::File *DownloadedItemsModel::fileAt(const int row) const
{
    if (row < 0 || row >= _rows.size()) {
        qCWarning(lcDownloadedItemsModel) << "Invalid row" << row << "/ row count:" << _rows.size();
        return nullptr;
    }
    const auto &[accountIndex, fileIndex] = _rows.at(row);
    return &_accounts.at(accountIndex).files.at(fileIndex);
}

const DownloadedItemsModel::AccountInfo *DownloadedItemsModel::accountAt(const int row) const
{
    if (row < 0 || row >= _rows.size()) {
        return nullptr;
    }
    return &_accounts.at(_rows.at(row).accountIndex).account;
}

namespace
{
/// "00000123ocabcdef" → "123": the id up to the first non-digit, as SyncJournalFileRecord::numericFileId() does.
QString numericFileId(const QString &identifier)
{
    qsizetype end = 0;
    while (end < identifier.size() && identifier.at(end).isDigit()) {
        ++end;
    }
    const auto id = identifier.left(end).toLongLong();
    return id > 0 ? QString::number(id) : QString();
}

AccountPtr accountForDomain(const QString &domainIdentifier)
{
    if (domainIdentifier.isEmpty()) {
        return {};
    }
    const auto accountState = AccountManager::instance()->accountFromFileProviderDomainIdentifier(domainIdentifier);
    return accountState ? accountState->account() : AccountPtr();
}
}

QUrl DownloadedItemsModel::serverLink(const int row) const
{
    const auto file = fileAt(row);
    const auto accountInfo = accountAt(row);
    if (!file || !accountInfo) {
        return {};
    }
    const auto fileId = numericFileId(file->identifier);
    const auto account = accountForDomain(accountInfo->domainIdentifier);
    if (fileId.isEmpty() || !account) {
        return {};
    }
    return account->internalLinkUrl(fileId.toUtf8());
}

bool DownloadedItemsModel::hasServerLink(const int row) const
{
    if (row < 0 || row >= _rows.size()) {
        return false;
    }
    const auto file = fileAt(row);
    return file && !numericFileId(file->identifier).isEmpty() && accountAt(row) && !accountAt(row)->domainIdentifier.isEmpty();
}

void DownloadedItemsModel::shareFile(const int row) const
{
    const auto file = fileAt(row);
    const auto accountInfo = accountAt(row);
    if (!file || !accountInfo) {
        return;
    }
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (!accountInfo->domainIdentifier.isEmpty()) {
        Systray::instance()->slotShowFileProviderUnifiedSharingDialog(numericFileId(file->identifier),
                                                                      file->localPath,
                                                                      file->relativePath,
                                                                      accountInfo->domainIdentifier);
        return;
    }
#endif
    Systray::instance()->createShareDialog(file->localPath);
}

void DownloadedItemsModel::copyLink(const int row) const
{
    if (const auto link = serverLink(row); !link.isEmpty()) {
        QGuiApplication::clipboard()->setText(link.toString(QUrl::FullyEncoded));
    }
}

void DownloadedItemsModel::showOnServer(const int row) const
{
    if (const auto link = serverLink(row); link.isValid() && !link.isEmpty()) {
        Utility::openBrowser(link);
    }
}

void DownloadedItemsModel::showFileHistory(const int row) const
{
    // File Provider files have no local activity dialog; the web details sidebar has the Activity and Versions tabs
    if (auto link = serverLink(row); link.isValid() && !link.isEmpty()) {
        Utility::openBrowser(ActivityListModel::fileDetailsUrl(link));
    }
}

void DownloadedItemsModel::copyLocalPath(const int row) const
{
    if (const auto file = fileAt(row)) {
        QGuiApplication::clipboard()->setText(QDir::toNativeSeparators(file->localPath));
    }
}

} // namespace OCC
