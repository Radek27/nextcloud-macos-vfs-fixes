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
    NSTextField *_summaryLabel;
    NSTextField *_failedLabel;
    NSStackView *_secondLine;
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
    _summaryLabel = makeLabel(kDetailFontSize, NSFontWeightRegular, NSColor.secondaryLabelColor);
    _failedLabel = makeLabel(kDetailFontSize, NSFontWeightSemibold, NSColor.systemRedColor);
    // The time left and the failed count stay whole; the other texts give way.
    for (NSTextField *whole in @[ _timeLeftLabel, _failedLabel ]) {
        [whole setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    }
    for (NSTextField *shrinking in @[ _titleLabel, _detailLabel, _summaryLabel ]) {
        [shrinking setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    }

    // "12 waiting · 151 MB on this Mac" and "2 failed" share the second line, which is left out while both are empty.
    _secondLine = [NSStackView stackViewWithViews:@[ _summaryLabel, _failedLabel ]];
    _secondLine.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    _secondLine.spacing = kTitleTimeGap;
    NSStackView *lines = [NSStackView stackViewWithViews:@[ _detailLabel, _secondLine ]];
    lines.orientation = NSUserInterfaceLayoutOrientationVertical;
    lines.alignment = NSLayoutAttributeLeading;
    lines.spacing = kLineGap;
    lines.translatesAutoresizingMaskIntoConstraints = NO;

    _progressBar = [[NSProgressIndicator alloc] init];
    _progressBar.style = NSProgressIndicatorStyleBar;
    _progressBar.controlSize = NSControlSizeSmall;
    _progressBar.minValue = 0.0;
    _progressBar.maxValue = 1.0;
    _progressBar.translatesAutoresizingMaskIntoConstraints = NO;

    for (NSView *view in @[ _titleLabel, _timeLeftLabel, _progressBar, lines ]) {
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

        [lines.leadingAnchor constraintEqualToAnchor:_titleLabel.leadingAnchor],
        [lines.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-kHPad],
        [lines.topAnchor constraintEqualToAnchor:_progressBar.bottomAnchor constant:kLineGap],
        [lines.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-kBottomMargin],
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

- (NSString *)summaryText
{
    return _summaryLabel.stringValue;
}

- (NSString *)failedText
{
    return _failedLabel.stringValue;
}

- (BOOL)showsSecondLine
{
    return !_secondLine.hidden;
}

- (NSProgressIndicator *)progressBar
{
    return _progressBar;
}

- (void)updateWithTitle:(NSString *)title
               timeLeft:(NSString *)timeLeft
                 detail:(NSString *)detail
                summary:(NSString *)summary
                 failed:(NSString *)failed
               fraction:(double)fraction
{
    _titleLabel.stringValue = title != nil ? title : @"";
    _timeLeftLabel.stringValue = timeLeft != nil ? timeLeft : @"";
    _detailLabel.stringValue = detail != nil ? detail : @"";
    _summaryLabel.stringValue = summary != nil ? summary : @"";
    _failedLabel.stringValue = failed != nil ? failed : @"";
    _summaryLabel.hidden = self.summaryText.length == 0;
    _failedLabel.hidden = self.failedText.length == 0;
    _secondLine.hidden = _summaryLabel.hidden && _failedLabel.hidden;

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
    for (NSString *part in @[ self.timeLeftText, self.detailText, self.summaryText, self.failedText ]) {
        if (part.length > 0) {
            [spoken addObject:part];
        }
    }
    self.accessibilityLabel = [spoken componentsJoinedByString:@", "];

    const auto availableWidth = kPopupWidth - kTextLeading - kHPad;
    const auto failedWidth = _failedLabel.hidden ? 0.0 : _failedLabel.intrinsicContentSize.width + kTitleTimeGap;
    // Only cut-off lines get a tool tip; they change with every update, so it is set or cleared each time.
    NSMutableArray<NSString *> *clipped = [NSMutableArray array];
    if (labelLikelyClipsText(_detailLabel, self.detailText, availableWidth)) {
        [clipped addObject:self.detailText];
    }
    if (!_summaryLabel.hidden && labelLikelyClipsText(_summaryLabel, self.summaryText, availableWidth - failedWidth)) {
        [clipped addObject:self.summaryText];
    }
    NSString *toolTip = clipped.count > 0 ? [clipped componentsJoinedByString:@"\n"] : nil;
    for (NSView *view in @[ self, _detailLabel, _summaryLabel ]) {
        view.toolTip = toolTip;
    }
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
