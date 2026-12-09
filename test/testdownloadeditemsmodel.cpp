/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "activity/downloadeditemsmodel.h"

#include <QAbstractItemModelTester>
#include <QSignalSpy>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

DownloadedItemsModel::File file(const QString &relativePath, const qint64 size)
{
    return DownloadedItemsModel::File{relativePath, u"/root"_s + relativePath, size, QDateTime::currentDateTime().addDays(-3)};
}

const DownloadedItemsModel::AccountInfo alice{u"a1"_s, u"Alice"_s, u"cloud.example.com"_s};
const DownloadedItemsModel::AccountInfo work{u"b2"_s, u"Work"_s, u"work.example.com"_s};

QStringList fileNames(const DownloadedItemsModel &model)
{
    QStringList names;
    for (auto row = 0; row < model.rowCount(); ++row) {
        names.append(model.data(model.index(row), DownloadedItemsModel::FileNameRole).toString());
    }
    return names;
}

} // namespace

class TestDownloadedItemsModel : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testFilesAreSortedBySizeWithinAccount()
    {
        DownloadedItemsModel model;
        QAbstractItemModelTester tester(&model);

        model.setAccountFiles(alice, {file(u"/small.txt"_s, 10), file(u"/Pictures/big.mov"_s, 3000), file(u"/mid.pdf"_s, 200)});

        QCOMPARE(fileNames(model), (QStringList{u"big.mov"_s, u"mid.pdf"_s, u"small.txt"_s}));
        QCOMPARE(model.fileCount(), 3);
        QCOMPARE(model.totalBytes(), 3210);
        QCOMPARE(model.accountCount(), 1);
    }

    void testSortKeysAndDirection()
    {
        DownloadedItemsModel model;
        QAbstractItemModelTester tester(&model);
        const auto now = QDateTime::currentDateTime();
        model.setAccountFiles(alice,
                              {
                                  DownloadedItemsModel::File{u"/b.txt"_s, u"/root/b.txt"_s, 300, now.addDays(-1)},
                                  DownloadedItemsModel::File{u"/Z/a.txt"_s, u"/root/Z/a.txt"_s, 100, now.addDays(-5)},
                                  DownloadedItemsModel::File{u"/c.txt"_s, u"/root/c.txt"_s, 200, now},
                              });
        QSignalSpy sortChanged(&model, &DownloadedItemsModel::sortChanged);

        QCOMPARE(model.sortKey(), DownloadedItemsModel::SortBySize);
        QCOMPARE(model.sortAscending(), false);
        QCOMPARE(fileNames(model), (QStringList{u"b.txt"_s, u"c.txt"_s, u"a.txt"_s}));

        model.setSortAscending(true);
        QCOMPARE(fileNames(model), (QStringList{u"a.txt"_s, u"c.txt"_s, u"b.txt"_s}));

        // Name sorts by the file name, not the folder, and starts A to Z
        model.setSortKey(DownloadedItemsModel::SortByName);
        QCOMPARE(model.sortAscending(), true);
        QCOMPARE(fileNames(model), (QStringList{u"a.txt"_s, u"b.txt"_s, u"c.txt"_s}));
        model.setSortAscending(false);
        QCOMPARE(fileNames(model), (QStringList{u"c.txt"_s, u"b.txt"_s, u"a.txt"_s}));

        // Date changed starts with the newest
        model.setSortKey(DownloadedItemsModel::SortByModified);
        QCOMPARE(model.sortAscending(), false);
        QCOMPARE(fileNames(model), (QStringList{u"c.txt"_s, u"b.txt"_s, u"a.txt"_s}));
        model.setSortAscending(true);
        QCOMPARE(fileNames(model), (QStringList{u"a.txt"_s, u"b.txt"_s, u"c.txt"_s}));

        QCOMPARE(sortChanged.count(), 5);
        model.setSortAscending(true);
        QCOMPARE(sortChanged.count(), 5);
    }

    void testSortingKeepsAccountsGrouped()
    {
        DownloadedItemsModel model;
        model.setAccountFiles(alice, {file(u"/b.txt"_s, 10), file(u"/d.txt"_s, 20)});
        model.setAccountFiles(work, {file(u"/a.txt"_s, 30), file(u"/c.txt"_s, 40)});
        model.setSortKey(DownloadedItemsModel::SortByName);

        QCOMPARE(fileNames(model), (QStringList{u"b.txt"_s, u"d.txt"_s, u"a.txt"_s, u"c.txt"_s}));
    }

    void testEqualValuesAreOrderedByPath()
    {
        DownloadedItemsModel model;
        model.setAccountFiles(alice, {file(u"/b/same.txt"_s, 10), file(u"/a/same.txt"_s, 10)});

        QCOMPARE(model.data(model.index(0), DownloadedItemsModel::ParentPathRole).toString(), u"a"_s);
        model.setSortAscending(true);
        QCOMPARE(model.data(model.index(0), DownloadedItemsModel::ParentPathRole).toString(), u"a"_s);
    }

    void testRolesDescribeTheFile()
    {
        DownloadedItemsModel model;
        model.setAccountFiles(alice, {file(u"/Pictures/videos/clip.mp4"_s, 2048)});
        const auto index = model.index(0);

        QCOMPARE(model.data(index, DownloadedItemsModel::FileNameRole).toString(), u"clip.mp4"_s);
        QCOMPARE(model.data(index, DownloadedItemsModel::ParentPathRole).toString(), u"Pictures › videos"_s);
        QCOMPARE(model.data(index, DownloadedItemsModel::LocalPathRole).toString(), u"/root/Pictures/videos/clip.mp4"_s);
        QCOMPARE(model.data(index, DownloadedItemsModel::SizeRole).toLongLong(), 2048);
        QVERIFY(!model.data(index, DownloadedItemsModel::SizeTextRole).toString().isEmpty());
        QCOMPARE(model.data(index, DownloadedItemsModel::ModifiedTextRole).toString(), u"Changed 3 days ago"_s);
        QCOMPARE(model.data(index, DownloadedItemsModel::AccountIdRole).toString(), u"a1"_s);
        QVERIFY(model.data(index, DownloadedItemsModel::AccountSectionRole).toString().startsWith(u"Alice · cloud.example.com · "_s));
        QVERIFY(!model.data(model.index(1), DownloadedItemsModel::FileNameRole).isValid());
    }

    void testParentPathText_data()
    {
        QTest::addColumn<QString>("relativePath");
        QTest::addColumn<QString>("expected");
        QTest::newRow("root") << u"/notes.txt"_s << QString();
        QTest::newRow("one folder") << u"/Documents/notes.txt"_s << u"Documents"_s;
        QTest::newRow("nested") << u"/a/b/c/notes.txt"_s << u"a › b › c"_s;
        QTest::newRow("empty") << QString() << QString();
    }

    void testParentPathText()
    {
        QFETCH(QString, relativePath);
        QFETCH(QString, expected);
        QCOMPARE(DownloadedItemsModel::parentPathText(relativePath), expected);
    }

    void testCurrentAccountComesFirstAndScopeFilters()
    {
        DownloadedItemsModel model;
        QAbstractItemModelTester tester(&model);
        model.setAccountFiles(work, {file(u"/work.doc"_s, 50)});
        model.setAccountFiles(alice, {file(u"/mine.jpg"_s, 10)});

        // Without a current account, accounts are ordered by name
        QCOMPARE(fileNames(model), (QStringList{u"mine.jpg"_s, u"work.doc"_s}));

        model.setCurrentAccountId(u"b2"_s);
        QCOMPARE(fileNames(model), (QStringList{u"work.doc"_s, u"mine.jpg"_s}));

        QSignalSpy summarySpy(&model, &DownloadedItemsModel::summaryChanged);
        model.setAllAccounts(false);
        QCOMPARE(fileNames(model), (QStringList{u"work.doc"_s}));
        QCOMPARE(model.totalBytes(), 50);
        QCOMPARE(summarySpy.count(), 1);

        model.setAllAccounts(true);
        QCOMPARE(model.fileCount(), 2);
    }

    void testThisAccountWithoutFilesIsEmpty()
    {
        DownloadedItemsModel model;
        model.setAccountFiles(work, {file(u"/work.doc"_s, 50)});
        model.setCurrentAccountId(u"a1"_s);
        model.setAllAccounts(false);
        QCOMPARE(model.rowCount(), 0);
        QCOMPARE(model.totalBytes(), 0);
    }

    void testSearchMatchesFileNamesIgnoringCase()
    {
        DownloadedItemsModel model;
        QAbstractItemModelTester tester(&model);
        model.setAccountFiles(alice, {file(u"/Video/Holiday.MOV"_s, 30), file(u"/holiday/notes.txt"_s, 20), file(u"/other.txt"_s, 10)});

        model.setSearchText(u"holiday"_s);
        // Only the file name counts, not the folder it is in
        QCOMPARE(fileNames(model), (QStringList{u"Holiday.MOV"_s}));
        QCOMPARE(model.totalBytes(), 30);

        model.setSearchText(u"nothing"_s);
        QCOMPARE(model.rowCount(), 0);

        model.setSearchText(QString());
        QCOMPARE(model.rowCount(), 3);
    }

    void testReplacingAccountFilesKeepsOneEntryPerAccount()
    {
        DownloadedItemsModel model;
        model.setAccountFiles(alice, {file(u"/old.txt"_s, 10)});
        model.setAccountFiles(alice, {file(u"/new.txt"_s, 20)});

        QCOMPARE(model.accountCount(), 1);
        QCOMPARE(fileNames(model), (QStringList{u"new.txt"_s}));
    }

    void testKeepOnlyAccountsForgetsOthers()
    {
        DownloadedItemsModel model;
        model.setAccountFiles(alice, {file(u"/mine.jpg"_s, 10)});
        model.setAccountFiles(work, {file(u"/work.doc"_s, 50)});

        model.keepOnlyAccounts({u"a1"_s});
        QCOMPARE(model.accountCount(), 1);
        QCOMPARE(fileNames(model), (QStringList{u"mine.jpg"_s}));

        model.keepOnlyAccounts({});
        QCOMPARE(model.accountCount(), 0);
        QCOMPARE(model.rowCount(), 0);
    }

    void testRemoveDownloadRemovesRowAndUpdatesTotals()
    {
        DownloadedItemsModel model;
        QAbstractItemModelTester tester(&model);
        QStringList removedPaths;
        model.setRemoveDownloadFunction([&removedPaths](const QString &localPath) {
            removedPaths.append(localPath);
            return true;
        });
        model.setAccountFiles(alice, {file(u"/a.txt"_s, 100), file(u"/b.txt"_s, 50)});

        model.removeDownload(0);

        QCOMPARE(removedPaths, (QStringList{u"/root/a.txt"_s}));
        QCOMPARE(fileNames(model), (QStringList{u"b.txt"_s}));
        QCOMPARE(model.totalBytes(), 50);
        QVERIFY(model.data(model.index(0), DownloadedItemsModel::AccountSectionRole).toString().endsWith(model.totalText()));
        QVERIFY(model.errorText().isEmpty());
    }

    void testFailedRemoveDownloadKeepsRowAndReportsError()
    {
        DownloadedItemsModel model;
        model.setRemoveDownloadFunction([](const QString &) {
            return false;
        });
        model.setAccountFiles(alice, {file(u"/a.txt"_s, 100)});
        QSignalSpy errorSpy(&model, &DownloadedItemsModel::errorTextChanged);

        model.removeDownload(0);

        QCOMPARE(model.rowCount(), 1);
        QCOMPARE(errorSpy.count(), 1);
        QCOMPARE(model.errorText(), u"Could not remove the download of a.txt."_s);
    }

    void testInvalidRowsAreIgnored()
    {
        DownloadedItemsModel model;
        auto calls = 0;
        model.setRemoveDownloadFunction([&calls](const QString &) {
            ++calls;
            return true;
        });
        model.setAccountFiles(alice, {file(u"/a.txt"_s, 100)});

        model.removeDownload(-1);
        model.removeDownload(1);
        model.openFile(5);
        model.showInFinder(-2);

        QCOMPARE(calls, 0);
        QCOMPARE(model.rowCount(), 1);
    }
};

QTEST_GUILESS_MAIN(TestDownloadedItemsModel)
#include "testdownloadeditemsmodel.moc"
