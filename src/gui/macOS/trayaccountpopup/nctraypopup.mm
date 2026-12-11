/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "nctraypopup.h"

#import "ncaccountactionspopup.h"
#import "ncactionrow.h"
#import "ncalertboxrow.h"
#import "ncspacerview.h"
#import "ncsyncprogressrow.h"
#import "trayaccountpopupimageutils.h"
#import "trayaccountpopupmetrics.h"
#import "trayaccountpopupviewutils.h"

#include "systray.h"
#include "tray/trayactivationpolicy.h"
#include "tray/usermodel.h"

#include <QCoreApplication>
#include <QCursor>
#include <QVariantMap>

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "account.h"
#include "macOS/fileprovider.h"
#include "macOS/syncprogressmonitor.h"
#endif

static_assert(__has_feature(objc_arc), "nctraypopup requires ARC.");

using namespace OCC::Mac::TrayPopupImageUtils;
using namespace OCC::Mac::TrayPopupViewUtils;
using namespace Qt::StringLiterals;

@implementation NCTrayPopup {
    NSStackView *_stack;
    NCAccountActionsPopup *_accountActionsPopup;
    NCAccountRow *_activeAccountRow;
    id _mouseDownMonitor;
    OCC::TrayActivationPolicy _activationPolicy;
    //! Account rows, their status icons, alert titles and sync rows by user index, so they can be updated while the
    //! popup is open.
    NSMutableDictionary<NSNumber *, NCAccountRow *> *_accountRows;
    NSMutableDictionary<NSNumber *, NSImageView *> *_statusViews;
    NSMutableDictionary<NSNumber *, NSString *> *_alertTitles;
    NSMutableDictionary<NSNumber *, NCSyncProgressRow *> *_syncRows;
    QMetaObject::Connection _syncProgressConnection;
    QMetaObject::Connection _userModelConnection;
}

- (instancetype)init
{
    self = [super initWithContentRect:NSMakeRect(0, 0, kPopupWidth, 120)
                            styleMask:NSWindowStyleMaskBorderless
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (!self) return nil;

    // AppKit can deactivate the app before Qt reports a status-item click. Keep
    // the panel visible so resignKeyWindow can leave that click for Qt to close.
    self.hidesOnDeactivate = NO;
    _stack = configurePopupPanel(self);
    _accountRows = [NSMutableDictionary dictionary];
    _statusViews = [NSMutableDictionary dictionary];
    _alertTitles = [NSMutableDictionary dictionary];
    _syncRows = [NSMutableDictionary dictionary];
    __unsafe_unretained NCTrayPopup *popup = self;
    // Capture visibility before AppKit changes the key window for this press.
    _mouseDownMonitor =
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                                              handler:^NSEvent *(NSEvent *event) {
                                                  popup->_activationPolicy.recordMouseDown(static_cast<quint64>(event.eventNumber), popup.visible);
                                                  return event;
                                              }];
    return self;
}

- (BOOL)canBecomeKeyWindow { return YES; }

- (void)dealloc
{
    [NSEvent removeMonitor:_mouseDownMonitor];
    QObject::disconnect(_syncProgressConnection);
    QObject::disconnect(_userModelConnection);
}

- (BOOL)wasVisibleAtMouseDownForEvent:(NSEvent *)event
{
    return event && _activationPolicy.popupWasVisibleAtMouseDown(static_cast<quint64>(event.eventNumber));
}

- (void)resignKeyWindow
{
    const auto wasVisible = self.visible;
    [super resignKeyWindow];
    [_accountActionsPopup orderOut:nil];
    [self clearActiveAccountRow];
    // Let the tray activation close the popup when focus moves to the icon.
    if (OCC::TrayActivationPolicy::keepPopupOpenOnFocusLoss(wasVisible, OCC::Systray::instance()->geometry(), QCursor::pos())) {
        return;
    }
    [self orderOut:nil];
    OCC::Systray::instance()->setIsOpen(false);
}

- (void)closeAllPopups
{
    [_accountActionsPopup orderOut:nil];
    [self clearActiveAccountRow];
    [self orderOut:nil];
    OCC::Systray::instance()->setIsOpen(false);
}

- (void)closeAccountActionsPopup
{
    [_accountActionsPopup orderOut:nil];
    [self clearActiveAccountRow];
}

