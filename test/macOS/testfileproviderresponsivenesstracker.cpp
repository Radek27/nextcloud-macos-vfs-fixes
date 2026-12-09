/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "macOS/fileproviderresponsivenesstracker.h"

#include <QTest>

using OCC::Mac::FileProviderResponsivenessTracker;
using namespace Qt::StringLiterals;
using Change = FileProviderResponsivenessTracker::Change;

class TestFileProviderResponsivenessTracker : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void singleFailedCheckIsNotReported()
    {
        FileProviderResponsivenessTracker tracker;
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::None);
        QVERIFY(!tracker.isReportedUnresponsive(u"a"_s));
    }

    void reportedAfterFailedChecksInARow()
    {
        FileProviderResponsivenessTracker tracker;
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::None);
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::BecameUnresponsive);
        QVERIFY(tracker.isReportedUnresponsive(u"a"_s));
    }

    void reportedOnlyOnce()
    {
        FileProviderResponsivenessTracker tracker;
        tracker.recordCheck(u"a"_s, false);
        tracker.recordCheck(u"a"_s, false);
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::None);
        QVERIFY(tracker.isReportedUnresponsive(u"a"_s));
    }

    void answerInBetweenStartsCountingAgain()
    {
        FileProviderResponsivenessTracker tracker;
        tracker.recordCheck(u"a"_s, false);
        QCOMPARE(tracker.recordCheck(u"a"_s, true), Change::None);
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::None);
        QVERIFY(!tracker.isReportedUnresponsive(u"a"_s));
    }

    void answerWithdrawsReport()
    {
        FileProviderResponsivenessTracker tracker;
        tracker.recordCheck(u"a"_s, false);
        tracker.recordCheck(u"a"_s, false);
        QCOMPARE(tracker.recordCheck(u"a"_s, true), Change::BecameResponsive);
        QVERIFY(!tracker.isReportedUnresponsive(u"a"_s));
        QCOMPARE(tracker.recordCheck(u"a"_s, true), Change::None);
    }

    void domainsAreIndependent()
    {
        FileProviderResponsivenessTracker tracker;
        tracker.recordCheck(u"a"_s, false);
        QCOMPARE(tracker.recordCheck(u"b"_s, false), Change::None);
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::BecameUnresponsive);
        QVERIFY(!tracker.isReportedUnresponsive(u"b"_s));
    }

    void forgetDropsStateWithoutWithdrawal()
    {
        FileProviderResponsivenessTracker tracker;
        tracker.recordCheck(u"a"_s, false);
        tracker.recordCheck(u"a"_s, false);
        tracker.forget(u"a"_s);
        QVERIFY(!tracker.isReportedUnresponsive(u"a"_s));
        QCOMPARE(tracker.recordCheck(u"a"_s, true), Change::None);
        QCOMPARE(tracker.recordCheck(u"a"_s, false), Change::None);
    }
};

QTEST_GUILESS_MAIN(TestFileProviderResponsivenessTracker)
#include "testfileproviderresponsivenesstracker.moc"
