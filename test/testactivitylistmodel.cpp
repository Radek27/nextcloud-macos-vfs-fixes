/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "activitylistmodeltestutils.h"
#include "syncenginetestutils.h"
#include "syncresult.h"

#include <QAbstractItemModelTester>
#include <QDesktopServices>
#include <QElapsedTimer>
#include <QSignalSpy>
#include <QTest>

using namespace ActivityListModelTestUtils;
using namespace Qt::StringLiterals;

class TestActivityListModel : public QObject
{
    Q_OBJECT

public:
    TestActivityListModel() = default;
    ~TestActivityListModel() override
    {
        OCC::AccountManager::instance()->deleteAccount(accountState.data());
    }

    QScopedPointer<FakeQNAM> fakeQnam;
    OCC::AccountPtr account;
    QScopedPointer<OCC::AccountState> accountState;

    OCC::Activity testNotificationActivity;
    OCC::Activity testSyncResultErrorActivity;
    OCC::Activity testSyncFileItemActivity;

    static constexpr int searchResultsReplyDelay = 100;

    QSharedPointer<TestingALM> testingALM() {
        QSharedPointer<TestingALM> model(new TestingALM);
        model->setAccountState(accountState.data());
        QAbstractItemModelTester modelTester(model.data());

        return model;
    }

    void testActivityAdd(void(OCC::ActivityListModel::*addingMethod)(const OCC::Activity&, OCC::ActivityListModel::ErrorType), OCC::Activity &activity) {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        (model.data()->*addingMethod)(activity, OCC::ActivityListModel::ErrorType::SyncError);
        QCOMPARE(model->rowCount(), 1);

        const auto index = model->index(0, 0);
        QVERIFY(index.isValid());
    }

    void testActivityAdd(void(OCC::ActivityListModel::*addingMethod)(const OCC::Activity&), OCC::Activity &activity) {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        (model.data()->*addingMethod)(activity);
        QCOMPARE(model->rowCount(), 1);

        const auto index = model->index(0, 0);
        QVERIFY(index.isValid());
    }