- (void)clearActiveAccountRow
{
    [_activeAccountRow setPersistentHighlight:NO];
    _activeAccountRow = nil;
}

/** @brief Adds a root action that pauses or resumes every classic synchronization folder. */
- (void)addSyncControlRowPausing:(BOOL)pausesSync
{
    __unsafe_unretained NCTrayPopup *weakSelf = self;
    const auto syncControlTitle = pausesSync
        ? OCC::Systray::tr("Pause sync for all")
        : OCC::Systray::tr("Resume sync for all");
    addOwnedArrangedSubview(_stack, [[NCActionRow alloc] initWithTitle:syncControlTitle.toNSString()
                                                                  width:kPopupWidth
                                                                enabled:YES
                                                                 action:^{
        [weakSelf closeAllPopups];
        OCC::Systray::instance()->setSyncIsPaused(pausesSync);
    } hoverAction:^(NSView *) {
        [weakSelf closeAccountActionsPopup];
    }]);
}

- (NCAccountRow *)makeRowForIndex:(int)index
                             name:(NSString *)name
                           server:(NSString *)server
                           avatar:(NSImage *)avatar
                  syncStatusImage:(NSImage *)syncStatusImage
{
    NSImageView *avatarView = [[NSImageView alloc] init];
    avatarView.image = avatar != nil ? avatar : [NSImage imageWithSystemSymbolName:@"person.circle.fill"
                                                            accessibilityDescription:nil];
    avatarView.wantsLayer = YES;
    avatarView.layer.cornerRadius = kAvatarSize / 2.0;
    avatarView.layer.masksToBounds = YES;
    avatarView.imageScaling = NSImageScaleProportionallyUpOrDown;
    avatarView.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *nameLabel = [NSTextField labelWithString:name];
    nameLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    nameLabel.textColor = NSColor.labelColor;
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *serverLabel = [NSTextField labelWithString:server];
    serverLabel.font = [NSFont systemFontOfSize:11];
    serverLabel.textColor = NSColor.secondaryLabelColor;
    serverLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    serverLabel.translatesAutoresizingMaskIntoConstraints = NO;

    NCAccountRow *row = [[NCAccountRow alloc] init];
    row.userIndex = index;
    row.popupDelegate = self;

    NSImageView *statusView = [[NSImageView alloc] init];
    statusView.image = syncStatusImage;
    statusView.translatesAutoresizingMaskIntoConstraints = NO;
    _statusViews[@(index)] = statusView;

    NSImageView *chevron = [[NSImageView alloc] init];
    chevron.image = [[NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil]
        imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightMedium]];
    chevron.contentTintColor = NSColor.tertiaryLabelColor;
    chevron.translatesAutoresizingMaskIntoConstraints = NO;

    [row addSubview:avatarView];
    [row addSubview:nameLabel];
    [row addSubview:serverLabel];
    [row addSubview:statusView];
    [row addSubview:chevron];

    [NSLayoutConstraint activateConstraints:@[
        [avatarView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kHPad],
        [avatarView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [avatarView.widthAnchor constraintEqualToConstant:kAvatarSize],
        [avatarView.heightAnchor constraintEqualToConstant:kAvatarSize],

        [nameLabel.leadingAnchor constraintEqualToAnchor:avatarView.trailingAnchor constant:10],
        [nameLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
        [nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:statusView.leadingAnchor constant:-8],

        [serverLabel.leadingAnchor constraintEqualToAnchor:nameLabel.leadingAnchor],
        [serverLabel.topAnchor constraintEqualToAnchor:nameLabel.bottomAnchor constant:2],
        [serverLabel.trailingAnchor constraintLessThanOrEqualToAnchor:statusView.leadingAnchor constant:-8],

        [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-kHPad],
        [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:8],
        [chevron.heightAnchor constraintEqualToConstant:13],

        [statusView.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-8],
        [statusView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [statusView.widthAnchor constraintEqualToConstant:18],
        [statusView.heightAnchor constraintEqualToConstant:18],

        [row.heightAnchor constraintEqualToConstant:kRowHeight],
        [row.widthAnchor constraintEqualToConstant:kPopupWidth],
    ]];

    const auto labelAvailableWidth = kPopupWidth - kHPad - kAvatarSize - 10.0 - 8.0 - 18.0 - 8.0 - 8.0 - kHPad;
    if (labelLikelyClipsText(nameLabel, name, labelAvailableWidth) || labelLikelyClipsText(serverLabel, server, labelAvailableWidth)) {
        setSharedToolTip(menuRowToolTipText(name, server, nil), @[row, nameLabel, serverLabel]);
    }

    return row;
}

- (void)populate
{
    [self populateKeepingTop:NO];
}

/** @brief Rebuilds every row; see -fitHeightKeepingTop: for @p keepTop. */
- (void)populateKeepingTop:(BOOL)keepTop
{
    [_accountActionsPopup orderOut:nil];
    [self clearActiveAccountRow];

    clearStack(_stack);
    [_accountRows removeAllObjects];
    [_statusViews removeAllObjects];
    [_alertTitles removeAllObjects];
    [_syncRows removeAllObjects];
    [self connectSyncProgress];

    OCC::UserModel *model = OCC::UserModel::instance();
    addOwnedArrangedSubview(_stack, [[NCSpacerView alloc] initWithHeight:kTopPadding]);
    for (int i = 0; i < model->rowCount(); ++i) {
        const QModelIndex idx = model->index(i);
        NSString *name   = model->data(idx, OCC::UserModel::NameRole).toString().toNSString();
        NSString *server = model->data(idx, OCC::UserModel::ServerRole).toString().toNSString();
        NSImage *avatar = nsImageFromQImage(model->avatarForRow(i));
        NSImage *syncStatus = nsImageFromQImage(model->syncStatusIconForRow(i));
        const auto accountAlert = model->data(idx, OCC::UserModel::AccountAlertRole).toMap();
        NCAccountRow *accountRow = [self makeRowForIndex:i name:name server:server avatar:avatar syncStatusImage:syncStatus];
        _accountRows[@(i)] = accountRow;
        [_stack addArrangedSubview:accountRow];
        const auto accountAlertTitle = accountAlert.value(QStringLiteral("title")).toString();
        _alertTitles[@(i)] = accountAlertTitle.toNSString();
        if (!accountAlertTitle.isEmpty()) {
            addOwnedArrangedSubview(_stack, [[NCAlertBoxRow alloc] initWithTitle:accountAlertTitle.toNSString()
                                                                          action:^{
                [self openActivitiesForIndex:i];
            } hoverAction:^(NSView *) {
                [self closeAccountActionsPopup];
            }]);
        }
        [self updateSyncRowForIndex:i];
    }

    if (model->rowCount() > 0) {
        NSBox *sep = [[NSBox alloc] init];
        sep.boxType = NSBoxSeparator;
        sep.translatesAutoresizingMaskIntoConstraints = NO;
        [_stack addArrangedSubview:sep];
        [sep.widthAnchor constraintEqualToConstant:kPopupWidth].active = YES;
    }
    addOwnedArrangedSubview(_stack, [[NCSpacerView alloc] initWithHeight:kActionVerticalPadding]);

    __unsafe_unretained NCTrayPopup *weakSelf = self;
    if (OCC::Systray::instance()->enableAddAccount()) {
        addOwnedArrangedSubview(_stack, [[NCActionRow alloc] initWithTitle:OCC::Systray::tr("Add account").toNSString()
                                                                      width:kPopupWidth
                                                                    enabled:YES
                                                                     action:^{
            [weakSelf orderOut:nil];
            OCC::Systray::instance()->setIsOpen(false);
            OCC::Systray::instance()->openAccountWizard();
        } hoverAction:^(NSView *) {
            [weakSelf closeAccountActionsPopup];
        }]);
    }

    const auto syncControlState = OCC::Systray::instance()->syncControlState();
    switch (syncControlState) {
    case OCC::Systray::SyncControlState::Pause:
        [self addSyncControlRowPausing:YES];
        break;
    case OCC::Systray::SyncControlState::Resume:
        [self addSyncControlRowPausing:NO];
        break;
    case OCC::Systray::SyncControlState::PauseAndResume:
        [self addSyncControlRowPausing:YES];
        [self addSyncControlRowPausing:NO];
        break;
    case OCC::Systray::SyncControlState::Unavailable:
        break;
    }

    addOwnedArrangedSubview(_stack, [[NCActionRow alloc] initWithTitle:OCC::Systray::tr("Settings").toNSString()
                                                                 width:kPopupWidth
                                                               enabled:YES
                                                                action:^{
        [weakSelf orderOut:nil];
        OCC::Systray::instance()->setIsOpen(false);
        OCC::Systray::instance()->openSettings();
    } hoverAction:^(NSView *) {
        [weakSelf closeAccountActionsPopup];
    }]);
    addOwnedArrangedSubview(_stack, [[NCActionRow alloc] initWithTitle:OCC::Systray::tr("Quit").toNSString()
                                                                 width:kPopupWidth
                                                               enabled:YES
                                                                action:^{
        OCC::Systray::instance()->shutdown();
    } hoverAction:^(NSView *) {
        [weakSelf closeAccountActionsPopup];
    }]);
    addOwnedArrangedSubview(_stack, [[NCSpacerView alloc] initWithHeight:kActionVerticalPadding]);

    [self fitHeightKeepingTop:keepTop];
}

/** @brief Sizes the panel to its rows; while it is shown the top edge stays under the menu bar. */
- (void)fitHeightKeepingTop:(BOOL)keepTop
{
    [self.contentView layoutSubtreeIfNeeded];
    NSRect frame = self.frame;
    const auto height = _stack.fittingSize.height;
    if (keepTop) {
        frame.origin.y += frame.size.height - height;
    }
    frame.size.height = height;
    [self setFrame:frame display:keepTop];
    [self invalidateShadow];
}

/** @brief Follows the File Provider progress so the sync rows stay current while the popup is open. */
- (void)connectSyncProgress
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (_syncProgressConnection || !OCC::Mac::FileProvider::available()) {
        return;
    }
    const auto monitor = OCC::Mac::FileProvider::instance()->syncProgressMonitor();
    if (!monitor) {
        return;
    }
    __weak NCTrayPopup *weakSelf = self;
    _syncProgressConnection = QObject::connect(monitor, &OCC::Mac::SyncProgressMonitor::lineChanged, monitor, [weakSelf] {
        NCTrayPopup *popup = weakSelf;
        if (popup.visible) {
            [popup refreshSyncRows];
        }
    });
    // The account's status icon and alert change too, e.g. when an upload fails.
    const auto model = OCC::UserModel::instance();
    _userModelConnection = QObject::connect(model, &QAbstractItemModel::dataChanged, model, [weakSelf] {
        NCTrayPopup *popup = weakSelf;
        if (popup.visible) {
            [popup refreshAccountStates];
        }
    });
#endif
}

/** @brief Updates the accounts' status icons; rebuilds the popup when an account's alert came, went or changed. */
- (void)refreshAccountStates
{
    const auto model = OCC::UserModel::instance();
    for (NSNumber *index in _alertTitles.allKeys) {
        const auto title = model->data(model->index(index.intValue), OCC::UserModel::AccountAlertRole).toMap().value(u"title"_s).toString();
        if (![_alertTitles[index] isEqualToString:title.toNSString()]) {
            [self populateKeepingTop:YES];
            return;
        }
    }
    for (NSNumber *index in _statusViews.allKeys) {
        _statusViews[index].image = nsImageFromQImage(model->syncStatusIconForRow(index.intValue));
    }
}

/** @brief Updates, adds or removes every account's sync row, then resizes the shown popup if rows came or went. */
- (void)refreshSyncRows
{
    for (NSNumber *index in _accountRows.allKeys) {
        [self updateSyncRowForIndex:index.intValue];
    }
    // Rows come and go, and a row's second line too.
    [self.contentView layoutSubtreeIfNeeded];
    if (_stack.fittingSize.height != self.frame.size.height) {
        [self fitHeightKeepingTop:YES];
    }
}

/**
 * @brief Shows the account's current transfers in its sync row: adds the row under the account (and its alert) when
 * something starts, updates it, and removes it when everything is done.
 */
- (void)updateSyncRowForIndex:(int)index
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    OCC::Mac::SyncStatusLine line;
    const auto user = OCC::UserModel::instance()->user(index);
    if (user && user->account() && _syncProgressConnection) {
        const auto monitor = OCC::Mac::FileProvider::instance()->syncProgressMonitor();
        const auto domainIdentifier = user->account()->fileProviderDomainIdentifier();
        line = monitor->statusLine(domainIdentifier);
        if (line.visible) {
            // Measured at most once a minute; the row shows it once it is known.
            monitor->refreshDownloadedSize(domainIdentifier);
        }
    }

    NCSyncProgressRow *row = _syncRows[@(index)];
    if (!line.visible) {
        if (row) {
            [_stack removeArrangedSubview:row];
            [row removeFromSuperview];
            [_syncRows removeObjectForKey:@(index)];
        }
        return;
    }

    if (!row) {
        NCAccountRow *accountRow = _accountRows[@(index)];
        if (!accountRow) {
            return;
        }
        __unsafe_unretained NCTrayPopup *weakSelf = self;
        row = [[NCSyncProgressRow alloc]
            initWithAction:^{ [weakSelf openActivitiesForIndex:index]; }
            hoverAction:^(NSView *) { [weakSelf closeAccountActionsPopup]; }];
        auto position = [_stack.arrangedSubviews indexOfObject:accountRow] + 1;
        if (position < _stack.arrangedSubviews.count && [_stack.arrangedSubviews[position] isKindOfClass:NCAlertBoxRow.class]) {
            ++position;
        }
        [_stack insertArrangedSubview:row atIndex:position];
        _syncRows[@(index)] = row;
    }
    [row updateWithTitle:line.title.toNSString()
                timeLeft:line.timeLeft.toNSString()
                  detail:line.detail.toNSString()
                 summary:line.summary.toNSString()
                  failed:line.failed.toNSString()
                fraction:line.fraction];
#else
    Q_UNUSED(index)
#endif
}

