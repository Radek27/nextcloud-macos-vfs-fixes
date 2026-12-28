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

    void testFinderRevealsExistingItem()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto folder = QDir::cleanPath(dir.filePath(u"Folder"_s));
        QVERIFY(QDir().mkpath(folder));
        QCOMPARE(OCC::finderArgumentsToShow(folder), QStringList({u"-R"_s, folder}));
        // A gone item in a plain folder: the folder is opened
        QCOMPARE(OCC::finderArgumentsToShow(folder + u"/gone.txt"_s), QStringList({folder}));
        QVERIFY(OCC::finderArgumentsToShow(QString()).isEmpty());
    }

#ifdef Q_OS_MACOS
    void testFinderDoesNotLaunchAppAboveGoneItem()
    {
        // "open Latest.app" starts the app; a file that is gone from inside an app must reveal the app instead
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto app = QDir::cleanPath(dir.filePath(u"Latest.app"_s));
        QVERIFY(QDir().mkpath(app + u"/Contents/MacOS"_s));
        QCOMPARE(OCC::finderArgumentsToShow(app + u"/.nc-bundle.json"_s), QStringList({u"-R"_s, app}));
        QCOMPARE(OCC::finderArgumentsToShow(app + u"/Contents/Frameworks/Sparkle.framework"_s), QStringList({app + u"/Contents"_s}));
    }
#endif

    void testEmptyPathGivesNothing()
    {
        QCOMPARE(OCC::nearestExistingPath(QString()), QString());
    }
};

QTEST_GUILESS_MAIN(TestOpenFileManager)
#include "testopenfilemanager.moc"
