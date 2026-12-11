/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Cocoa/Cocoa.h>

#import "nchoverview.h"
#import "trayaccountpopupmetrics.h"

/**
 * @brief A row under an account showing what it is uploading and downloading right now.
 *
 * A title ("Uploading 2 files"), the time left, a progress bar, a detail line ("↑ 86 of 100 files (1.2 MB/s)") and a
 * second line ("12 waiting · 151 MB on this Mac", plus "2 failed" in red) that is left out while empty.
 * The popup updates it in place while it is open.
 */
@interface NCSyncProgressRow : NCHoverView
/**
 * @brief Creates an empty sync row; fill it with -updateWithTitle:timeLeft:detail:summary:failed:fraction:.
 * @param action Block run when the row is clicked.
 * @param hoverAction Block run when the pointer enters the row, receiving the row itself.
 */
- (instancetype)initWithAction:(dispatch_block_t)action hoverAction:(NCActionHoverBlock)hoverAction;
/**
 * @brief Shows new progress.
 * @param fraction How far the transfers are, 0 to 1; a negative value shows a moving bar instead.
 */
- (void)updateWithTitle:(NSString *)title
               timeLeft:(NSString *)timeLeft
                 detail:(NSString *)detail
                summary:(NSString *)summary
                 failed:(NSString *)failed
               fraction:(double)fraction;
/** @brief The shown texts. */
@property (nonatomic, readonly) NSString *titleText;
@property (nonatomic, readonly) NSString *timeLeftText;
@property (nonatomic, readonly) NSString *detailText;
@property (nonatomic, readonly) NSString *summaryText;
@property (nonatomic, readonly) NSString *failedText;
/** @brief Whether the second line (summary and failed count) takes space. */
@property (nonatomic, readonly) BOOL showsSecondLine;
/** @brief The progress bar, readable for tests. */
@property (nonatomic, readonly) NSProgressIndicator *progressBar;
@end
