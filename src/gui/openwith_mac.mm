/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "openwith.h"

#include <QFileInfo>
#include <QImage>
#include <QLoggingCategory>
#include <QQuickImageProvider>
#include <QUrl>

#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <algorithm>

Q_LOGGING_CATEGORY(lcOpenWith, "nextcloud.gui.openwith", QtInfoMsg)

namespace {

QString displayNameOfApp(NSURL *appUrl)
{
    NSString *name = [NSFileManager.defaultManager displayNameAtPath:appUrl.path];
    if ([name.pathExtension isEqualToString:@"app"]) {
        name = name.stringByDeletingPathExtension;
    }
    return QString::fromNSString(name);
}

void openWithAppUrl(NSURL *fileUrl, NSURL *appUrl)
{
    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.activates = YES;
    [NSWorkspace.sharedWorkspace openURLs:@[fileUrl]
                     withApplicationAtURL:appUrl
                            configuration:configuration
                        completionHandler:^(NSRunningApplication *, NSError *error) {
        if (error) {
            qCWarning(lcOpenWith) << "Could not open" << QString::fromNSString(fileUrl.path) << "with"
                                  << QString::fromNSString(appUrl.path) << QString::fromNSString(error.localizedDescription);
        }
    }];
}

class AppIconProvider : public QQuickImageProvider
{
public:
    AppIconProvider()
        : QQuickImageProvider(QQuickImageProvider::Image)
    {
    }

    QImage requestImage(const QString &id, QSize *size, const QSize &requestedSize) override
    {
        @autoreleasepool {
            const auto appPath = QUrl::fromPercentEncoding(id.toUtf8());
            const int side = requestedSize.isValid() ? std::max(requestedSize.width(), requestedSize.height()) : 32;
            NSImage *icon = [NSWorkspace.sharedWorkspace iconForFile:appPath.toNSString()];
            // Draw at 2x so the icon stays sharp on Retina screens
            const int pixels = side * 2;
            NSRect rect = NSMakeRect(0, 0, pixels, pixels);
            CGImageRef cgImage = [icon CGImageForProposedRect:&rect context:nil hints:nil];
            if (!cgImage) {
                return {};
            }
            NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:cgImage];
            NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            auto image = QImage::fromData(QByteArray::fromRawNSData(png), "PNG")
                             .scaled(pixels, pixels, Qt::KeepAspectRatio, Qt::SmoothTransformation);
            image.setDevicePixelRatio(2.0);
            if (size) {
                *size = QSize(side, side);
            }
            return image;
        }
    }
};

}

namespace OCC {

QVariantList appsForOpeningFile(const QString &localPath)
{
    if (localPath.isEmpty() || !QFileInfo::exists(localPath)) {
        return {};
    }

    @autoreleasepool {
        NSURL *fileUrl = [NSURL fileURLWithPath:localPath.toNSString()];
        NSURL *defaultApp = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:fileUrl];
        NSArray<NSURL *> *apps = [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:fileUrl];

        QVariantList others;
        QVariantMap first;
        QStringList seen;
        for (NSURL *appUrl in apps) {
            const auto path = QString::fromNSString(appUrl.path);
            // The same app can be listed more than once, e.g. from several volumes
            if (seen.contains(path)) {
                continue;
            }
            seen.append(path);
            const bool isDefault = defaultApp && [appUrl isEqual:defaultApp];
            const QVariantMap entry{{QStringLiteral("name"), displayNameOfApp(appUrl)},
                                    {QStringLiteral("path"), path},
                                    {QStringLiteral("isDefault"), isDefault}};
            if (isDefault) {
                first = entry;
            } else {
                others.append(entry);
            }
        }

        std::sort(others.begin(), others.end(), [](const QVariant &a, const QVariant &b) {
            return a.toMap().value(QStringLiteral("name")).toString().localeAwareCompare(b.toMap().value(QStringLiteral("name")).toString()) < 0;
        });
        if (!first.isEmpty()) {
            others.prepend(first);
        }
        return others;
    }
}

void openFileWithApp(const QString &localPath, const QString &appPath)
{
    if (localPath.isEmpty()) {
        return;
    }

    NSURL *fileUrl = [NSURL fileURLWithPath:localPath.toNSString()];
    if (!appPath.isEmpty()) {
        openWithAppUrl(fileUrl, [NSURL fileURLWithPath:appPath.toNSString() isDirectory:YES]);
        return;
    }

    // "Other…": let the user pick any app, like Finder does
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = QObject::tr("Choose Application").toNSString();
    panel.message = QObject::tr("Choose an application to open the document \"%1\".")
                        .arg(QFileInfo(localPath).fileName())
                        .toNSString();
    panel.prompt = QObject::tr("Open").toNSString();
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.treatsFilePackagesAsDirectories = NO;
    panel.allowedContentTypes = @[UTTypeApplicationBundle];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications" isDirectory:YES];
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
        openWithAppUrl(fileUrl, panel.URL);
    }
}

QQuickImageProvider *createAppIconProvider()
{
    return new AppIconProvider;
}

}
