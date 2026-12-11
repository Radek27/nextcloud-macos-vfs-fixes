/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/activity/syncfiletransfer.h"
#include "gui/activity/syncfiletransfersmodel.h"

#include <QAbstractItemModelTester>
#include <QSignalSpy>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

SyncFileTransfer transfer(const QString &identifier, const qint64 completed = 0, const qint64 total = 0)
{
    SyncFileTransfer result;
    result.identifier = identifier;
    result.relativePath = u"Folder/"_s + identifier;
    result.fileName = identifier;
    result.upload = true;
    result.completedBytes = completed;
    result.totalBytes = total;
    return result;
}

QStringList identifiers(const SyncFileTransfersModel &model)
{
    QStringList result;
    for (const auto &entry : model.transfers()) {
        result.append(entry.identifier);
    }
    return result;
}

} // namespace

class TestSyncFileTransfers : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testParse()
    {
        const auto json = R"([
            {"identifier": "1", "relativePath": "Docs/a.bin", "fileName": "a.bin", "direction": "upload", "completedBytes": 34, "totalBytes": 100},
            {"identifier": "", "relativePath": "x", "fileName": "x", "direction": "upload", "completedBytes": 0, "totalBytes": 0},
            {"identifier": "2", "relativePath": "b.bin", "fileName": "b.bin", "direction": "download", "completedBytes": -5, "totalBytes": 0}
        ])"_ba;
        const auto parsed = SyncFileTransfer::listFromJson(json);
        QVERIFY(parsed);
        QCOMPARE(parsed->size(), 2);
        QCOMPARE(parsed->at(0).identifier, u"1"_s);
        QCOMPARE(parsed->at(0).relativePath, u"Docs/a.bin"_s);
        QCOMPARE(parsed->at(0).fileName, u"a.bin"_s);
        QVERIFY(parsed->at(0).upload);
        QCOMPARE(parsed->at(0).completedBytes, 34);
        QCOMPARE(parsed->at(0).totalBytes, 100);
        QVERIFY(!parsed->at(1).upload);
        QCOMPARE(parsed->at(1).completedBytes, 0);

        QVERIFY(SyncFileTransfer::listFromJson("[]"_ba));
        QVERIFY(SyncFileTransfer::listFromJson("[]"_ba)->isEmpty());
        QVERIFY(!SyncFileTransfer::listFromJson("{}"_ba));
        QVERIFY(!SyncFileTransfer::listFromJson("not json"_ba));
    }

    void testRoles()
    {
        SyncFileTransfersModel model;
        auto known = transfer(u"a.bin"_s, 0, 100);
        auto unknown = transfer(u"b.bin"_s, 2048, 0);
        unknown.relativePath = u"b.bin"_s;
        unknown.upload = false;
        model.setTransfers({known, unknown});

        const auto first = model.index(0);
        QCOMPARE(first.data(SyncFileTransfersModel::FileNameRole).toString(), u"a.bin"_s);
        QCOMPARE(first.data(SyncFileTransfersModel::FolderRole).toString(), u"Folder"_s);
        QCOMPARE(first.data(SyncFileTransfersModel::UploadRole).toBool(), true);
        QCOMPARE(first.data(SyncFileTransfersModel::FractionRole).toDouble(), 0.0);
        QVERIFY(first.data(SyncFileTransfersModel::DetailRole).toString().contains(u" of "_s));

        const auto second = model.index(1);
        QCOMPARE(second.data(SyncFileTransfersModel::FolderRole).toString(), QString());
        QCOMPARE(second.data(SyncFileTransfersModel::UploadRole).toBool(), false);
        QCOMPARE(second.data(SyncFileTransfersModel::FractionRole).toDouble(), -1.0);
        QVERIFY(!second.data(SyncFileTransfersModel::DetailRole).toString().contains(u" of "_s));

        // More bytes than expected never shows more than a full bar.
        model.setTransfers({transfer(u"a.bin"_s, 150, 100)});
        QCOMPARE(model.index(0).data(SyncFileTransfersModel::FractionRole).toDouble(), 1.0);
    }

    void testRowsStayWhileNumbersChange()
    {
        SyncFileTransfersModel model;
        QAbstractItemModelTester tester(&model, QAbstractItemModelTester::FailureReportingMode::QtTest);
        model.setTransfers({transfer(u"a"_s, 0, 100), transfer(u"b"_s, 0, 100)});

        QSignalSpy inserted(&model, &QAbstractItemModel::rowsInserted);
        QSignalSpy removed(&model, &QAbstractItemModel::rowsRemoved);
        QSignalSpy changed(&model, &QAbstractItemModel::dataChanged);
        QSignalSpy count(&model, &SyncFileTransfersModel::countChanged);

        model.setTransfers({transfer(u"a"_s, 50, 100), transfer(u"b"_s, 0, 100)});
        QCOMPARE(inserted.count(), 0);
        QCOMPARE(removed.count(), 0);
        QCOMPARE(changed.count(), 1);
        QCOMPARE(count.count(), 0);

        // The same list again changes nothing.
        model.setTransfers({transfer(u"a"_s, 50, 100), transfer(u"b"_s, 0, 100)});
        QCOMPARE(changed.count(), 1);
    }

    void testRowsAddedAndRemoved()
    {
        SyncFileTransfersModel model;
        QAbstractItemModelTester tester(&model, QAbstractItemModelTester::FailureReportingMode::QtTest);
        QSignalSpy count(&model, &SyncFileTransfersModel::countChanged);

        model.setTransfers({transfer(u"a"_s), transfer(u"b"_s), transfer(u"c"_s)});
        QCOMPARE(identifiers(model), (QStringList{u"a"_s, u"b"_s, u"c"_s}));
        QCOMPARE(count.count(), 1);

        // "a" ends, "d" starts.
        model.setTransfers({transfer(u"b"_s), transfer(u"c"_s), transfer(u"d"_s)});
        QCOMPARE(identifiers(model), (QStringList{u"b"_s, u"c"_s, u"d"_s}));
        QCOMPARE(count.count(), 1);

        // A different order still ends up as sent.
        model.setTransfers({transfer(u"d"_s), transfer(u"b"_s)});
        QCOMPARE(identifiers(model), (QStringList{u"d"_s, u"b"_s}));
        QCOMPARE(model.rowCount(), 2);

        model.setTransfers({});
        QCOMPARE(model.rowCount(), 0);
        QCOMPARE(count.count(), 3);
    }
};

QTEST_GUILESS_MAIN(TestSyncFileTransfers)
#include "testsyncfiletransfers.moc"
