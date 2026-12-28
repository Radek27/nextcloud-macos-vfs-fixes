/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "openfilemanager.h"

#include <QDir>
#include <QFile>
#include <QTemporaryDir>
#include <QTest>

using namespace Qt::StringLiterals;

class TestOpenFileManager : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testExistingFileIsKept()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto filePath = dir.filePath(u"file.txt"_s);
        QFile file(filePath);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.close();

        QCOMPARE(OCC::nearestExistingPath(filePath), QDir::cleanPath(filePath));
    }

    void testMovedItemGivesNearestExistingFolder()
    {
        // An activity still points to Latest.app/Contents/Frameworks/Sparkle.framework after the app went to the trash.
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto folder = dir.filePath(u"BundleLive-test"_s);
        QVERIFY(QDir().mkpath(folder));

        const auto gonePath = folder + u"/Latest.app/Contents/Frameworks/Sparkle.framework"_s;
        QCOMPARE(OCC::nearestExistingPath(gonePath), QDir::cleanPath(folder));
    }

    void testEmptyPathGivesNothing()
    {
        QCOMPARE(OCC::nearestExistingPath(QString()), QString());
    }
};

QTEST_GUILESS_MAIN(TestOpenFileManager)
#include "testopenfilemanager.moc"
