/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "activity/sortedactivitylistmodel.h"
#include "activitylistmodeltestutils.h"
#include "syncenginetestutils.h"
#include "syncresult.h"
#include "testhelper.h"

#include <QAbstractItemModelTester>
#include <QClipboard>
#include <QDesktopServices>
#include <QGuiApplication>
#include <QSignalSpy>
#include <QTest>

using namespace ActivityListModelTestUtils;
using namespace Qt::StringLiterals;

class TestSortedActivityListModel : public QObject
{
    Q_OBJECT

public:
    TestSortedActivityListModel() = default;
    ~TestSortedActivityListModel() override
    {
        OCC::AccountManager::instance()->deleteAccount(accountState.data());
    }

    QScopedPointer<FakeQNAM> fakeQnam;
    OCC::AccountPtr account;
    QScopedPointer<OCC::AccountState> accountState;

    OCC::Activity testNotificationActivity;
    OCC::Activity testSyncResultErrorActivity;
    OCC::Activity testSyncFileItemActivity;

    QSharedPointer<OCC::SortedActivityListModel> testingSortedALM()
    {
        const auto model = new TestingALM;
        model->setAccountState(accountState.data());

        QSharedPointer<OCC::SortedActivityListModel> sortedModel(new OCC::SortedActivityListModel);
        sortedModel->setSourceModel(model);
        QAbstractItemModelTester sortedModelTester(sortedModel.data());

        return sortedModel;
    }

    void addActivity(QSharedPointer<OCC::SortedActivityListModel> model,
                     void(OCC::ActivityListModel::*addingMethod)(const OCC::Activity&),
                     OCC::Activity &activity)
    {
        const auto originalRowCount = model->rowCount();
        const auto sourceModel = dynamic_cast<TestingALM*>(model->sourceModel());

        (sourceModel->*addingMethod)(activity);
        QCOMPARE(model->rowCount(), originalRowCount + 1);
    }

    void addActivity(QSharedPointer<OCC::SortedActivityListModel> model,
                     void (OCC::ActivityListModel::*addingMethod)(const OCC::Activity &, OCC::ActivityListModel::ErrorType),
                     OCC::Activity &activity,
                     OCC::ActivityListModel::ErrorType type)
    {
        const auto originalRowCount = model->rowCount();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());

        (sourceModel->*addingMethod)(activity, type);
        QCOMPARE(model->rowCount(), originalRowCount + 1);

