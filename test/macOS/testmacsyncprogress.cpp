/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/macOS/syncprogresshold.h"
#include "gui/macOS/syncprogresslogthrottle.h"
#include "gui/macOS/syncprogresssnapshot.h"
#include "gui/macOS/syncprogresssnapshot_mac.h"
#include "gui/macOS/syncprogressstall.h"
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
        QCOMPARE(line.title, u"Uploading 1 file"_s);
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
        QCOMPARE(line.title, u"Downloading 4 files"_s);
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
        QCOMPARE(line.title, u"Syncing 15 files"_s);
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
        QCOMPARE(line.title, u"Uploading 2 files"_s);
        QVERIFY(line.timeLeft.isEmpty());
        QCOMPARE(line.fraction, -1.0);
    }

    void testHoldKeepsTheHighestReadingAfterADrop()
    {
        // Run c1: the last reading before the last chunk was 931 MB (the system throttles them), then 0 while the
        // server put the file together, then done. Shown as finishing with a full bar.
        SyncProgressHold hold;
        hold.addReading(upload(931 * megabyte, 1074 * megabyte), start);
        hold.addReading(upload(0, 1074 * megabyte), start + 2s);
        auto shown = hold.shown(start + 2s);
        QVERIFY(shown.held);
        QVERIFY(shown.finishing);
        QCOMPARE(shown.snapshot.completedUnits, 1074 * megabyte);
        QCOMPARE(shown.snapshot.totalUnits, 1074 * megabyte);

        hold.addReading(upload(1, 1), start + 15s);
        shown = hold.shown(start + 15s);
        QVERIFY(!shown.held);
        QVERIFY(!shown.snapshot.isActive());
    }

    void testHoldReleasesWhenTheReadingPassesIt()
    {
        SyncProgressHold hold;
        hold.addReading(upload(50, 100), start);
        hold.addReading(upload(10, 100), start + 1s);
        const auto held = hold.shown(start + 1s);
        QVERIFY(held.held);
        // Fell back, but not to 0: the old value stays, without "finishing".
        QCOMPARE(held.snapshot.completedUnits, 50LL);
        QVERIFY(!held.finishing);
        hold.addReading(upload(60, 100), start + 2s);
        const auto shown = hold.shown(start + 2s);
        QVERIFY(!shown.held);
        QCOMPARE(shown.snapshot.completedUnits, 60LL);
    }

    void testHoldFollowsARealRestart()
    {
        SyncProgressHold hold;
        hold.addReading(upload(50 * megabyte, 100 * megabyte), start);
        hold.addReading(upload(0, 100 * megabyte), start + 1s);
        QVERIFY(hold.shown(start + 1s).finishing);
        // Climbing steadily from 0 again: a real restart, shown after a few seconds. No longer finishing.
        for (auto second = 2; second <= 6; ++second) {
            hold.addReading(upload(second * megabyte, 100 * megabyte), start + std::chrono::seconds(second));
            const auto shown = hold.shown(start + std::chrono::seconds(second));
            QVERIFY(shown.held);
            QVERIFY(!shown.finishing);
            QCOMPARE(shown.snapshot.completedUnits, 50 * megabyte);
        }
        hold.addReading(upload(8 * megabyte, 100 * megabyte), start + 8s);
        const auto shown = hold.shown(start + 8s);
        QVERIFY(!shown.held);
        QCOMPARE(shown.snapshot.completedUnits, 8 * megabyte);
    }

    void testHoldEndsWithoutReadings()
    {
        SyncProgressHold hold;
        hold.addReading(upload(50, 100), start);
        hold.addReading(upload(0, 100), start + 1s);
        QVERIFY(hold.shown(start + 1min).held);
        // Two minutes without any reading: not believable any more, the real value is shown.
        const auto shown = hold.shown(start + 3min);
        QVERIFY(!shown.held);
        QCOMPARE(shown.snapshot.completedUnits, 0LL);
    }

    void testHoldStartsOverForAnotherTransfer()
    {
        SyncProgressHold hold;
        hold.addReading(upload(50, 100), start);
        // Another total: another transfer (or the file grew), not a drop.
        hold.addReading(upload(0, 200), start + 1s);
        const auto shown = hold.shown(start + 1s);
        QVERIFY(!shown.held);
        QCOMPARE(shown.snapshot.totalUnits, 200LL);
    }

    void testHoldTellsWhenFinishing_data()
    {
        QTest::addColumn<qint64>("completedBeforeDrop");
        QTest::addColumn<qint64>("dropTo");
        QTest::addColumn<bool>("finishing");
        QTest::newRow("all bytes sent, file not done") << 1000LL << -1LL << true;
        QTest::newRow("still sending") << 500LL << -1LL << false;
        QTest::newRow("held at 99 %") << 995LL << 100LL << true;
        QTest::newRow("held at 83 %") << 830LL << 100LL << false;
        QTest::newRow("fell to 0 at 83 %") << 830LL << 0LL << true;
    }

    void testHoldTellsWhenFinishing()
    {
        QFETCH(qint64, completedBeforeDrop);
        QFETCH(qint64, dropTo);
        QFETCH(bool, finishing);

        auto reading = upload(completedBeforeDrop, 1000);
        reading.completedFiles = 0;
        reading.totalFiles = 1;
        SyncProgressHold hold;
        hold.addReading(reading, start);
        if (dropTo >= 0) {
            reading.completedUnits = dropTo;
            hold.addReading(reading, start + 1s);
        }
        QCOMPARE(hold.shown(start + 1s).finishing, finishing);
    }

    void testStatusLineFinishing()
    {
        auto snapshot = upload(1000 * megabyte, 1000 * megabyte);
        snapshot.completedFiles = 0;
        snapshot.totalFiles = 1;
        const auto line = SyncStatusLine::fromTransfers({snapshot, 2.0 * megabyte, false, true}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(line.visible);
        QCOMPARE(line.timeLeft, u"Finishing…"_s);
        // No speed while the server works.
        QCOMPARE(line.detail, u"↑ %1 of %1"_s.arg(OCC::Utility::octetsToString(1000 * megabyte)));
        QCOMPARE(line.fraction, 1.0);
    }

    void testStatusLineHeldShowsNoTimeLeft()
    {
        const auto line = SyncStatusLine::fromTransfers({upload(830, 1000), 10.0, true, false}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(line.timeLeft.isEmpty());
        QCOMPARE(line.detail, u"↑ %1 of %2"_s.arg(OCC::Utility::octetsToString(830), OCC::Utility::octetsToString(1000)));
    }

    void testStatusLineSummaryAndFailed()
    {
        auto uploading = upload(2, 14);
        uploading.completedFiles = 2;
        uploading.totalFiles = 14;
        const auto line = SyncStatusLine::fromTransfers({uploading, std::nullopt},
                                                        {download(0, 1, 0, 1), std::nullopt},
                                                        {.failedItems = 2, .bytesOnThisMac = 151 * megabyte});
        // 12 upload files are not done, one of them is taken as moving; the one download is moving.
        QCOMPARE(line.summary, u"11 waiting · %1 on this Mac"_s.arg(OCC::Utility::octetsToString(151 * megabyte)));
        QCOMPARE(line.failed, u"2 failed"_s);
    }

    void testStatusLineWaitingCountsFilesTheExtensionMoves()
    {
        auto uploading = upload(0, 10);
        uploading.completedFiles = 0;
        uploading.totalFiles = 10;
        const auto allMoving = SyncStatusLine::fromTransfers({uploading, std::nullopt}, {}, {.filesMoving = 10});
        // All ten are listed by the extension, so none is waiting.
        QVERIFY(allMoving.summary.isEmpty());

        const auto someMoving = SyncStatusLine::fromTransfers({uploading, std::nullopt}, {}, {.filesMoving = 3});
        QCOMPARE(someMoving.summary, u"7 waiting"_s);

        // Without the extension's list one file is taken as moving.
        const auto estimated = SyncStatusLine::fromTransfers({uploading, std::nullopt}, {}, {});
        QCOMPARE(estimated.summary, u"9 waiting"_s);
    }

    void testStatusLineSummaryEmptyWhenNothingKnown()
    {
        const auto line = SyncStatusLine::fromTransfers({upload(10, 40), std::nullopt}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(line.summary.isEmpty());
        QVERIFY(line.failed.isEmpty());
    }

    void testStatusLineWaitingWhenNothingMoves()
    {
        // Run c3: macOS keeps a refused file at 30 of 31 to retry it later; the speed went to 0.
        auto stuck = upload(943718400, 943718403);
        stuck.completedFiles = 30;
        stuck.totalFiles = 31;
        auto line = SyncStatusLine::fromTransfers({stuck, 0.0}, {download(1, 1, 1, 1), std::nullopt}, {.failedItems = 1});
        QCOMPARE(line.timeLeft, u"Waiting…"_s);
        QCOMPARE(line.detail, u"↑ 30 of 31 files"_s);
        QCOMPARE(line.failed, u"1 failed"_s);

        // Not while the other direction still moves, and not before a speed is known.
        line = SyncStatusLine::fromTransfers({stuck, 0.0}, {download(10, 400, 0, 1), 10.0});
        QCOMPARE(line.timeLeft, u"%1 left"_s.arg(OCC::Utility::durationToDescriptiveString1(39 * 1000)));
        line = SyncStatusLine::fromTransfers({stuck, std::nullopt}, {download(1, 1, 1, 1), std::nullopt});
        QVERIFY(line.timeLeft.isEmpty());
    }

    void testStatusLineHiddenWhenOnlyFailures()
    {
        // Failed items without transfers are shown by the account's alert row, not by the sync row.
        const auto line = SyncStatusLine::fromTransfers({upload(1, 1), std::nullopt}, {download(1, 1, 1, 1), std::nullopt}, {.failedItems = 3});
        QVERIFY(!line.visible);
    }
    void testStallAfterTwoMinutesWhileTheExtensionIsIdle()
    {
        // 2026-12-12: a folder deleted while it downloaded left the system at 883266365 of 883407871 bytes for good.
        SyncProgressStall stall;
        stall.addReading(download(883266365, 883407871, -1, -1), start);
        QVERIFY(!stall.isStale(start + 119s, true));
        QVERIFY(stall.isStale(start + 120s, true));
    }

    void testNoStallWhileTheExtensionMovesFiles()
    {
        SyncProgressStall stall;
        stall.addReading(download(50, 100, -1, -1), start);
        QVERIFY(!stall.isStale(start + 10min, false));
    }

    void testSameReadingDoesNotRestartTheWait()
    {
        SyncProgressStall stall;
        stall.addReading(download(50, 100, -1, -1), start);
        stall.addReading(download(50, 100, -1, -1), start + 90s);
        QVERIFY(stall.isStale(start + 120s, true));
    }

    void testChangedReadingRestartsTheWait()
    {
        SyncProgressStall stall;
        stall.addReading(download(50, 100, -1, -1), start);
        stall.addReading(download(51, 100, -1, -1), start + 90s);
        QVERIFY(!stall.isStale(start + 120s, true));
        QVERIFY(stall.isStale(start + 210s, true));
        // A new transfer after a stall counts again.
        stall.addReading(download(51, 300, -1, -1), start + 300s);
        QVERIFY(!stall.isStale(start + 301s, true));
    }

    void testFinishedReadingIsNeverStale()
    {
        SyncProgressStall stall;
        stall.addReading(download(100, 100, -1, -1), start);
        QVERIFY(!stall.isStale(start + 10min, true));
    }
};

QTEST_APPLESS_MAIN(TestMacSyncProgress)
#include "testmacsyncprogress.moc"