    void testActivityAdd(void(OCC::ActivityListModel::*addingMethod)(const OCC::Activity&, OCC::ActivityListModel::ErrorType), OCC::Activity &activity, OCC::ActivityListModel::ErrorType type) {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        (model.data()->*addingMethod)(activity, type);
        QCOMPARE(model->rowCount(), 1);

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
                                       this,
                                       searchResultsReplyDelay);
        });

        OCC::AccountManager::instance()->addAccount(account);

        const auto accName = accountState->account()->displayName();
        const auto accUrl = accountState->account()->url();

        testNotificationActivity = exampleNotificationActivity(accName);
        testSyncResultErrorActivity = exampleSyncResultErrorActivity(accName);
        testSyncFileItemActivity = exampleSyncFileItemActivity(accName, accUrl);
    };

    // Test receiving activity from server
    void testFetchingRemoteActivity() {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        model->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());
        model->startFetchJob();
        QSignalSpy activitiesJob(model.data(), &TestingALM::activitiesProcessed);
        QVERIFY(activitiesJob.wait(3000));
        QCOMPARE(model->rowCount(), 50);
    };

    static QJsonArray fileActivitiesJson(const int firstId, const int count, const QDateTime &newest)
    {
        QJsonArray activities;
        for (auto i = 0; i < count; ++i) {
            activities.append(QJsonObject{
                {u"activity_id"_s, firstId - i},
                {u"type"_s, u"file_changed"_s},
                {u"object_type"_s, u"files"_s},
                {u"subject"_s, u"You changed file.txt"_s},
                {u"datetime"_s, newest.addSecs(-3600 * i).toString(Qt::ISODate)},
            });
        }
        return activities;
    }

    [[nodiscard]] static int moreEntries(const QSharedPointer<TestingALM> &model)
    {
        auto count = 0;
        for (auto row = 0; row < model->rowCount(); ++row) {
            if (model->index(row, 0).data(OCC::ActivityListModel::ActivityRole).value<OCC::Activity>()._type
                == OCC::Activity::DummyMoreActivitiesAvailableType) {
                ++count;
            }
        }
        return count;
    }

    // The list stops at the limit; loading older activities continues with the next ones, of any age
    void testLoadOlderActivities()
    {
        const auto model = testingALM();
        model->ingestActivitiesForTest(fileActivitiesJson(50000, 150, QDateTime::currentDateTime()));
        QCOMPARE(model->rowCount(), model->maxPossibleActivities());
        QCOMPARE(moreEntries(model), 1);

        model->loadOlderActivities();
        QCOMPARE(moreEntries(model), 0);
        // Older than the usual 30 days: still listed now
        model->ingestActivitiesForTest(fileActivitiesJson(49900, 150, QDateTime::currentDateTime().addDays(-60)));
        QCOMPARE(model->rowCount(), 2 * model->maxActivities() + 1);
        QCOMPARE(moreEntries(model), 1);
    }

    // A refresh adds the new activities on top and leaves the paging position alone, so "Load older" goes on
    // below the oldest listed activity instead of fetching the newest ones again
    void testRefreshKeepsPagingPosition()
    {
        const auto model = testingALM();
        const auto now = QDateTime::currentDateTime();
        model->ingestActivitiesForTest(fileActivitiesJson(50000, 150, now));
        QCOMPARE(model->currentItem(), 49901);
        QVERIFY(model->olderActivitiesAvailable());

        model->beginRefreshForTest();
        // Five new activities, then ones already listed
        model->ingestActivitiesForTest(fileActivitiesJson(50005, 50, now.addSecs(5 * 3600)));
        QVERIFY(!model->refreshingForTest());
        QCOMPARE(model->currentItem(), 49901);
        QCOMPARE(model->rowCount(), model->maxActivities() + 5 + 1);
        // The new rows come after the "more" entry in the list, which must not add a second one
        QCOMPARE(moreEntries(model), 1);
        QVERIFY(model->olderActivitiesAvailable());

        model->loadOlderActivities();
        QCOMPARE(model->currentItem(), 49901);
        model->ingestActivitiesForTest(fileActivitiesJson(49900, 150, now.addDays(-60)));
        QCOMPARE(model->rowCount(), 2 * model->maxActivities() + 5 + 1);
        QCOMPARE(model->currentItem(), 49801);
        QCOMPARE(model->oldestLoadedActivityTime().toSecsSinceEpoch(), now.addDays(-60).addSecs(-3600 * 99).toSecsSinceEpoch());
    }

    // A failed request shows "try again" instead of ending the list for good
    void testFailedFetchCanBeRetried()
    {
        const auto model = testingALM();
        model->ingestActivitiesForTest(fileActivitiesJson(50000, 150, QDateTime::currentDateTime()));
        model->loadOlderActivities();

        model->receiveActivitiesForTest(QJsonDocument(), 0);
        QVERIFY(model->activityLoadFailed());
        QVERIFY(!model->allActivitiesLoaded());
        QVERIFY(!model->olderActivitiesAvailable());

        model->loadOlderActivities();
        QVERIFY(!model->activityLoadFailed());
        QCOMPARE(model->currentItem(), 49901);
    }

    // 304 Not Modified: nothing older on the server
    void testEndOfActivities()
    {
        const auto model = testingALM();
        model->ingestActivitiesForTest(fileActivitiesJson(50000, 150, QDateTime::currentDateTime()));
        model->loadOlderActivities();

        model->receiveActivitiesForTest(QJsonDocument(), 304);
        QVERIFY(model->allActivitiesLoaded());
        QVERIFY(!model->activityLoadFailed());
        QVERIFY(!model->olderActivitiesAvailable());
        QCOMPARE(moreEntries(model), 0);
    }

    // "Load older activities" fills the whole page itself: a part of it may add no new row to the view
    // (its activities join groups already listed), and the view asks for more only when rows show up
    void testLoadOlderFetchesTheWholePage()
    {
        const auto model = testingALM();
        model->countFetchJobsOnly = true;
        const auto now = QDateTime::currentDateTime();
        model->ingestActivitiesForTest(fileActivitiesJson(50000, 150, now));
        model->loadOlderActivities();
        // (the test account is not connected, so the press itself sends nothing here)
        model->fetchJobsStarted = 0;

        // First half of the page: the next half is requested right away
        model->receiveActivitiesForTest(QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, fileActivitiesJson(49900, 50, now.addDays(-60))}}}}), 200);
        QCOMPARE(model->fetchJobsStarted, 1);
        QVERIFY(model->olderActivitiesAvailable());

        // Second half: the page is full, so it stops until the next press
        model->receiveActivitiesForTest(QJsonDocument(QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, fileActivitiesJson(49850, 50, now.addDays(-61))}}}}), 200);
        QCOMPARE(model->fetchJobsStarted, 1);
        QCOMPARE(model->currentItem(), 49801);
        QVERIFY(model->olderActivitiesAvailable());
    }

    // Test receiving activity from local user action
    void testLocalSyncFileAction() {
        testActivityAdd(&TestingALM::addSyncFileItemToActivityList, testSyncFileItemActivity);
    };

    void testAddNotification() {
        testActivityAdd(&TestingALM::addNotificationToActivityList, testNotificationActivity);
    };

    void testAddError() {
        testActivityAdd(&TestingALM::addErrorToActivityList, testSyncResultErrorActivity, OCC::ActivityListModel::ErrorType::SyncError);
    };

    void testRemoveOutdatedNotifications() {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        const auto removeAndAddNotifications = [&model](const OCC::ActivityList &activities) -> void {
            // this is pretty much the core logic of dealing with the retrieved notifications from User::slotBuildNotificationDisplay
            model->removeOutdatedNotifications(activities);

            for (const auto &activity : activities) {
                model->addNotificationToActivityList(activity);
            }
        };

        const auto accName = accountState->account()->displayName();
        const auto notificationOne = exampleNotificationActivity(accName, 1);
        const auto notificationTwo = exampleNotificationActivity(accName, 2);
        const auto notificationThree = exampleNotificationActivity(accName, 3);

        removeAndAddNotifications({notificationOne});
        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->activityList().count(notificationOne), 1);
        QCOMPARE(model->activityList().count(notificationTwo), 0);
        QCOMPARE(model->activityList().count(notificationThree), 0);

        removeAndAddNotifications({notificationOne, notificationTwo});
        QCOMPARE(model->rowCount(), 2);
        QCOMPARE(model->activityList().count(notificationOne), 1);
        QCOMPARE(model->activityList().count(notificationTwo), 1);
        QCOMPARE(model->activityList().count(notificationThree), 0);

        removeAndAddNotifications({notificationOne, notificationThree});
        QCOMPARE(model->rowCount(), 2);
        QCOMPARE(model->activityList().count(notificationOne), 1);
        QCOMPARE(model->activityList().count(notificationTwo), 0);
        QCOMPARE(model->activityList().count(notificationThree), 1);

        removeAndAddNotifications({notificationThree});
        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->activityList().count(notificationOne), 0);
        QCOMPARE(model->activityList().count(notificationTwo), 0);
        QCOMPARE(model->activityList().count(notificationThree), 1);

        removeAndAddNotifications({});
        QCOMPARE(model->rowCount(), 0);
        QCOMPARE(model->activityList().count(notificationOne), 0);
        QCOMPARE(model->activityList().count(notificationTwo), 0);
        QCOMPARE(model->activityList().count(notificationThree), 0);
    }

    // Test removing activity from list
    void testRemoveActivityWithRow() {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        model->addNotificationToActivityList(testNotificationActivity);
        QCOMPARE(model->rowCount(), 1);

        model->removeActivityFromActivityList(0);
        QCOMPARE(model->rowCount(), 0);
    }

    void testRemoveActivityWithActivity() {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        model->addNotificationToActivityList(testNotificationActivity);
        QCOMPARE(model->rowCount(), 1);

        model->removeActivityFromActivityList(testNotificationActivity);
        QCOMPARE(model->rowCount(), 0);
    }

    void testDummyFetchingActivitiesActivity() {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        model->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());
        model->startFetchJob();

        // Check for the dummy before activities have arrived
        QCOMPARE(model->rowCount(), 1);

        QSignalSpy activitiesJob(model.data(), &TestingALM::activitiesProcessed);
        QVERIFY(activitiesJob.wait(3000));
        // Test the dummy was removed
        QCOMPARE(model->rowCount(), 50);
    }

    // Test getting the data from the model
    void testData() {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);

        model->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());
        model->startFetchJob();
        QSignalSpy activitiesJob(model.data(), &TestingALM::activitiesProcessed);
        QVERIFY(activitiesJob.wait(3000));
        QCOMPARE(model->rowCount(), 50);

        model->addSyncFileItemToActivityList(testSyncFileItemActivity);
        QCOMPARE(model->rowCount(), 51);

        model->addErrorToActivityList(testSyncResultErrorActivity, OCC::ActivityListModel::ErrorType::SyncError);
        QCOMPARE(model->rowCount(), 52);

        model->addNotificationToActivityList(testNotificationActivity);
        QCOMPARE(model->rowCount(), 53);

        // Test all rows for things in common
        for (int i = 0; i < model->rowCount(); i++) {
            const auto index = model->index(i, 0);

            auto text = index.data(OCC::ActivityListModel::ActionTextRole).toString();

            QVERIFY(index.data(OCC::ActivityListModel::ActionRole).canConvert<int>());
            const auto type = index.data(OCC::ActivityListModel::ActionRole).toInt();
            QVERIFY(type >= OCC::Activity::DummyFetchingActivityType);

            QVERIFY(!index.data(OCC::ActivityListModel::AccountRole).toString().isEmpty());
            QVERIFY(!index.data(OCC::ActivityListModel::ActionTextColorRole).toString().isEmpty());
            QVERIFY(!index.data(OCC::ActivityListModel::IconRole).toString().isEmpty());
            QVERIFY(!index.data(OCC::ActivityListModel::PointInTimeRole).toString().isEmpty());

            QVERIFY(index.data(OCC::ActivityListModel::ObjectTypeRole).canConvert<int>());
            QVERIFY(index.data(OCC::ActivityListModel::ObjectNameRole).canConvert<QString>());
            QVERIFY(index.data(OCC::ActivityListModel::ObjectIdRole).canConvert<int>());
            QVERIFY(index.data(OCC::ActivityListModel::ActionsLinksRole).canConvert<QList<QVariant>>());
            QVERIFY(index.data(OCC::ActivityListModel::ActionTextRole).canConvert<QString>());
            QVERIFY(index.data(OCC::ActivityListModel::MessageRole).canConvert<QString>());
            QVERIFY(index.data(OCC::ActivityListModel::LinkRole).canConvert<QUrl>());

            QVERIFY(index.data(OCC::ActivityListModel::ActionsLinksForActionButtonsRole).canConvert<QList<QVariant>>());

            QVERIFY(index.data(OCC::ActivityListModel::AccountConnectedRole).canConvert<bool>());
            QVERIFY(index.data(OCC::ActivityListModel::DisplayActions).canConvert<bool>());

            QVERIFY(index.data(OCC::ActivityListModel::TalkNotificationConversationTokenRole).canConvert<QString>());
            QVERIFY(index.data(OCC::ActivityListModel::TalkNotificationMessageIdRole).canConvert<QString>());
            QVERIFY(index.data(OCC::ActivityListModel::TalkNotificationMessageSentRole).canConvert<QString>());

            QVERIFY(index.data(OCC::ActivityListModel::ActivityRole).canConvert<OCC::Activity>());

            // Unfortunately, trying to check anything relating to filepaths causes a crash
            // when the folder manager is invoked by the model to look for the relevant file
        }
    };

    void testActivityActionsData()
    {
        const auto model = testingALM();
        QCOMPARE(model->rowCount(), 0);
        model->setCurrentItem(FakeRemoteActivityStorage::instance()->startingIdLast());

        int prevModelRowCount = model->rowCount();

        do {
            prevModelRowCount = model->rowCount();
            model->startFetchJob();
            QSignalSpy activitiesJob(model.data(), &TestingALM::activitiesProcessed);
            QVERIFY(activitiesJob.wait(3000));


            for (int i = prevModelRowCount; i < model->rowCount(); i++) {
                const auto index = model->index(i, 0);

                const auto actionsLinks = index.data(OCC::ActivityListModel::ActionsLinksRole).toList();
                if (!actionsLinks.isEmpty()) {
                    const auto actionsLinksContextMenu = index.data(OCC::ActivityListModel::ActionsLinksContextMenuRole).toList();

                    // context menu must be shorter than total action links
                    QVERIFY(actionsLinksContextMenu.isEmpty() || actionsLinksContextMenu.size() < actionsLinks.size());

                    // context menu must not contain the primary action
                    QVERIFY(std::all_of(std::begin(actionsLinksContextMenu), std::end(actionsLinksContextMenu),
                        [&actionsLinks](const QVariant &entry) {
                            auto ok = false;
                            const auto actionIndex = entry.toMap().value(QStringLiteral("actionIndex")).toInt(&ok);
                            return ok && actionIndex >= 0 && actionIndex < actionsLinks.size()
                                && !actionsLinks[actionIndex].value<OCC::ActivityLink>()._primary;
                        }));

                    const auto objectType = index.data(OCC::ActivityListModel::ObjectTypeRole).toString();

                    const auto actionButtonsLinks = index.data(OCC::ActivityListModel::ActionsLinksForActionButtonsRole).toList();

                    // Login attempt notification
                    if (objectType == QStringLiteral("2fa_id")) {
                        QVERIFY(actionsLinks.size() == 2);
                        QVERIFY(actionsLinks[0].value<OCC::ActivityLink>()._primary);
                        QVERIFY(!actionsLinks[1].value<OCC::ActivityLink>()._primary);
                        QVERIFY(actionsLinksContextMenu.isEmpty());
                    }

                    // Generate 2FA backup codes notification
                    if (objectType == QStringLiteral("create")) {
                        QVERIFY(actionsLinks.size() == 1);
                        QVERIFY(!actionsLinks[0].value<OCC::ActivityLink>()._primary);
                        QVERIFY(actionsLinksContextMenu.isEmpty());
                    }

                    // remote shares must have 'Accept' and 'Decline' actions
                    if (objectType == QStringLiteral("remote_share")) {
                        QVERIFY(actionsLinks.size() == 2);
                        QVERIFY(actionsLinks[0].value<OCC::ActivityLink>()._primary);
                        QVERIFY(actionsLinks[0].value<OCC::ActivityLink>()._verb == QStringLiteral("POST"));
                        QVERIFY(actionsLinks[1].value<OCC::ActivityLink>()._verb == QStringLiteral("DELETE"));
                    }

                    if ((objectType == QStringLiteral("chat") || objectType == QStringLiteral("call")
                            || objectType == QStringLiteral("room"))) {

                        auto replyActionPos = 0;
                        if (objectType == QStringLiteral("call")) {
                            replyActionPos = 1;
                        }

                        // both action links and buttons must contain a "REPLY" verb element as secondary action
                        QVERIFY(actionsLinks[replyActionPos].value<OCC::ActivityLink>()._verb == QStringLiteral("REPLY"));
                        QCOMPARE(actionButtonsLinks[replyActionPos].toMap().value(QStringLiteral("verb")).toString(), QStringLiteral("REPLY"));

                        // the first action button for chat must have image set
                        //QVERIFY(!actionButtonsLinks[replyActionPos].value<OCC::ActivityLink>()._imageSource.isEmpty());
                        //QVERIFY(!actionButtonsLinks[replyActionPos].value<OCC::ActivityLink>()._imageSourceHovered.isEmpty());

                        // logic for "chat" and other types of activities with multiple actions
                        if ((objectType == QStringLiteral("chat")
                                || (objectType != QStringLiteral("room") && objectType != QStringLiteral("call")))) {

                            // button's label for "chat" must be renamed to "Reply"
                            QCOMPARE(actionButtonsLinks[0].toMap().value(QStringLiteral("label")).toString(), QObject::tr("Reply"));

                            if (static_cast<quint32>(actionsLinks.size()) > OCC::ActivityListModel::maxActionButtons()) {
                                QCOMPARE(actionButtonsLinks.size(), OCC::ActivityListModel::maxActionButtons());
                                // in case total actions is longer than ActivityListModel::maxActionButtons, then a sum of action buttons and action menu entries must be equal to a total of action links
                                QCOMPARE(actionButtonsLinks.size() + actionsLinksContextMenu.size(), actionsLinks.size());
                            }
                        } else if ((objectType == QStringLiteral("call"))) {
                            QCOMPARE(actionButtonsLinks[0].toMap().value(QStringLiteral("label")).toString(), QStringLiteral("Call back"));
                        }
                    }
                }
            }

        } while (prevModelRowCount < model->rowCount());
    };

    // Every sync reports the same ignored files again
    void testAddError_sameErrorTwice_listedOnce()
    {
        const auto model = testingALM();
        const auto ignoredFile = exampleFileIgnoredActivity(accountState->account()->displayName());

        model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
        model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);

        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->errorsList().size(), 1);
    }

    void testAddError_differentErrors_allListed()
    {
        const auto model = testingALM();
        const auto ignoredFile = exampleFileIgnoredActivity(accountState->account()->displayName());
        auto otherFile = ignoredFile;
        otherFile._id = ignoredFile._id + 1;
        otherFile._file = u"other.txt"_s;
        auto sameFileInOtherFolder = ignoredFile;
        sameFileInOtherFolder._folder = u"otherFolder"_s;

        model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
        model->addErrorToActivityList(otherFile, OCC::ActivityListModel::ErrorType::SyncError);
        model->addErrorToActivityList(sameFileInOtherFolder, OCC::ActivityListModel::ErrorType::SyncError);

        QCOMPARE(model->rowCount(), 3);
        QCOMPARE(model->errorsList().size(), 3);
    }

    void testAddError_sameErrorAfterRemoval_listedAgain()
    {
        const auto model = testingALM();
        const auto ignoredFile = exampleFileIgnoredActivity(accountState->account()->displayName());

        model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
        model->removeActivityFromActivityList(ignoredFile);
        model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);

        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->errorsList().size(), 1);
    }

    void testPreviewData_syncIssuesAdded_previewsStillUpdated()
    {
        const auto model = testingALM();
        const auto accountName = accountState->account()->displayName();

        model->addErrorToActivityList(exampleFileIgnoredActivity(accountName), OCC::ActivityListModel::ErrorType::SyncError);
        QVERIFY(model->recentActivityPreviewData().isEmpty());
        QVERIFY(model->notificationPreviewData().isEmpty());

        model->addSyncFileItemToActivityList(testSyncFileItemActivity);
        QCOMPARE(model->recentActivityPreviewData().size(), 1);
        model->addNotificationToActivityList(testNotificationActivity);
        QCOMPARE(model->notificationPreviewData().size(), 1);

        auto secondIgnoredFile = exampleFileIgnoredActivity(accountName, {}, 5);
        secondIgnoredFile._file = u"second.txt"_s;
        model->addErrorToActivityList(secondIgnoredFile, OCC::ActivityListModel::ErrorType::SyncError);
        QCOMPARE(model->recentActivityPreviewData().size(), 1);
        QCOMPARE(model->notificationPreviewData().size(), 1);
    }

    // A first sync can report thousands of ignored files, each added on its own
    void testAddError_manyIgnoredFiles_benchmark()
    {
        constexpr auto ignoredFileCount = 5000;
        constexpr auto maximumDurationMsecs = 3000;

        const auto model = testingALM();
        model->addSyncFileItemToActivityList(testSyncFileItemActivity);
        model->addNotificationToActivityList(testNotificationActivity);
        const auto accountName = accountState->account()->displayName();

        auto timer = QElapsedTimer{};
        timer.start();
        for (auto i = 0; i < ignoredFileCount; ++i) {
            auto ignoredFile = exampleFileIgnoredActivity(accountName, {}, 100 + i);
            ignoredFile._file = u"file%1.txt"_s.arg(i);
            model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
        }
        const auto durationMsecs = timer.elapsed();
        QTest::setBenchmarkResult(static_cast<qreal>(durationMsecs), QTest::WalltimeMilliseconds);

        QCOMPARE(model->rowCount(), ignoredFileCount + 2);
        QVERIFY2(durationMsecs < maximumDurationMsecs, qPrintable(u"took %1 ms"_s.arg(durationMsecs)));
    }

    void testRemoveActivities_someListed_removesOnlyThose()
    {
        const auto model = testingALM();
        const auto accountName = accountState->account()->displayName();
        auto ignoredFiles = OCC::ActivityList{};
        for (auto i = 0; i < 3; ++i) {
            auto ignoredFile = exampleFileIgnoredActivity(accountName, {}, 100 + i);
            ignoredFile._file = u"file%1.txt"_s.arg(i);
            model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
            ignoredFiles.append(ignoredFile);
        }
        auto notListed = exampleFileIgnoredActivity(accountName, {}, 200);

        model->removeActivitiesFromActivityList({ignoredFiles.at(0), ignoredFiles.at(2), notListed});

        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->errorsList(), OCC::ActivityList{ignoredFiles.at(1)});
    }

    void testRemoveActivities_rowsBeforePreviewedActivity_previewRowUpdated()
    {
        const auto model = testingALM();
        const auto ignoredFile = exampleFileIgnoredActivity(accountState->account()->displayName());
        model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
        model->addSyncFileItemToActivityList(testSyncFileItemActivity);
        QCOMPARE(model->recentActivityPreviewData().first().toMap().value(u"activityIndex"_s).toInt(), 1);

        model->removeActivitiesFromActivityList({ignoredFile});

        QCOMPARE(model->rowCount(), 1);
        QCOMPARE(model->recentActivityPreviewData().first().toMap().value(u"activityIndex"_s).toInt(), 0);
    }

    // The next sync removes the ignored files of the previous sync before reporting them again
    void testRemoveActivities_manyIgnoredFiles_benchmark()
    {
        constexpr auto ignoredFileCount = 5000;
        constexpr auto maximumDurationMsecs = 3000;

        const auto model = testingALM();
        model->addSyncFileItemToActivityList(testSyncFileItemActivity);
        const auto accountName = accountState->account()->displayName();
        auto ignoredFiles = OCC::ActivityList{};
        for (auto i = 0; i < ignoredFileCount; ++i) {
            auto ignoredFile = exampleFileIgnoredActivity(accountName, {}, 100 + i);
            ignoredFile._file = u"file%1.txt"_s.arg(i);
            model->addErrorToActivityList(ignoredFile, OCC::ActivityListModel::ErrorType::SyncError);
            ignoredFiles.append(ignoredFile);
        }

        auto timer = QElapsedTimer{};
        timer.start();
        model->removeActivitiesFromActivityList(ignoredFiles);
        const auto durationMsecs = timer.elapsed();
        QTest::setBenchmarkResult(static_cast<qreal>(durationMsecs), QTest::WalltimeMilliseconds);

        QCOMPARE(model->rowCount(), 1);
        QVERIFY(model->errorsList().isEmpty());
        QVERIFY2(durationMsecs < maximumDurationMsecs, qPrintable(u"took %1 ms"_s.arg(durationMsecs)));
    }

    // A bundle kept on this Mac has only its local path as link; there is nothing to show on the server
    void testActivityFileInfo_localPathLink_hasNoServerLink()
    {
        const auto model = testingALM();
        auto excluded = exampleFileIgnoredActivity(accountState->account()->displayName());
        excluded._objectType.clear();
        excluded._objectId = 0;
        excluded._link = QUrl(u"Downloads/Adobe Activation Tool.app"_s);
        model->addErrorToActivityList(excluded, OCC::ActivityListModel::ErrorType::SyncError);

        QCOMPARE(model->activityFileInfo(0).value(u"hasLink"_s).toBool(), false);

        auto withWebLink = excluded;
        withWebLink._id = excluded._id + 1;
        withWebLink._file = u"other.txt"_s;
        withWebLink._link = QUrl(u"https://example.com/f/1"_s);
        model->addErrorToActivityList(withWebLink, OCC::ActivityListModel::ErrorType::SyncError);

        auto webLinkRow = -1;
        for (auto row = 0; row < model->rowCount(); ++row) {
            if (model->activityFileInfo(row).value(u"hasLink"_s).toBool()) {
                webLinkRow = row;
            }
        }
        QVERIFY(webLinkRow >= 0);
    }

    void testDeletedItemForFile_findsFileOrContainingFolder()
    {
        using Entry = OCC::ActivityListModel::TrashEntry;
        const QVector<Entry> trash{
            {100, QStringLiteral("_pause-test"), 50},
            {200, QStringLiteral("Docs/old"), 10},
            {201, QStringLiteral("Docs/old"), 20}, // deleted again later
            {300, QStringLiteral("_pause-test2"), 60},
        };
        // The item itself
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(100, QStringLiteral("/_pause-test"), trash), 100);
        // A file inside a deleted folder; "_pause-test2" must not match "_pause-test"
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(7, QStringLiteral("/_pause-test/p3.bin"), trash), 100);
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(8, QStringLiteral("/_pause-test2/a/b.txt"), trash), 300);
        // The most recent deletion wins
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(9, QStringLiteral("Docs/old/x.txt"), trash), 201);
        // Not deleted
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(10, QStringLiteral("/Docs/new.txt"), trash), 0);
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(11, QStringLiteral("/_pause-test"), trash), 0);
    }

    void testRenamedTrashItemsPossiblyHolding_findsFolderRenamedByTheMac()
    {
        // "Latest.app" was moved to the Mac's trash, which held a "Latest.app" already; it was renamed first
        using Entry = OCC::ActivityListModel::TrashEntry;
        const QVector<Entry> trash{
            {1, u"BundleLive-test/Other.app"_s, 2000, u"Other.app.d2000"_s},
            {2, u"BundleLive-test/Latest 17.14.12.app"_s, 1500, u"Latest 17.14.12.app.d1500"_s},
            {3, u"BundleLive-test/Old.app"_s, 500, u"Old.app.d500"_s}, // deleted before the activity
            {4, u"Elsewhere/Latest 1.app"_s, 3000, u"Latest 1.app.d3000"_s}, // not in the same folder
            {5, u"BundleLive-test/Contents"_s, 3000, u"Contents.d3000"_s}, // the same place as the item's folder itself
        };
        const auto path = u"/BundleLive-test/Latest.app/Contents/Frameworks/Sparkle.framework"_s;
        // The original location does not match the path of the activity any more
        QCOMPARE(OCC::ActivityListModel::deletedItemForFile(42, path, trash), 0);

        const auto candidates = OCC::ActivityListModel::renamedTrashItemsPossiblyHolding(path, 1000, trash);
        QList<qint64> ids;
        for (const auto &candidate : candidates) {
            ids.append(candidate.fileId);
        }
        // The same name first, then newest first
        QCOMPARE(ids, QList<qint64>({2, 5, 1}));

        // An item directly in the folder is deleted on its own, not inside another item
        QVERIFY(OCC::ActivityListModel::renamedTrashItemsPossiblyHolding(u"/BundleLive-test/Latest.app"_s, 1000, trash).isEmpty());
    }

    void testPathsByFileId_readsSearchReply()
    {
        // As the server answers a search for a file id; the account is below "/cloud" here
        const QByteArray reply =
            "<?xml version=\"1.0\"?>"
            "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">"
            "<d:response><d:href>/cloud/remote.php/dav/files/alice/BundleLive-test/Pages%20Creator%20Studio.app/Contents/Resources/Vimeo.iwwebpackage/</d:href>"
            "<d:propstat><d:prop><oc:fileid>1696829</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            "<d:response><d:href>/cloud/remote.php/dav/files/alice/%C4%8D%C3%A9%C5%99.txt</d:href>"
            "<d:propstat><d:prop><oc:fileid>7</oc:fileid></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            "</d:multistatus>";
        const auto paths = OCC::ActivityListModel::pathsByFileId(reply, u"/cloud/remote.php/dav/files/alice"_s);
        QCOMPARE(paths.size(), 2);
        QCOMPARE(paths.value(1696829), u"/BundleLive-test/Pages Creator Studio.app/Contents/Resources/Vimeo.iwwebpackage"_s);
        QCOMPARE(paths.value(7), u"/čéř.txt"_s);

        // A reply for another place is not used
        QVERIFY(OCC::ActivityListModel::pathsByFileId(reply, u"/remote.php/dav/files/alice"_s).isEmpty());
        QVERIFY(OCC::ActivityListModel::pathsByFileId(QByteArray(), u"/cloud/remote.php/dav/files/alice"_s).isEmpty());
    }
};

QTEST_MAIN(TestActivityListModel)
#include "testactivitylistmodel.moc"