- (void)onAccountRowClicked:(int)index
{
    [self openActivitiesForIndex:index];
}

- (void)onAccountRowHovered:(NCAccountRow *)row
{
    if (!_accountActionsPopup) {
        _accountActionsPopup = [[NCAccountActionsPopup alloc] init];
    }

    if (_activeAccountRow != row) {
        [self clearActiveAccountRow];
        _activeAccountRow = row;
        [_activeAccountRow setPersistentHighlight:YES];
    }

    [_accountActionsPopup populateForUserIndex:row.userIndex owner:self];

    positionPopupFromRow(_accountActionsPopup, row);
    [_accountActionsPopup orderFront:nil];
}

- (void)openActivitiesForIndex:(int)index
{
    [_accountActionsPopup orderOut:nil];
    [self orderOut:nil];
    OCC::Systray::instance()->setIsOpen(false);
    OCC::Systray::instance()->showActivitiesWindow(index);
}

- (void)openLocalFolderForIndex:(int)index
{
    [_accountActionsPopup orderOut:nil];
    [self orderOut:nil];
    OCC::Systray::instance()->setIsOpen(false);

    auto userModel = OCC::UserModel::instance();
    userModel->setCurrentUserId(index);
    auto user = userModel->currentUser();
    if (!user) {
        return;
    }

    if (user->hasLocalFolder()) {
        userModel->openCurrentAccountLocalFolder();
    }
#ifdef BUILD_FILE_PROVIDER_MODULE
    else if (user->hasFileProvider()) {
        userModel->openCurrentAccountFileProviderDomain();
    }
#endif
}

- (void)setSyncPaused:(BOOL)paused forIndex:(int)index
{
    [self closeAllPopups];

    if (auto userModel = OCC::UserModel::instance()) {
        userModel->setFileProviderSyncPaused(index, paused);
    }
}

- (void)reconnectForIndex:(int)index
{
    [self closeAllPopups];

    if (auto userModel = OCC::UserModel::instance()) {
        userModel->login(index);
    }
}

- (void)openAssistantForIndex:(int)index
{
    [_accountActionsPopup orderOut:nil];
    [self orderOut:nil];
    OCC::Systray::instance()->showAssistantWindow(index);
}

- (void)openSearchForIndex:(int)index
{
    [_accountActionsPopup orderOut:nil];
    [self orderOut:nil];
    OCC::Systray::instance()->showSearchWindow(index);
}

- (void)openOnlineStatusForIndex:(int)index
{
    [_accountActionsPopup orderOut:nil];
    [self orderOut:nil];
    OCC::Systray::instance()->setIsOpen(false);
    OCC::Systray::instance()->showUserStatusWindow(index);
}

@end
