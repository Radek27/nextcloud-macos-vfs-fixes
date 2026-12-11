/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/macOS/syncprogresslogthrottle.h"
#include "gui/macOS/syncprogresssnapshot.h"
#include "gui/macOS/syncprogresssnapshot_mac.h"
#include "gui/macOS/syncspeedestimator.h"
#include "gui/macOS/syncstatusline.h"

#include "common/utility.h"

#include <QTest>

using namespace OCC::Mac;
using namespace std::chrono_literals;
using namespace Qt::StringLiterals;

namespace
{

SyncProgressSnapshot upload(const qint64 completed, const qint64 total)
{
    SyncProgressSnapshot snapshot;
    snapshot.completedUnits = completed;
    snapshot.totalUnits = total;
    return snapshot;
}

SyncProgressSnapshot download(const qint64 completed, const qint64 total, const qint64 completedFiles, const qint64 totalFiles)
{
    SyncProgressSnapshot snapshot;
    snapshot.kind = SyncProgressSnapshot::Kind::Downloading;
    snapshot.completedUnits = completed;
    snapshot.totalUnits = total;
    snapshot.completedFiles = completedFiles;
    snapshot.totalFiles = totalFiles;
    return snapshot;
}

constexpr qint64 megabyte = 1000 * 1000;
const auto start = SyncSpeedEstimator::Clock::time_point{} + 1h;

} // namespace

