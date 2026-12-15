/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QAbstractListModel>
#include <QDateTime>
#include <QVector>

#include <functional>

namespace OCC
{

/**
 * @brief Files that are downloaded on this Mac, for the "On this Mac" view of the Activities window.
 *
 * Lists the files with local content of every account that uses the File Provider (macOS virtual files), grouped by
 * account and sorted inside each account by sortKey (biggest first by default). Accounts with classic sync folders keep all files locally and are not listed.
 * The list is only read when refresh() is called; it does not follow later changes on its own.
 */
class DownloadedItemsModel : public QAbstractListModel
{
    Q_OBJECT
    Q_PROPERTY(QString currentAccountId READ currentAccountId WRITE setCurrentAccountId NOTIFY currentAccountIdChanged)
    Q_PROPERTY(bool allAccounts READ allAccounts WRITE setAllAccounts NOTIFY allAccountsChanged)
    Q_PROPERTY(QString searchText READ searchText WRITE setSearchText NOTIFY searchTextChanged)
    Q_PROPERTY(SortKey sortKey READ sortKey WRITE setSortKey NOTIFY sortChanged)
    Q_PROPERTY(bool sortAscending READ sortAscending WRITE setSortAscending NOTIFY sortChanged)
    Q_PROPERTY(int fileCount READ fileCount NOTIFY summaryChanged)
    Q_PROPERTY(qint64 totalBytes READ totalBytes NOTIFY summaryChanged)
    Q_PROPERTY(QString totalText READ totalText NOTIFY summaryChanged)
    Q_PROPERTY(int accountCount READ accountCount NOTIFY summaryChanged)
    Q_PROPERTY(bool loading READ loading NOTIFY loadingChanged)
    Q_PROPERTY(QString errorText READ errorText NOTIFY errorTextChanged)

public:
    enum Roles {
        FileNameRole = Qt::UserRole + 1,
        ParentPathRole,
        LocalPathRole,
        SizeRole,
        SizeTextRole,
        ModifiedTextRole,
        AccountIdRole,
        AccountSectionRole, ///< "Alice · cloud.example.com · 151 MB", the heading of the account's files.
    };
    Q_ENUM(Roles)

    enum SortKey {
        SortBySize,
        SortByName,
        SortByModified,
    };
    Q_ENUM(SortKey)

    struct AccountInfo {
        QString id;
        QString name;
        QString server;
        QString domainIdentifier; ///< The File Provider domain of the account.
    };

    struct File {
        QString relativePath; ///< Path below the account's File Provider root, starting with "/".
        QString localPath;
        qint64 size = 0;
        QDateTime modified;
        QString identifier; ///< The File Provider item identifier (the file's ocId); may be empty.
    };

    explicit DownloadedItemsModel(QObject *parent = nullptr);

    [[nodiscard]] int rowCount(const QModelIndex &parent = QModelIndex()) const override;
    [[nodiscard]] QVariant data(const QModelIndex &index, int role) const override;
    [[nodiscard]] QHash<int, QByteArray> roleNames() const override;

    [[nodiscard]] QString currentAccountId() const;
    void setCurrentAccountId(const QString &accountId);
    [[nodiscard]] bool allAccounts() const;
    void setAllAccounts(bool allAccounts);
    [[nodiscard]] QString searchText() const;
    /// Shows only files whose name contains @p searchText, ignoring case.
    void setSearchText(const QString &searchText);
    [[nodiscard]] SortKey sortKey() const;
    /// Also switches to the usual direction of @p sortKey: biggest, A to Z, newest first.
    void setSortKey(SortKey sortKey);
    [[nodiscard]] bool sortAscending() const;
    void setSortAscending(bool sortAscending);
    [[nodiscard]] int fileCount() const;
    [[nodiscard]] qint64 totalBytes() const;
    [[nodiscard]] QString totalText() const;
    [[nodiscard]] int accountCount() const;
    [[nodiscard]] bool loading() const;
    [[nodiscard]] QString errorText() const;

    /// Replaces the files listed for @p account. Used by refresh() and by tests.
    void setAccountFiles(const AccountInfo &account, const QVector<File> &files);
    /// Forgets every account that is not in @p accountIds (removed accounts, File Provider turned off).
    void keepOnlyAccounts(const QStringList &accountIds);
    /// Replaces how a download is removed; the default asks macOS to evict the file. For tests.
    void setRemoveDownloadFunction(std::function<bool(const QString &localPath)> removeDownload);

    /// "Pictures › videos" for "/Pictures/videos/clip.mp4"; empty for a file in the root folder.
    [[nodiscard]] static QString parentPathText(const QString &relativePath);

public Q_SLOTS:
    /// Reads the downloaded files of every File Provider account again. Ignored while a refresh is running.
    void refresh();
    void openFile(int row) const;
    QVariantList openWithApps(int row) const;
    void openFileWith(int row, const QString &appPath) const;
    void showInFinder(int row) const;
    /// Removes the local copy of the file in @p row; the file stays on the server.
    void removeDownload(int row);
    /// Whether the file in @p row has a known server file id, needed for "Copy link" and "Show on Nextcloud".
    bool hasServerLink(int row) const;
    void shareFile(int row) const;
    void copyLink(int row) const;
    void showOnServer(int row) const;
    /// Opens the file's activity and versions; for File Provider files that is the server's web page.
    void showFileHistory(int row) const;
    void copyLocalPath(int row) const;

Q_SIGNALS:
    void currentAccountIdChanged();
    void allAccountsChanged();
    void searchTextChanged();
    void sortChanged();
    void summaryChanged();
    void loadingChanged();
    void errorTextChanged();

private:
    struct AccountFiles {
        AccountInfo account;
        QVector<File> files; ///< In the order they were read; rows are sorted in rebuildRows().
        qint64 totalBytes = 0;
    };

    struct Row {
        int accountIndex = 0;
        int fileIndex = 0;
    };

    void rebuildRows();
    [[nodiscard]] bool fileLessThan(const File &left, const File &right) const;
    void fetchFinished();
    void setErrorText(const QString &errorText);
    [[nodiscard]] const File *fileAt(int row) const;
    [[nodiscard]] const AccountInfo *accountAt(int row) const;
    /// The server's internal link (…/f/123) of the file in @p row; empty if the file id is unknown.
    [[nodiscard]] QUrl serverLink(int row) const;

    QVector<AccountFiles> _accounts;
    QVector<Row> _rows;
    QString _currentAccountId;
    bool _allAccounts = true;
    QString _searchText;
    SortKey _sortKey = SortBySize;
    bool _sortAscending = false;
    int _pendingFetches = 0;
    QString _errorText;
    std::function<bool(const QString &)> _removeDownload;
};

} // namespace OCC