        const auto index = model->index(0, 0);
        QVERIFY(index.isValid());
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);

        fakeQnam.reset(new FakeQNAM({}));
        account = OCC::Account::create();
        account->setCredentials(new FakeCredentials{fakeQnam.data()});
        account->setUrl(QUrl(("http://example.de")));

        accountState.reset(new OCC::AccountState(account));

        fakeQnam->setOverride([this](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *device) {
            Q_UNUSED(device)
            return almTestQnamOverride(fakeQnam.data(),
                                       op,
                                       req,
                                       accountState->account()->url().toString(),
                                       this);
        });

        OCC::AccountManager::instance()->addAccount(account);

        const auto accName = accountState->account()->displayName();
        const auto accUrl = accountState->account()->url();

        testNotificationActivity = exampleNotificationActivity(accName);
        testSyncResultErrorActivity = exampleSyncResultErrorActivity(accName);
        testSyncFileItemActivity = exampleSyncFileItemActivity(accName, accUrl);
    };

    void testMatchingRowCounts()
    {
        const auto model = testingSortedALM();
        const auto sourceModel = dynamic_cast<TestingALM*>(model->sourceModel());
        QCOMPARE(sourceModel->rowCount(), 0);
        QCOMPARE(model->rowCount(), sourceModel->rowCount());

        sourceModel->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());
        sourceModel->startFetchJob();
        QSignalSpy activitiesJob(sourceModel, &TestingALM::activitiesProcessed);
        QVERIFY(activitiesJob.wait(3000));
        QCOMPARE(sourceModel->rowCount(), 50);
        QCOMPARE(model->rowCount(), sourceModel->rowCount());
    }

    void testUpdate()
    {
        const auto model = testingSortedALM();
        const auto sourceModel = dynamic_cast<TestingALM*>(model->sourceModel());

        sourceModel->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());
        sourceModel->startFetchJob();
        QSignalSpy activitiesJob(sourceModel, &TestingALM::activitiesProcessed);
        QVERIFY(activitiesJob.wait(3000));
        QCOMPARE(sourceModel->rowCount(), 50);

        addActivity(model, &TestingALM::addSyncFileItemToActivityList, testSyncFileItemActivity);
        addActivity(model, &TestingALM::addNotificationToActivityList, testNotificationActivity);
        addActivity(model, &TestingALM::addErrorToActivityList, testSyncResultErrorActivity, OCC::ActivityListModel::ErrorType::SyncError);
    }

    void testSort()
    {
        const auto model = testingSortedALM();
        const auto sourceModel = dynamic_cast<TestingALM*>(model->sourceModel());

        sourceModel->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());
        sourceModel->startMaxActivitiesFetchJob();
        QSignalSpy activitiesJob(sourceModel, &TestingALM::activitiesProcessed);
        QVERIFY(activitiesJob.wait(3000));
        QCOMPARE(sourceModel->rowCount(), FakeRemoteActivityStorage::instance()->totalNumActivites());

        auto errorSyncFileItemActivity = exampleSyncFileItemActivity(accountState->account()->displayName(), {});
        errorSyncFileItemActivity._message = QStringLiteral("Something went wrong and everything exploded!");
        errorSyncFileItemActivity._syncFileItemStatus = OCC::SyncFileItem::FatalError;

        addActivity(model, &TestingALM::addSyncFileItemToActivityList, errorSyncFileItemActivity);
        addActivity(model, &TestingALM::addSyncFileItemToActivityList, testSyncFileItemActivity);
        addActivity(model, &TestingALM::addNotificationToActivityList, testNotificationActivity);
        addActivity(model, &TestingALM::addErrorToActivityList, testSyncResultErrorActivity, OCC::ActivityListModel::ErrorType::SyncError);

        // first let's go through priority activities (interactive ones and those with _fileAction == "security"
        auto i = 0;
        for (; i < model->rowCount(); ++i) {
            const auto index = model->index(i, 0);
            const auto activity = index.data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>();

            const auto foundIt = std::find_if(std::cbegin(activity._links), std::cend(activity._links), [](const auto &link) {
                return link._verb == QByteArrayLiteral("POST") || link._verb == QByteArrayLiteral("REPLY") || link._verb == QByteArrayLiteral("WEB")
                    || link._verb == QByteArrayLiteral("DELETE");
            });
            const auto isInteractiveOrSecurityActivity = foundIt != std::cend(activity._links) || activity._fileAction == QStringLiteral("security");
            if (!isInteractiveOrSecurityActivity) {
                break;
            }
        }
        auto lasIndex = i;

        // now, let's check if activity is an error
        for (; i < lasIndex + 1 && i < model->rowCount(); ++i) {
            const auto index = model->index(i, 0);
            const auto activity = index.data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>();

            QCOMPARE(activity._type, OCC::Activity::SyncResultType);
            QCOMPARE(activity._syncResultStatus, OCC::SyncResult::Error);
        }
        lasIndex = i;

        // now, let's check if activity is a fatal error
        for (; i < lasIndex + 1 && i < model->rowCount(); ++i) {
            const auto index = model->index(i, 0);
            const auto activity = index.data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>();

            QCOMPARE(activity._type, OCC::Activity::SyncFileItemType);
            QCOMPARE(activity._syncFileItemStatus, OCC::SyncFileItem::FatalError);
        }
        lasIndex = i;

        const QVector<OCC::Activity::Type> activityDefaultTypeOrder{OCC::Activity::DummyFetchingActivityType,
                                                                    OCC::Activity::SyncResultType,
                                                                    OCC::Activity::NotificationType,
                                                                    OCC::Activity::SyncFileItemType,
                                                                    OCC::Activity::ActivityType,
                                                                    OCC::Activity::DummyMoreActivitiesAvailableType};
        auto currentTypeSection = 1;
        auto previousType = activityDefaultTypeOrder[currentTypeSection];

        // let's go through rest of activities (Now normal type order)
        for (; i < model->rowCount(); ++i) {
            const auto index = model->index(i, 0);
            const auto activity = index.data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>();

            qDebug() << i << activity._type << activity._subject << activity._message;
            
            while (activity._type != previousType) {
                ++currentTypeSection;
                previousType = activityDefaultTypeOrder[currentTypeSection];
            }
            QCOMPARE(activity._type, activityDefaultTypeOrder[currentTypeSection]);
        }
    }

    // MARK: - Activity window (timeline mode)

    OCC::Activity fileActivity(const QString &file, const QString &fileAction, const QDateTime &dateTime, const int id)
    {
        auto activity = exampleSyncFileItemActivity(accountState->account()->displayName(), {}, id);
        activity._file = file;
        activity._fileAction = fileAction;
        activity._dateTime = dateTime;
        return activity;
    }

    QSharedPointer<OCC::SortedActivityListModel> timelineModel()
    {
        auto model = testingSortedALM();
        model->setTimeline(true);
        return model;
    }

    static QStringList visibleFileNames(const QSharedPointer<OCC::SortedActivityListModel> &model)
    {
        QStringList names;
        for (auto row = 0; row < model->rowCount(); ++row) {
            names << model->index(row, 0).data(OCC::ActivityListModel::FileNameRole).toString();
        }
        return names;
    }

    void testTimeSections_data()
    {
        QTest::addColumn<int>("daysAgo");
        QTest::addColumn<QString>("section");

        QTest::newRow("today") << 0 << u"today"_s;
        QTest::newRow("yesterday") << 1 << u"yesterday"_s;
        QTest::newRow("two days ago") << 2 << u"week"_s;
        QTest::newRow("six days ago") << 6 << u"week"_s;
        QTest::newRow("seven days ago") << 7 << u"month"_s;
        QTest::newRow("29 days ago") << 29 << u"month"_s;
        QTest::newRow("30 days ago") << 30 << u"older:2026-11"_s;
        QTest::newRow("38 days ago") << 38 << u"older:2026-10"_s;
        QTest::newRow("last year") << 400 << u"older:2025-11"_s;
    }

    void testTimeSections()
    {
        QFETCH(int, daysAgo);
        QFETCH(QString, section);

        const auto now = QDateTime(QDate(2026, 12, 8), QTime(12, 0));
        QCOMPARE(OCC::ActivityListModel::timeSectionForDateTime(now.addDays(-daysAgo), now), section);
    }

    void testTimeSectionsUseCalendarDays()
    {
        // Late yesterday is "yesterday" even when it was only a few minutes ago
        const auto now = QDateTime(QDate(2026, 12, 8), QTime(0, 5));
        QCOMPARE(OCC::ActivityListModel::timeSectionForDateTime(now.addSecs(-10 * 60), now), u"yesterday"_s);
        QCOMPARE(OCC::ActivityListModel::timeSectionForDateTime({}, now), u"older"_s);
    }

    void testRelativeTimeText()
    {
        const auto now = QDateTime(QDate(2026, 12, 8), QTime(12, 0));
        QCOMPARE(OCC::ActivityListModel::relativeTimeText(now.addSecs(-30), now), u"just now"_s);
        QCOMPARE(OCC::ActivityListModel::relativeTimeText(now.addSecs(-5 * 60), now), u"5 min ago"_s);
        QCOMPARE(OCC::ActivityListModel::relativeTimeText(now.addSecs(-3600), now), u"1 hour ago"_s);
        QCOMPARE(OCC::ActivityListModel::relativeTimeText(now.addSecs(-5 * 3600), now), u"5 hours ago"_s);
        QCOMPARE(OCC::ActivityListModel::relativeTimeText(now.addDays(-1), now), u"1 day ago"_s);
        QCOMPARE(OCC::ActivityListModel::relativeTimeText(now.addDays(-3), now), u"3 days ago"_s);
        // Older than 30 days shows a date instead
        QVERIFY(!OCC::ActivityListModel::relativeTimeText(now.addDays(-40), now).contains(u"ago"_s));
        QVERIFY(OCC::ActivityListModel::relativeTimeText({}, now).isEmpty());
    }

    void testChangeKindMovedOrRenamed()
    {
        OCC::Activity activity;
        activity._type = OCC::Activity::ActivityType;
        activity._objectType = u"files"_s;
        activity._fileAction = u"file_changed"_s;
        QCOMPARE(OCC::ActivityListModel::changeKindForActivity(activity), u"edited"_s);

        const auto setPaths = [&activity](const QString &oldPath, const QString &newPath) {
            activity._subjectRichParameters[u"oldfile"_s] = QVariant::fromValue(OCC::Activity::RichSubjectParameter{u"file"_s, u"1"_s, {}, oldPath, {}});
            activity._subjectRichParameters[u"newfile"_s] = QVariant::fromValue(OCC::Activity::RichSubjectParameter{u"file"_s, u"1"_s, {}, newPath, {}});
        };
        setPaths(u"/Photos/a.jpg"_s, u"/Photos/b.jpg"_s);
        QCOMPARE(OCC::ActivityListModel::changeKindForActivity(activity), u"renamed"_s);
        setPaths(u"/Photos/a.jpg"_s, u"/Photos/2026/a.jpg"_s);
        QCOMPARE(OCC::ActivityListModel::changeKindForActivity(activity), u"moved"_s);
        QCOMPARE(OCC::ActivityListModel::parentFolderForActivity(activity), u"Photos/2026"_s);
    }

    void testCategoriesAndAttention()
    {
        const auto accountName = accountState->account()->displayName();
        QCOMPARE(OCC::ActivityListModel::categoryForActivity(testNotificationActivity), u"message"_s);
        QCOMPARE(OCC::ActivityListModel::categoryForActivity(testSyncResultErrorActivity), u"issue"_s);
        QCOMPARE(OCC::ActivityListModel::categoryForActivity(testSyncFileItemActivity), u"file"_s);
        QVERIFY(OCC::ActivityListModel::activityNeedsAttention(testSyncResultErrorActivity));
        QVERIFY(!OCC::ActivityListModel::activityNeedsAttention(testSyncFileItemActivity));

        auto shareInvite = exampleNotificationActivity(accountName, 4242);
        QVERIFY(!OCC::ActivityListModel::activityNeedsAttention(shareInvite));
        OCC::ActivityLink accept;
        accept._verb = QByteArrayLiteral("POST");
        shareInvite._links << accept;
        QVERIFY(OCC::ActivityListModel::activityNeedsAttention(shareInvite));

        auto ignored = exampleFileIgnoredActivity(accountName, {});
        QCOMPARE(OCC::ActivityListModel::categoryForActivity(ignored), u"issue"_s);
        QVERIFY(!OCC::ActivityListModel::activityNeedsAttention(ignored));
    }

    void testTimelineOrder()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"old.pdf"_s, u"file_changed"_s, now.addDays(-3), 9001));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"new.pdf"_s, u"file_changed"_s, now.addSecs(-60), 9002));
        sourceModel->addErrorToActivityList(exampleSyncResultErrorActivity(accountState->account()->displayName(), 9003),
                                            OCC::ActivityListModel::ErrorType::SyncError);
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 3);
        // The error needs attention and goes first, then newest first
        QCOMPARE(model->index(0, 0).data(OCC::ActivityListModel::TimeSectionRole).toString(), u"attention"_s);
        QCOMPARE(model->index(1, 0).data(OCC::ActivityListModel::FileNameRole).toString(), u"new.pdf"_s);
        QCOMPARE(model->index(2, 0).data(OCC::ActivityListModel::FileNameRole).toString(), u"old.pdf"_s);
        QCOMPARE(model->index(2, 0).data(OCC::ActivityListModel::TimeSectionRole).toString(), u"week"_s);
        QCOMPARE(model->issueCount(), 1);
    }

    void testTimelineFilterAndSearch()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        // Different changes, so they are not folded into one group
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"report.pdf"_s, u"file_changed"_s, now, 9101));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"photo.jpg"_s, u"file_created"_s, now.addSecs(-10), 9102));
        sourceModel->addNotificationToActivityList(exampleNotificationActivity(accountState->account()->displayName(), 9103));
        model->refreshTimes();
        QCOMPARE(model->rowCount(), 3);
        QCOMPARE(model->messageCount(), 1);

        model->setCategoryFilter(u"messages"_s);
        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->index(0, 0).data(OCC::ActivityListModel::CategoryRole).toString(), u"message"_s);

        model->setCategoryFilter(u"files"_s);
        QCOMPARE(model->rowCount(), 2);

        model->setCategoryFilter(u"issues"_s);
        QCOMPARE(model->rowCount(), 0);

        model->setCategoryFilter(u"all"_s);
        model->setSearchText(u"REPORT"_s);
        QCOMPARE(visibleFileNames(model), QStringList{u"report.pdf"_s});

        model->setSearchText(u"does-not-exist"_s);
        QCOMPARE(model->rowCount(), 0);

        model->setSearchText({});
        QCOMPARE(model->rowCount(), 3);
    }

    void testTimelineGroupsSimilarChanges()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        // Three files created in the same folder within moments fold into one row
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/a.jpg"_s, u"file_created"_s, now.addSecs(-30), 9201));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/b.jpg"_s, u"file_created"_s, now.addSecs(-20), 9202));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/c.jpg"_s, u"file_created"_s, now.addSecs(-10), 9203));
        // Different folder and different change: not part of the group
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Other/d.jpg"_s, u"file_created"_s, now.addSecs(-5), 9204));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/e.jpg"_s, u"file_deleted"_s, now.addSecs(-40), 9205));
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 3);
        QModelIndex head;
        for (auto row = 0; row < model->rowCount(); ++row) {
            const auto index = model->index(row, 0);
            if (index.data(OCC::SortedActivityListModel::GroupCountRole).toInt() > 0) {
                head = index;
            }
        }
        QVERIFY(head.isValid());
        QCOMPARE(head.data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 3);
        QCOMPARE(head.data(OCC::ActivityListModel::FileNameRole).toString(), u"c.jpg"_s); // newest is the head
        QCOMPARE(head.data(OCC::SortedActivityListModel::GroupFolderRole).toString(), u"Trip"_s);

        // Expanding keeps the "3 files" row and lists the members inside it, newest first
        const auto headRow = head.row();
        model->toggleGroup(head.data(OCC::SortedActivityListModel::GroupKeyRole).toString());
        QCOMPARE(model->rowCount(), 3);
        QVERIFY(model->index(headRow, 0).data(OCC::SortedActivityListModel::GroupExpandedRole).toBool());
        const auto members = model->index(headRow, 0).data(OCC::SortedActivityListModel::GroupMembersRole).toList();
        QCOMPARE(members.size(), 3);
        QCOMPARE(members.at(0).toMap().value(u"fileName"_s).toString(), u"c.jpg"_s);
        QCOMPARE(members.at(2).toMap().value(u"fileName"_s).toString(), u"a.jpg"_s);
        QCOMPARE(members.at(2).toMap().value(u"objectIndex"_s).toInt(), -1);

        model->toggleGroup(head.data(OCC::SortedActivityListModel::GroupKeyRole).toString());
        QVERIFY(!model->index(headRow, 0).data(OCC::SortedActivityListModel::GroupExpandedRole).toBool());

        // Searching never hides matches inside a folded group
        model->setSearchText(u"b.jpg"_s);
        QCOMPARE(visibleFileNames(model), QStringList{u"b.jpg"_s});
    }

    void testTimelineGroupingCanBeTurnedOff()
    {
        const auto model = timelineModel();
        QVERIFY(model->grouping()); // on by default
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/a.jpg"_s, u"file_created"_s, now.addSecs(-30), 9301));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/b.jpg"_s, u"file_created"_s, now.addSecs(-20), 9302));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/c.jpg"_s, u"file_created"_s, now.addSecs(-10), 9303));
        model->refreshTimes();
        QCOMPARE(model->rowCount(), 1);

        // Off: every change is a row of its own, none of them is a group
        QSignalSpy groupingSpy(model.data(), &OCC::SortedActivityListModel::groupingChanged);
        model->setGrouping(false);
        QCOMPARE(groupingSpy.count(), 1);
        QCOMPARE(visibleFileNames(model), (QStringList{u"c.jpg"_s, u"b.jpg"_s, u"a.jpg"_s}));
        for (auto row = 0; row < model->rowCount(); ++row) {
            QCOMPARE(model->index(row, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 0);
            QVERIFY(model->index(row, 0).data(OCC::SortedActivityListModel::GroupMembersRole).toList().isEmpty());
        }

        // The choice is remembered for the next activity window
        const auto nextModel = timelineModel();
        QVERIFY(!nextModel->grouping());

        model->setGrouping(true);
        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 3);
        QVERIFY(timelineModel()->grouping());

        // Other lists (tray, file activity) never touch the saved choice
        const auto plainModel = testingSortedALM();
        plainModel->setGrouping(false);
        QVERIFY(timelineModel()->grouping());
    }

    // The window's footer shows loading and "Load older activities", with or without filters
    void testTimelineHidesPlaceholders()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"a.pdf"_s, u"file_changed"_s, QDateTime::currentDateTime(), 9401));
        OCC::Activity moreEntry;
        moreEntry._type = OCC::Activity::DummyMoreActivitiesAvailableType;
        moreEntry._accName = accountState->account()->displayName();
        moreEntry._id = -1;
        moreEntry._dateTime = QDateTime::currentDateTime();
        sourceModel->addSyncFileItemToActivityList(moreEntry);
        model->refreshTimes();

        const auto hasMoreEntry = [&model] {
            for (auto row = 0; row < model->rowCount(); ++row) {
                const auto activity = model->index(row, 0).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>();
                if (activity._type == OCC::Activity::DummyMoreActivitiesAvailableType) {
                    return true;
                }
            }
            return false;
        };
        QVERIFY(!hasMoreEntry());
        QCOMPARE(model->rowCount(), 1);
        model->setCategoryFilter(u"messages"_s);
        QVERIFY(!hasMoreEntry());
    }

    void testTimelineKeepsViewPositionWhenActivitiesArrive()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/a.jpg"_s, u"file_created"_s, now.addSecs(-30), 9501));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/b.jpg"_s, u"file_created"_s, now.addSecs(-25), 9505));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Other/b.jpg"_s, u"file_changed"_s, now.addSecs(-3600), 9502));
        model->refreshTimes();
        QCOMPARE(model->rowCount(), 3);

        // QML views reset (and scroll to the top) on a model reset or on a layout change without a sort hint
        QSignalSpy resetSpy(model.get(), &QAbstractItemModel::modelReset);
        QSignalSpy layoutSpy(model.get(), &QAbstractItemModel::layoutChanged);
        const auto layoutChangesWithoutHint = [&layoutSpy] {
            return std::count_if(layoutSpy.cbegin(), layoutSpy.cend(), [](const QList<QVariant> &arguments) {
                return arguments.at(1).value<QAbstractItemModel::LayoutChangeHint>() == QAbstractItemModel::NoLayoutChangeHint;
            });
        };

        // An older page arrives, with a change that joins an existing group, and the window is focused again
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/c.jpg"_s, u"file_created"_s, now.addSecs(-20), 9503));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Old/d.jpg"_s, u"file_changed"_s, now.addDays(-40), 9504));
        QTRY_COMPARE(model->rowCount(), 3);
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 3);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 3);
        QCOMPARE(resetSpy.count(), 0);
        QCOMPARE(layoutChangesWithoutHint(), 0);
    }

    void testTimelineDoesNotFlashArrivingGroupMembers()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/a.jpg"_s, u"file_created"_s, now.addSecs(-30), 9601));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/b.jpg"_s, u"file_created"_s, now.addSecs(-25), 9602));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/c.jpg"_s, u"file_created"_s, now.addSecs(-20), 9603));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Other/x.jpg"_s, u"file_changed"_s, now.addSecs(-3600), 9604));
        model->refreshTimes();
        QCOMPARE(model->rowCount(), 2);
        const auto headKey = model->index(0, 0).data(OCC::SortedActivityListModel::GroupKeyRole).toString();

        // A view shows every row the model inserts; a member shown alone and then folded into its group flashes
        QSignalSpy insertedSpy(model.get(), &QAbstractItemModel::rowsInserted);
        QSignalSpy removedSpy(model.get(), &QAbstractItemModel::rowsRemoved);

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/d.jpg"_s, u"file_created"_s, now.addSecs(-35), 9605));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/e.jpg"_s, u"file_created"_s, now.addSecs(-40), 9606));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Else/y.pdf"_s, u"file_changed"_s, now.addSecs(-7200), 9607));

        // Before the regrouping, the members stay hidden and the group keeps its head
        QCOMPARE(model->rowCount(), 2);
        QCOMPARE(insertedSpy.count(), 0);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupKeyRole).toString(), headKey);

        QTRY_COMPARE(model->rowCount(), 3);
        QCOMPARE(removedSpy.count(), 0);
        auto insertedRows = 0;
        for (const auto &arguments : std::as_const(insertedSpy)) {
            insertedRows += arguments.at(2).toInt() - arguments.at(1).toInt() + 1;
        }
        QCOMPARE(insertedRows, 1);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 5);
    }

    void testRemoveAllServerNotifications()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto accountName = accountState->account()->displayName();

        sourceModel->addNotificationToActivityList(exampleNotificationActivity(accountName, 9301));
        sourceModel->addNotificationToActivityList(exampleNotificationActivity(accountName, 9302));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"keep.pdf"_s, u"file_changed"_s, QDateTime::currentDateTime(), 9303));
        QCOMPARE(sourceModel->rowCount(), 3);

        sourceModel->removeAllServerNotifications();
        QCOMPARE(sourceModel->rowCount(), 1);
        QCOMPARE(sourceModel->index(0, 0).data(OCC::ActivityListModel::FileNameRole).toString(), u"keep.pdf"_s);
    }

    void testTimelineDoesNotGroupTwoFiles()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/a.jpg"_s, u"file_created"_s, now.addSecs(-20), 9501));
        sourceModel->addSyncFileItemToActivityList(fileActivity(u"Trip/b.jpg"_s, u"file_created"_s, now.addSecs(-10), 9502));
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 2);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 0);
        QCOMPARE(model->index(1, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 0);
    }

    OCC::Activity serverFileActivity(const int id, const QString &fileAction, const QDateTime &dateTime, const QStringList &paths)
    {
        OCC::Activity activity;
        activity._type = OCC::Activity::ActivityType;
        activity._id = id;
        activity._accName = accountState->account()->displayName();
        activity._objectType = u"files"_s;
        activity._objectId = id;
        activity._fileAction = fileAction;
        activity._isCurrentUserFileActivity = true;
        activity._dateTime = dateTime;
        activity._file = paths.first();
        for (auto i = 0; i < paths.size(); ++i) {
            activity._objects.append({id * 100 + i, paths.at(i)});
        }
        activity._isMultiObjectActivity = paths.size() > 1;
        return activity;
    }

    void testTimelineGroupsWholeOperation()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        // The server splits one bulk change into several activities; they are one operation
        sourceModel->addSyncFileItemToActivityList(
            serverFileActivity(9701,
                               u"file_changed"_s,
                               now.addSecs(-15),
                               {u"/Notes/1.json"_s, u"/Notes/2.json"_s, u"/Notes/3.json"_s, u"/Notes/4.json"_s, u"/Notes/5.json"_s}));
        sourceModel->addSyncFileItemToActivityList(
            serverFileActivity(9702, u"file_changed"_s, now.addSecs(-10), {u"/Notes/6.json"_s, u"/Notes/7.json"_s, u"/Notes/8.json"_s, u"/Notes/9.json"_s}));
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9703, u"file_changed"_s, now.addSecs(-5), {u"/Notes/10.json"_s}));
        // The same change after a long pause is another operation
        sourceModel->addSyncFileItemToActivityList(
            serverFileActivity(9704, u"file_changed"_s, now.addSecs(-3600), {u"/Notes/a.json"_s, u"/Notes/b.json"_s, u"/Notes/c.json"_s}));
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 2);
        const auto head = model->index(0, 0);
        QCOMPARE(head.data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 10);
        const auto members = head.data(OCC::SortedActivityListModel::GroupMembersRole).toList();
        QCOMPARE(members.size(), 10);
        QCOMPARE(members.at(0).toMap().value(u"fileName"_s).toString(), u"10.json"_s);
        QCOMPARE(members.at(1).toMap().value(u"fileName"_s).toString(), u"6.json"_s);
        QCOMPARE(members.at(1).toMap().value(u"objectIndex"_s).toInt(), 0);
        QVERIFY(!members.at(1).toMap().value(u"exactTime"_s).toString().isEmpty());
        QCOMPARE(model->index(1, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 3);

        // The group stays expanded when a newer change of the same operation arrives
        const auto key = head.data(OCC::SortedActivityListModel::GroupKeyRole).toString();
        model->toggleGroup(key);
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9705, u"file_changed"_s, now, {u"/Notes/11.json"_s}));
        model->refreshTimes();
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupKeyRole).toString(), key);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 11);
        QVERIFY(model->index(0, 0).data(OCC::SortedActivityListModel::GroupExpandedRole).toBool());
    }

    void testTimelineJoinsActivitiesTheServerSplit()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();
        const auto files = [](const QString &folder, const QString &prefix, const int count) {
            QStringList paths;
            for (auto i = 1; i <= count; ++i) {
                paths.append(u"/%1/%2%3.jpg"_s.arg(folder, prefix).arg(i));
            }
            return paths;
        };

        // Too long before the next change for the server to have merged them
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9950, u"file_created"_s, now.addSecs(-20000), files(u"Photos"_s, u"z"_s, 2)));
        // The server merges at most five files: one upload spread over an hour, in several folders
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9951, u"file_created"_s, now.addSecs(-7200), files(u"Photos/2026"_s, u"a"_s, 5)));
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9952, u"file_created"_s, now.addSecs(-5400), files(u"Photos/2025"_s, u"b"_s, 5)));
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9953, u"file_created"_s, now.addSecs(-3600), files(u"Photos"_s, u"c"_s, 3)));
        // Something else happened on the server in between: the next upload is another operation
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9954, u"shared"_s, now.addSecs(-3000), {u"/Photos"_s}));
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9955, u"file_created"_s, now.addSecs(-2000), files(u"Photos"_s, u"d"_s, 3)));
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 4);
        const auto row = [&model](const int position) {
            return model->index(position, 0);
        };
        QCOMPARE(row(0).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id, 9955);
        QCOMPARE(row(0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 3);
        QCOMPARE(row(1).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id, 9954);
        QCOMPARE(row(2).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id, 9953);
        QCOMPARE(row(2).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 13);
        QCOMPARE(row(2).data(OCC::SortedActivityListModel::GroupMembersRole).toList().size(), 13);
        // Named after the folder holding all its files
        QCOMPARE(row(2).data(OCC::SortedActivityListModel::GroupFolderRole).toString(), u"Photos"_s);
        QCOMPARE(row(3).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id, 9950);
        QCOMPARE(row(3).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 0);
    }

    // The server reports an app file by file, five files per activity; read in, each activity names the app.
    // The app is one file: one row, not one per server activity.
    void testTimelineListsAnAppOnce()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();

        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9980, u"file_created"_s, now.addSecs(-120), {u"/A/Latest.app"_s}));
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9981, u"file_created"_s, now.addSecs(-90), {u"/A/Latest.app"_s}));
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9982, u"file_created"_s, now.addSecs(-60), {u"/A/Latest.app"_s}));
        model->refreshTimes();

        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->index(0, 0).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id, 9982);
        // Shown as the app's own row, not as a group of one file
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 0);
        QCOMPARE(model->index(0, 0).data(OCC::ActivityListModel::FileNameRole).toString(), u"Latest.app"_s);

        // With a file next to it: two files, each listed once
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9983, u"file_created"_s, now.addSecs(-30), {u"/A/Latest.app"_s, u"/A/notes.txt"_s}));
        model->refreshTimes();
        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 2);
        const auto members = model->index(0, 0).data(OCC::SortedActivityListModel::GroupMembersRole).toList();
        QCOMPARE(members.size(), 2);
        QCOMPARE(members.at(0).toMap().value(u"fileName"_s).toString(), u"Latest.app"_s);
        QCOMPARE(members.at(1).toMap().value(u"fileName"_s).toString(), u"notes.txt"_s);
    }

    // Steady syncing: a five-file server activity every two hours for three days, nothing else in between.
    // Joining the split server activities must not chain all of it into one group listed under "Today".
    void testTimelineServerSplitsDoNotChainAcrossDays()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();
        constexpr auto activities = 36;
        constexpr auto hoursApart = 2;
        constexpr auto filesEach = 5;
        constexpr auto firstId = 9960;
        for (auto i = 0; i < activities; ++i) {
            QStringList paths;
            for (auto file = 1; file <= filesEach; ++file) {
                paths.append(u"/Sync/%1-%2.txt"_s.arg(i).arg(file));
            }
            sourceModel->addSyncFileItemToActivityList(
                serverFileActivity(firstId + activities - i, u"file_changed"_s, now.addSecs(-3600 * hoursApart * i), paths));
        }
        model->refreshTimes();

        QSet<QString> sections;
        for (auto row = 0; row < model->rowCount(); ++row) {
            const auto index = model->index(row, 0);
            sections.insert(index.data(OCC::ActivityListModel::TimeSectionRole).toString());
            // At most what fits in the server's three hours: two of these activities
            QVERIFY2(index.data(OCC::SortedActivityListModel::GroupCountRole).toInt() <= 2 * filesEach,
                     qPrintable(u"row %1: %2 files"_s.arg(row).arg(index.data(OCC::SortedActivityListModel::GroupCountRole).toInt())));
        }
        QVERIFY(sections.contains(u"yesterday"_s));
        QVERIFY(model->rowCount() >= activities / 2);
    }

    static QJsonDocument activitiesReply(const int firstId, const int count, const QDateTime &newest, const QString &type, const int secondsApart)
    {
        QJsonArray activities;
        for (auto i = 0; i < count; ++i) {
            const auto id = firstId - i;
            const auto path = u"/Upload/file%1.jpg"_s.arg(id);
            activities.append(QJsonObject{
                {u"activity_id"_s, id},
                {u"type"_s, type},
                {u"object_type"_s, u"files"_s},
                {u"object_name"_s, path},
                {u"objects"_s, QJsonObject{{QString::number(id), path}}},
                {u"subject"_s, u"You changed %1"_s.arg(path)},
                {u"datetime"_s, newest.addSecs(-secondsApart * i).toString(Qt::ISODate)},
            });
        }
        return QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, activities}}}});
    }

    // A page of the window is 100 rows of server activities, a group counting once. A big upload is one group
    // of thousands of server activities: pages of it add no row, so loading goes on until the rows are there.
    void testPagesAreRowsNotActivities()
    {
        const auto connectedAccount = OCC::Account::create();
        connectedAccount->setCredentials(new FakeCredentials{fakeQnam.data()});
        connectedAccount->setUrl(QUrl(u"http://example.de"_s));
        connectedAccount->setCapabilities(QVariantMap{{u"activity"_s, QVariantMap{}}});
        FakeAccountState connectedState(connectedAccount);
        auto sourceModel = new TestingALM;
        sourceModel->setAccountState(&connectedState);
        sourceModel->countFetchJobsOnly = true;
        OCC::SortedActivityListModel model;
        model.setSourceModel(sourceModel);
        model.setTimeline(true);
        const auto now = QDateTime::currentDateTime();
        constexpr auto pageSize = 100;
        constexpr auto uploadSecondsApart = 20;
        // Too far apart to join: each one is a row of its own
        constexpr auto separateSecondsApart = 4 * 60 * 60;

        const auto uploadPage = [&](const int page) {
            return activitiesReply(30000 - page * pageSize,
                                   pageSize,
                                   now.addSecs(-uploadSecondsApart * pageSize * page),
                                   u"file_created"_s,
                                   uploadSecondsApart);
        };
        // The first page of the model: all of it one group, one row, so the window loads on
        sourceModel->ingestActivitiesForTest(uploadPage(0).object().value(u"ocs"_s).toObject().value(u"data"_s).toArray());
        QCoreApplication::processEvents();
        QCOMPARE(model.rowCount(), 1);
        QVERIFY(model.loadingOlderActivities());
        QCOMPARE(sourceModel->fetchJobsStarted, 1);
        // The row count does not move, so the window shows how many activities arrived
        QCOMPARE(model.activitiesReadWhileLoading(), pageSize);
        QSignalSpy readSpy(&model, &OCC::SortedActivityListModel::activitiesReadWhileLoadingChanged);

        // More of the same upload: still one row
        sourceModel->receiveActivitiesForTest(uploadPage(1), 200);
        QCoreApplication::processEvents();
        QCOMPARE(model.rowCount(), 1);
        QVERIFY(model.loadingOlderActivities());
        QCOMPARE(sourceModel->fetchJobsStarted, 2);
        QCOMPARE(model.activitiesReadWhileLoading(), 2 * pageSize);
        QCOMPARE(readSpy.count(), 1);

        // A hundred separate changes: the page has its rows
        sourceModel->receiveActivitiesForTest(activitiesReply(29700, pageSize, now.addDays(-3), u"file_deleted"_s, separateSecondsApart), 200);
        QCoreApplication::processEvents();
        QCOMPARE(model.rowCount(), 1 + pageSize);
        QVERIFY(!model.loadingOlderActivities());
        QCOMPARE(sourceModel->fetchJobsStarted, 2);
        QCOMPARE(model.activitiesReadWhileLoading(), 0);
        QCOMPARE(model.index(1, 0).data(OCC::ActivityListModel::TimeSectionRole).toString(), u"week"_s);

        // "Load older": the next hundred rows, until nothing older is left
        model.loadOlderActivities();
        QVERIFY(model.loadingOlderActivities());
        QCOMPARE(sourceModel->fetchJobsStarted, 3);
        QCOMPARE(model.activitiesReadWhileLoading(), 0);
        sourceModel->receiveActivitiesForTest(QJsonDocument(), 304);
        QCoreApplication::processEvents();
        QVERIFY(!model.loadingOlderActivities());
        QCOMPARE(sourceModel->fetchJobsStarted, 3);

        model.setSourceModel(nullptr);
        delete sourceModel;
    }

    void testSearchMatchesFileNamesOnly()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        const auto now = QDateTime::currentDateTime();
        sourceModel->addSyncFileItemToActivityList(
            serverFileActivity(9901, u"file_created"_s, now.addSecs(-10), {u"/Docs/a.json"_s, u"/Docs/b.txt"_s, u"/Docs/c.json"_s}));
        sourceModel->addSyncFileItemToActivityList(
            serverFileActivity(9902, u"file_created"_s, now.addSecs(-3600), {u"/Docs/d.json"_s, u"/Docs/e.json"_s, u"/Docs/f.json"_s}));
        // Only the folder name contains the text: not a match
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9903, u"file_created"_s, now.addSecs(-7200), {u"/txt-notes/g.json"_s}));
        model->refreshTimes();
        QCOMPARE(model->rowCount(), 3);

        model->setSearchText(u"TXT"_s);
        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->index(0, 0).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id, 9901);
        // Searching never folds: no group row
        QCOMPARE(model->index(0, 0).data(OCC::SortedActivityListModel::GroupCountRole).toInt(), 0);
    }

    void testDeletedFileLinksToDeletedFiles()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());
        sourceModel->addSyncFileItemToActivityList(serverFileActivity(9801, u"file_deleted"_s, QDateTime::currentDateTime(), {u"/Old/report.pdf"_s}));
        model->refreshTimes();

        const auto activityIndex = model->index(0, 0).data(OCC::ActivityListModel::ActivityIndexRole).toInt();
        const auto info = sourceModel->activityFileInfo(activityIndex);
        QVERIFY(info.value(u"isDeleted"_s).toBool());
        QVERIFY(!info.value(u"hasLocalFile"_s).toBool());
        sourceModel->copyActivityLink(activityIndex);
        const auto link = QGuiApplication::clipboard()->text();
        QVERIFY2(link.endsWith(u"/apps/files/trashbin/9801?dir=/"_s) && !link.contains(u"index.php"_s), qPrintable(link));

        // Servers without pretty URLs: their own links show it, and the deleted files link follows
        auto withIndexPhp = serverFileActivity(9802, u"file_created"_s, QDateTime::currentDateTime(), {u"/Old/new.pdf"_s});
        withIndexPhp._link = QUrl(u"https://example.com/index.php/apps/files/?dir=/Old"_s);
        sourceModel->addSyncFileItemToActivityList(withIndexPhp);
        auto deletedIndex = -1;
        for (auto row = 0; row < sourceModel->rowCount(); ++row) {
            if (sourceModel->index(row, 0).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._id == 9801) {
                deletedIndex = row;
            }
        }
        sourceModel->copyActivityLink(deletedIndex);
        QVERIFY2(QGuiApplication::clipboard()->text().endsWith(u"/index.php/apps/files/trashbin/9801?dir=/"_s),
                 qPrintable(QGuiApplication::clipboard()->text()));
    }

    void testServerActivityWithSeveralFiles()
    {
        const auto model = timelineModel();
        const auto sourceModel = dynamic_cast<TestingALM *>(model->sourceModel());

        OCC::Activity activity;
        activity._type = OCC::Activity::ActivityType;
        activity._id = 9601;
        activity._accName = accountState->account()->displayName();
        activity._objectType = u"files"_s;
        activity._fileAction = u"file_created"_s;
        activity._dateTime = QDateTime::currentDateTime();
        activity._file = u"/Books/page-1.txt"_s;
        activity._objects = {{11, u"/Books/page-1.txt"_s}, {12, u"/Books/page-2.txt"_s}, {13, u"/Books/page-3.png"_s}};
        activity._isMultiObjectActivity = true;
        sourceModel->addSyncFileItemToActivityList(activity);
        model->refreshTimes();

        const auto index = model->index(0, 0);
        QCOMPARE(index.data(OCC::ActivityListModel::FileNameRole).toString(), u"3 files"_s);
        QCOMPARE(index.data(OCC::ActivityListModel::ObjectCountRole).toInt(), 3);
        const auto objects = index.data(OCC::ActivityListModel::ObjectsRole).toList();
        QCOMPARE(objects.size(), 3);
        QCOMPARE(objects.at(2).toMap().value(u"fileName"_s).toString(), u"page-3.png"_s);
        QCOMPARE(objects.at(2).toMap().value(u"folder"_s).toString(), u"Books"_s);
        QCOMPARE(objects.at(2).toMap().value(u"fileId"_s).toLongLong(), 13);

        // It expands like a folded group
        const auto key = index.data(OCC::SortedActivityListModel::GroupKeyRole).toString();
        QVERIFY(!key.isEmpty());
        model->toggleGroup(key);
        QVERIFY(model->index(0, 0).data(OCC::SortedActivityListModel::GroupExpandedRole).toBool());

        // Each file has its own link; files that are not on this computer report no local file
        const auto info = sourceModel->activityFileInfo(index.data(OCC::ActivityListModel::ActivityIndexRole).toInt(), 2);
        QVERIFY(info.value(u"hasLink"_s).toBool());
        QVERIFY(!info.value(u"hasLocalFile"_s).toBool());
        const auto invalid = sourceModel->activityFileInfo(index.data(OCC::ActivityListModel::ActivityIndexRole).toInt(), 7);
        QVERIFY(!invalid.value(u"hasLink"_s).toBool());
    }
};

QTEST_MAIN(TestSortedActivityListModel)
#include "testsortedactivitylistmodel.moc"