class TestMacSyncProgress : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testIsActive_data()
    {
        QTest::addColumn<qint64>("completedUnits");
        QTest::addColumn<qint64>("totalUnits");
        QTest::addColumn<qint64>("completedFiles");
        QTest::addColumn<qint64>("totalFiles");
        QTest::addColumn<bool>("cancelled");
        QTest::addColumn<bool>("active");
        QTest::newRow("idle") << 0LL << 0LL << -1LL << -1LL << false << false;
        QTest::newRow("bytes moving") << 10LL << 40LL << -1LL << -1LL << false << true;
        QTest::newRow("all done") << 40LL << 40LL << 2LL << 2LL << false << false;
        QTest::newRow("only files counted") << 0LL << 0LL << 1LL << 3LL << false << true;
        QTest::newRow("file count without completed count") << 0LL << 0LL << -1LL << 3LL << false << false;
        QTest::newRow("cancelled") << 10LL << 40LL << -1LL << -1LL << true << false;
    }

    void testIsActive()
    {
        QFETCH(qint64, completedUnits);
        QFETCH(qint64, totalUnits);
        QFETCH(qint64, completedFiles);
        QFETCH(qint64, totalFiles);
        QFETCH(bool, cancelled);
        QFETCH(bool, active);

        auto snapshot = upload(completedUnits, totalUnits);
        snapshot.completedFiles = completedFiles;
        snapshot.totalFiles = totalFiles;
        snapshot.cancelled = cancelled;
        QCOMPARE(snapshot.isActive(), active);
    }

    void testLogText()
    {
        auto snapshot = upload(10, 40);
        snapshot.completedFiles = 1;
        snapshot.totalFiles = 2;
        QCOMPARE(snapshot.logText(), QStringLiteral("upload units 10/40 files 1/2 throughput -1 secondsLeft -1"));

        snapshot.kind = SyncProgressSnapshot::Kind::Downloading;
        snapshot.paused = true;
        snapshot.indeterminate = true;
        QVERIFY(snapshot.logText().startsWith(QStringLiteral("download ")));
        QVERIFY(snapshot.logText().endsWith(QStringLiteral(" indeterminate paused")));
    }

    void testThrottleLogsFirstAndThenOncePerInterval()
    {
        SyncProgressLogThrottle throttle(1000ms);
        const auto start = SyncProgressLogThrottle::Clock::time_point{};

        QVERIFY(throttle.shouldLog(upload(1, 100), start));
        QCOMPARE(throttle.readingsSinceLastLog(), 1);

        QVERIFY(!throttle.shouldLog(upload(2, 100), start + 200ms));
        QVERIFY(!throttle.shouldLog(upload(3, 100), start + 900ms));
        QVERIFY(throttle.shouldLog(upload(4, 100), start + 1000ms));
        QCOMPARE(throttle.readingsSinceLastLog(), 3);

        // An unchanged reading is not logged again, however long ago the last line was
        QVERIFY(!throttle.shouldLog(upload(4, 100), start + 5000ms));
    }

    void testThrottleAlwaysLogsStartAndEnd()
    {
        SyncProgressLogThrottle throttle(1000ms);
        const auto start = SyncProgressLogThrottle::Clock::time_point{};

        QVERIFY(throttle.shouldLog(upload(0, 0), start));
        QVERIFY(throttle.shouldLog(upload(0, 100), start + 10ms));
        QVERIFY(!throttle.shouldLog(upload(50, 100), start + 20ms));
        QVERIFY(throttle.shouldLog(upload(100, 100), start + 30ms));
    }

    void testSnapshotFromProgress()
    {
        NSProgress *const progress = [NSProgress discreteProgressWithTotalUnitCount:100];
        progress.completedUnitCount = 40;
        progress.fileTotalCount = @3;
        progress.fileCompletedCount = @1;
        progress.throughput = @50;
        progress.estimatedTimeRemaining = @2;

        const auto snapshot = snapshotFromProgress(progress, SyncProgressSnapshot::Kind::Downloading);
        QCOMPARE(snapshot.kind, SyncProgressSnapshot::Kind::Downloading);
        QCOMPARE(snapshot.completedUnits, 40);
        QCOMPARE(snapshot.totalUnits, 100);
        QCOMPARE(snapshot.completedFiles, 1);
        QCOMPARE(snapshot.totalFiles, 3);
        QCOMPARE(snapshot.throughput, 50);
        QCOMPARE(snapshot.secondsLeft, 2);
        QVERIFY(!snapshot.indeterminate);
        QVERIFY(!snapshot.cancelled);
        QVERIFY(snapshot.isActive());

        [progress cancel];
        QVERIFY(snapshotFromProgress(progress, SyncProgressSnapshot::Kind::Downloading).cancelled);
    }

    void testUnsetValuesBecomeMinusOne()
    {
        NSProgress *const progress = [NSProgress discreteProgressWithTotalUnitCount:0];

        const auto snapshot = snapshotFromProgress(progress, SyncProgressSnapshot::Kind::Uploading);
        QCOMPARE(snapshot.completedFiles, -1);
        QCOMPARE(snapshot.totalFiles, -1);
        QCOMPARE(snapshot.throughput, -1);
        QCOMPARE(snapshot.secondsLeft, -1);
        QVERIFY(snapshot.indeterminate);
        QVERIFY(!snapshot.isActive());
    }

    void testNilProgressGivesAnIdleSnapshot()
    {
        const auto snapshot = snapshotFromProgress(nil, SyncProgressSnapshot::Kind::Uploading);
        QCOMPARE(snapshot, SyncProgressSnapshot{});
    }

    void testCountsFilesAndRemainingFiles_data()
    {
        QTest::addColumn<qint64>("completedUnits");
        QTest::addColumn<qint64>("totalUnits");
        QTest::addColumn<qint64>("completedFiles");
        QTest::addColumn<qint64>("totalFiles");
        QTest::addColumn<bool>("countsFiles");
        QTest::addColumn<qint64>("remainingFiles");
        QTest::newRow("idle") << 1LL << 1LL << 1LL << 1LL << true << 0LL;
        QTest::newRow("one file, bytes") << 10LL << 400LL << 0LL << 1LL << false << 1LL;
        QTest::newRow("package, files") << 4LL << 7LL << 4LL << 7LL << true << 3LL;
        QTest::newRow("many files, bytes") << 86 * megabyte << 100 * megabyte << 86LL << 100LL << false << 14LL;
        QTest::newRow("files done, bytes still moving") << 10LL << 400LL << 1LL << 1LL << false << 1LL;
        QTest::newRow("no file count") << 10LL << 400LL << -1LL << -1LL << false << 1LL;
    }

    void testCountsFilesAndRemainingFiles()
    {
        QFETCH(qint64, completedUnits);
        QFETCH(qint64, totalUnits);
        QFETCH(qint64, completedFiles);
        QFETCH(qint64, totalFiles);
        QFETCH(bool, countsFiles);
        QFETCH(qint64, remainingFiles);

        const auto snapshot = download(completedUnits, totalUnits, completedFiles, totalFiles);
        QCOMPARE(snapshot.countsFiles(), countsFiles);
        QCOMPARE(snapshot.remainingFiles(), remainingFiles);
    }

    void testSpeedNeedsTwoSecondsOfReadings()
    {
        SyncSpeedEstimator estimator;
        QVERIFY(!estimator.unitsPerSecond(start));
        estimator.addReading(0, start);
        estimator.addReading(megabyte, start + 1s);
        QVERIFY(!estimator.unitsPerSecond(start + 1s));
        estimator.addReading(2 * megabyte, start + 2s);
        const auto speed = estimator.unitsPerSecond(start + 2s);
        QVERIFY(speed);
        QCOMPARE(qRound64(*speed), megabyte);
    }

    void testSpeedIsSmoothed()
    {
        SyncSpeedEstimator estimator;
        estimator.addReading(0, start);
        for (auto second = 1; second <= 10; ++second) {
            estimator.addReading(second * megabyte, start + std::chrono::seconds(second));
        }
        // One second at 11 MB/s moves the estimate up, but nowhere near 11 MB/s.
        estimator.addReading(21 * megabyte, start + 11s);
        const auto speed = *estimator.unitsPerSecond(start + 11s);
        QVERIFY(speed > 1.5 * megabyte);
        QVERIFY(speed < 5.0 * megabyte);
    }

    void testSpeedIsZeroWhenStalled()
    {
        SyncSpeedEstimator estimator;
        for (auto second = 0; second <= 3; ++second) {
            estimator.addReading(second * megabyte, start + std::chrono::seconds(second));
        }
        QVERIFY(*estimator.unitsPerSecond(start + 4s) > 0.0);
        QCOMPARE(*estimator.unitsPerSecond(start + 20s), 0.0);
    }

    void testSpeedStartsOverWhenTheCountDrops()
    {
        SyncSpeedEstimator estimator;
        for (auto second = 0; second <= 3; ++second) {
            estimator.addReading(second * megabyte, start + std::chrono::seconds(second));
        }
        QVERIFY(estimator.unitsPerSecond(start + 3s));
        estimator.addReading(0, start + 4s);
        QVERIFY(!estimator.unitsPerSecond(start + 4s));
    }

    void testStatusLineHiddenWhenIdle()
    {
        const auto line = SyncStatusLine::fromTransfers({upload(1, 1), std::nullopt}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(!line.visible);
        QVERIFY(line.title.isEmpty());
    }

    void testStatusLineForOneUpload()
    {
        auto snapshot = upload(250 * megabyte, 1000 * megabyte);
        snapshot.completedFiles = 0;
        snapshot.totalFiles = 1;
        const auto line = SyncStatusLine::fromTransfers({snapshot, 2.0 * megabyte}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(line.visible);
        QCOMPARE(line.title, u"Uploading 1 file(s)"_s);
        QCOMPARE(line.detail,
                 u"↑ %1 of %2 (%3/s)"_s.arg(OCC::Utility::octetsToString(250 * megabyte),
                                            OCC::Utility::octetsToString(1000 * megabyte),
                                            OCC::Utility::octetsToString(2 * megabyte)));
        // 750 MB at 2 MB/s
        QCOMPARE(line.timeLeft, u"%1 left"_s.arg(OCC::Utility::durationToDescriptiveString1(375 * 1000)));
        QCOMPARE(line.fraction, 0.25);
    }

    void testStatusLineForPackageDownloadCountsFiles()
    {
        // Folder and package downloads count files as units: no sizes, speed or time left.
        const auto line = SyncStatusLine::fromTransfers({upload(1, 1), std::nullopt}, {download(4, 8, 4, 8), 1.0});
        QCOMPARE(line.title, u"Downloading 4 file(s)"_s);
        QCOMPARE(line.detail, u"↓ 4 of 8 files"_s);
        QVERIFY(line.timeLeft.isEmpty());
        QCOMPARE(line.fraction, 0.5);
    }

    void testStatusLineForBothDirections()
    {
        auto uploading = upload(86 * megabyte, 100 * megabyte);
        uploading.completedFiles = 86;
        uploading.totalFiles = 100;
        const auto downloading = download(10, 40, 0, 1);
        const auto line = SyncStatusLine::fromTransfers({uploading, std::nullopt}, {downloading, 10.0});
        QCOMPARE(line.title, u"Syncing 15 file(s)"_s);
        QCOMPARE(line.detail,
                 u"↑ 86 of 100 files · ↓ %1 of %2 (%3/s)"_s.arg(OCC::Utility::octetsToString(10),
                                                                OCC::Utility::octetsToString(40),
                                                                OCC::Utility::octetsToString(10)));
        // Only the download's speed is known: 30 bytes at 10 bytes/s.
        QCOMPARE(line.timeLeft, u"%1 left"_s.arg(OCC::Utility::durationToDescriptiveString1(3 * 1000)));
        QCOMPARE(line.fraction, (0.86 + 0.25) / 2);
    }

    void testStatusLineWithoutSpeedOrSize()
    {
        auto snapshot = upload(0, 0);
        snapshot.indeterminate = true;
        snapshot.completedFiles = 0;
        snapshot.totalFiles = 2;
        const auto line = SyncStatusLine::fromTransfers({snapshot, std::nullopt}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(line.visible);
        QCOMPARE(line.title, u"Uploading 2 file(s)"_s);
        QVERIFY(line.timeLeft.isEmpty());
        QCOMPARE(line.fraction, -1.0);
    }
};

QTEST_APPLESS_MAIN(TestMacSyncProgress)
#include "testmacsyncprogress.moc"
