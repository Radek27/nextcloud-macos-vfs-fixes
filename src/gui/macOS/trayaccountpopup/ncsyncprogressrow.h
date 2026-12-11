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
 * A title ("Uploading 2 files"), the time left, a progress bar and a detail line ("↑ 86 of 100 files (1.2 MB/s)").
 * The popup updates it in place while it is open.
 */
@interface NCSyncProgressRow : NCHoverView
/**
 * @brief Creates an empty sync row; fill it with -updateWithTitle:timeLeft:detail:fraction:.
 * @param action Block run when the row is clicked.
 * @param hoverAction Block run when the pointer enters the row, receiving the row itself.
 */
- (instancetype)initWithAction:(dispatch_block_t)action hoverAction:(NCActionHoverBlock)hoverAction;
/**
 * @brief Shows new progress.
 * @param fraction How far the transfers are, 0 to 1; a negative value shows a moving bar instead.
 */
- (void)updateWithTitle:(NSString *)title timeLeft:(NSString *)timeLeft detail:(NSString *)detail fraction:(double)fraction;
/** @brief The shown title, time left and detail text. */
@property (nonatomic, readonly) NSString *titleText;
@property (nonatomic, readonly) NSString *timeLeftText;
@property (nonatomic, readonly) NSString *detailText;
/** @brief The progress bar, readable for tests. */
@property (nonatomic, readonly) NSProgressIndicator *progressBar;
@end
