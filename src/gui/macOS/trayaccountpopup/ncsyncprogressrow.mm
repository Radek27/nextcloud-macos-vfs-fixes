/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#import "ncsyncprogressrow.h"

#import "trayaccountpopupviewutils.h"

#include <algorithm>

static_assert(__has_feature(objc_arc), "ncsyncprogressrow requires ARC.");

using namespace OCC::Mac::TrayPopupViewUtils;

namespace
{

// Text lines up with the account name above it: after the avatar and its gap.
constexpr CGFloat kAvatarTextGap = 10.0;
constexpr CGFloat kTextLeading = kHPad + kAvatarSize + kAvatarTextGap;
constexpr CGFloat kTitleFontSize = 12.0;
constexpr CGFloat kDetailFontSize = 11.0;
constexpr CGFloat kTopMargin = 6.0;
constexpr CGFloat kBottomMargin = 7.0;
constexpr CGFloat kLineGap = 3.0;
constexpr CGFloat kTitleTimeGap = 8.0;

NSTextField *makeLabel(const CGFloat fontSize, const NSFontWeight weight, NSColor *color)
{
    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:fontSize weight:weight];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

} // namespace

@implementation NCSyncProgressRow {
    dispatch_block_t _action;
    NCActionHoverBlock _hoverAction;
    NSView *_hoverView;
    NSTextField *_titleLabel;
    NSTextField *_timeLeftLabel;
    NSTextField *_detailLabel;
    NSProgressIndicator *_progressBar;
}

- (instancetype)initWithAction:(dispatch_block_t)action hoverAction:(NCActionHoverBlock)hoverAction
{
    self = [super init];
    if (!self) {
        return nil;
    }

    _action = [action copy];
    _hoverAction = [hoverAction copy];

    _hoverView = [[NSView alloc] init];
    _hoverView.wantsLayer = YES;
    _hoverView.layer.backgroundColor = hoverColor().CGColor;
    _hoverView.layer.cornerRadius = kHoverRadius;
    _hoverView.hidden = YES;
    [self addSubview:_hoverView];

    _titleLabel = makeLabel(kTitleFontSize, NSFontWeightSemibold, NSColor.labelColor);
    _timeLeftLabel = makeLabel(kDetailFontSize, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _detailLabel = makeLabel(kDetailFontSize, NSFontWeightRegular, NSColor.secondaryLabelColor);
    // The time left stays whole; the title gives way.
    [_timeLeftLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_titleLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    _progressBar = [[NSProgressIndicator alloc] init];
    _progressBar.style = NSProgressIndicatorStyleBar;
    _progressBar.controlSize = NSControlSizeSmall;
    _progressBar.minValue = 0.0;
    _progressBar.maxValue = 1.0;
    _progressBar.translatesAutoresizingMaskIntoConstraints = NO;

    for (NSView *view in @[ _titleLabel, _timeLeftLabel, _progressBar, _detailLabel ]) {
        [self addSubview:view];
    }

    [NSLayoutConstraint activateConstraints:@[
        [self.widthAnchor constraintEqualToConstant:kPopupWidth],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:kTextLeading],
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:kTopMargin],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_timeLeftLabel.leadingAnchor constant:-kTitleTimeGap],

        [_timeLeftLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-kHPad],
        [_timeLeftLabel.firstBaselineAnchor constraintEqualToAnchor:_titleLabel.firstBaselineAnchor],

        [_progressBar.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [_progressBar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-kHPad],
        [_progressBar.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:kLineGap],

        [_detailLabel.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [_detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-kHPad],
        [_detailLabel.topAnchor constraintEqualToAnchor:_progressBar.bottomAnchor constant:kLineGap],
        [_detailLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-kBottomMargin],
    ]];

    self.accessibilityElement = YES;
    self.accessibilityRole = NSAccessibilityButtonRole;
    return self;
}

- (NSString *)titleText
{
    return _titleLabel.stringValue;
}

- (NSString *)timeLeftText
{
    return _timeLeftLabel.stringValue;
}

- (NSString *)detailText
{
    return _detailLabel.stringValue;
}

- (NSProgressIndicator *)progressBar
{
    return _progressBar;
}

- (void)updateWithTitle:(NSString *)title timeLeft:(NSString *)timeLeft detail:(NSString *)detail fraction:(double)fraction
{
    _titleLabel.stringValue = title != nil ? title : @"";
    _timeLeftLabel.stringValue = timeLeft != nil ? timeLeft : @"";
    _detailLabel.stringValue = detail != nil ? detail : @"";

    const BOOL indeterminate = fraction < 0.0;
    if (_progressBar.indeterminate != indeterminate) {
        _progressBar.indeterminate = indeterminate;
        if (indeterminate) {
            [_progressBar startAnimation:nil];
        } else {
            [_progressBar stopAnimation:nil];
        }
    }
    if (!indeterminate) {
        _progressBar.doubleValue = std::min(fraction, 1.0);
    }

    NSMutableArray<NSString *> *spoken = [NSMutableArray arrayWithObject:self.titleText];
    for (NSString *part in @[ self.timeLeftText, self.detailText ]) {
        if (part.length > 0) {
            [spoken addObject:part];
        }
    }
    self.accessibilityLabel = [spoken componentsJoinedByString:@", "];

    const auto availableWidth = kPopupWidth - kTextLeading - kHPad;
    // Only a cut-off detail line gets a tool tip; it changes with every update, so it is set or cleared each time.
    NSString *toolTip = labelLikelyClipsText(_detailLabel, self.detailText, availableWidth) ? self.detailText : nil;
    self.toolTip = toolTip;
    _detailLabel.toolTip = toolTip;
}

- (void)layout
{
    [super layout];
    _hoverView.frame = NSInsetRect(self.bounds, kHoverMargin, kCompactSeparatorVerticalMargin);
}

- (void)mouseEntered:(NSEvent *)event
{
    _hoverView.hidden = NO;
    if (_hoverAction) {
        _hoverAction(self);
    }
}

- (void)mouseExited:(NSEvent *)event
{
    _hoverView.hidden = YES;
}

- (void)mouseUp:(NSEvent *)event
{
    if (_action) {
        _action();
    }
}

- (BOOL)accessibilityPerformPress
{
    if (_action) {
        _action();
    }
    return YES;
}

@end
