/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "gui/macOS/materialiseditems.h"

#include <QTest>

using namespace OCC::Mac::MaterialisedItems;
using namespace Qt::StringLiterals;

namespace
{

Item folder(const QString &identifier, const QString &parent, const QString &name)
{
    return Item{identifier, parent, name, true};
}

Item file(const QString &identifier, const QString &parent, const QString &name)
{
    return Item{identifier, parent, name, false};
}

} // namespace

class TestMaterialisedItems : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testFilePathsFollowTheParentChain()
    {
        const auto root = rootContainerIdentifier();
        const QVector<Item> items{
            folder(root, root, u".__NC_ROOT__"_s),
            folder(u"p"_s, root, u"Pictures"_s),
            folder(u"v"_s, u"p"_s, u"videos"_s),
            file(u"clip"_s, u"v"_s, u"clip.mp4"_s),
            file(u"top"_s, root, u"notes.txt"_s),
        };

        auto paths = relativeFilePaths(items);
        paths.sort();
        QCOMPARE(paths, (QStringList{u"/Pictures/videos/clip.mp4"_s, u"/notes.txt"_s}));
    }

    void testFoldersAndSpecialContainersAreLeftOut()
    {
        const auto root = rootContainerIdentifier();
        const auto trash = trashContainerIdentifier();
        const QVector<Item> items{
            folder(root, root, u".__NC_ROOT__"_s),
            folder(trash, trash, u"Trash"_s),
            folder(u"d"_s, root, u"Documents"_s),
            file(u"deleted"_s, trash, u"old.txt"_s),
        };

        QVERIFY(relativeFilePaths(items).isEmpty());
    }

    void testFilesWithAMissingParentAreLeftOut()
    {
        const QVector<Item> items{
            file(u"orphan"_s, u"unknown-folder"_s, u"lost.txt"_s),
        };

        QVERIFY(relativeFilePaths(items).isEmpty());
    }

    void testParentCycleDoesNotHang()
    {
        const QVector<Item> items{
            folder(u"a"_s, u"b"_s, u"A"_s),
            folder(u"b"_s, u"a"_s, u"B"_s),
            file(u"f"_s, u"a"_s, u"file.txt"_s),
        };

        QVERIFY(relativeFilePaths(items).isEmpty());
    }

    void testEmptySet()
    {
        QVERIFY(relativeFilePaths({}).isEmpty());
    }
};

QTEST_GUILESS_MAIN(TestMaterialisedItems)
#include "testmaterialiseditems.moc"
