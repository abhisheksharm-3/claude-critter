/**
 * Puts an animated pixel critter in the Touch Bar Control Strip, in every app, showing what Claude Code is doing.
 * State comes from hooks (~/.claude/touchbar-state.json), stats from the statusline (~/.claude/touchbar-status.json).
 * Tapping the critter pins a full-width view; a permission prompt pins it on its own.
 */
#import <AppKit/AppKit.h>
#import <dlfcn.h>

static NSString *const kItemID = @"com.github.claude-touchbar";

/**
 * Seconds "Done!" stays up before falling back to "Ready".
 * ponytail: one global state file, so with several sessions the last hook to fire wins.
 */
static const NSTimeInterval kDoneHold = 12;

@interface NSTouchBarItem (Private)
+ (void)addSystemTrayItem:(NSTouchBarItem *)item;
@end
@interface NSTouchBar (Private)
+ (void)presentSystemModalTouchBar:(NSTouchBar *)bar systemTrayItemIdentifier:(NSString *)identifier;
@end

typedef NS_ENUM(NSInteger, Mood) { MoodReady, MoodThinking, MoodNeedsYou, MoodDone };

static NSColor *rgb(int hex, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:(hex >> 16) / 255.0 green:((hex >> 8) & 255) / 255.0 blue:(hex & 255) / 255.0 alpha:alpha];
}
static NSColor *dimText(void) { return [NSColor colorWithWhite:1 alpha:0.6]; }

/** The terminal statusline's usage ramp: mint under 50%, gold to 75%, orange to 90%, then red. */
static NSColor *ramp(double pct) {
    return rgb(pct >= 90 ? 0xFF5F5F : pct >= 75 ? 0xFF8C3A : pct >= 50 ? 0xFFD75F : 0x5FFFD7, 1);
}

static NSAttributedString *tinted(NSString *text, NSColor *color) {
    return [[NSAttributedString alloc] initWithString:text attributes:@{
        NSForegroundColorAttributeName: color, NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightBold]}];
}

/**
 * A shaded 16x12 pixel blob with blush, glinting eyes and stepping feet, animated by mood.
 * Overlays: sweaty (context nearly full), panicked (near the 5h limit), sleepy (idle a while), faded (prompt cache cold).
 */
@interface Critter : NSView
@property Mood mood;
@property NSTimeInterval t;
@property BOOL sweaty, panicked, sleepy, faded;
@end

@implementation Critter {
    CGFloat _bob, _jitter;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(46, 30); }

static const CGFloat kPx = 2, kLeft = 3, kBase = 2;

- (void)pixelAt:(CGFloat)col row:(CGFloat)row {
    NSRectFill(NSMakeRect(kLeft + col * kPx + _jitter, kBase + (11 - row) * kPx + _bob, kPx, kPx));
}

- (void)drawRect:(NSRect)dirty {
    static NSArray<NSString *> *body, *feetA, *feetB;
    static NSDictionary<NSString *, NSColor *> *palette;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        body = @[@".....oooooo.....", @"...oohhoooooo...", @"..ohhooooooooo..", @".ohooooooooooos.",
                 @".oooooooooooooo.", @".oooooooooooooo.", @".obboooooooobbs.", @".ooooooooooooos.",
                 @"..soooooooooss..", @"...ssssssssss..."];
        feetA = @[@"....ss....ss...."];
        feetB = @[@"...ss......ss..."];
        palette = @{@"o": rgb(0xE07F5F, 1), @"h": rgb(0xF6B094, 1), @"s": rgb(0xB3583F, 1), @"b": rgb(0xFF9E9E, 1)};
    });
    NSTimeInterval t = self.t;
    Mood mood = self.mood;
    CGFloat pace = mood == MoodThinking ? 9 : 2.2;
    BOOL stepB = (NSInteger)(t * pace / M_PI) % 2;
    CGFloat bob = mood == MoodThinking ? fabs(sin(t * pace)) * 1.5
                : mood == MoodNeedsYou ? fabs(sin(t * 5)) * 3
                : mood == MoodDone     ? MAX(0, sin(t * 6)) * 3
                : self.sleepy           ? (sin(t * 1.2) + 1) * 0.25
                : (sin(t * 2.2) + 1) * 0.5;
    _bob = round(bob * 2) / 2;
    _jitter = self.panicked ? (fmod(t * 14, 2) < 1 ? -0.5 : 0.5) : 0;
    CGContextSetAlpha(NSGraphicsContext.currentContext.CGContext, self.faded ? 0.5 : 1);

    CGFloat shadowWidth = 24 - _bob * 2;
    [rgb(0xE07F5F, 0.22) setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(kLeft + 16 - shadowWidth / 2, 0.5, shadowWidth, 2)] fill];

    NSArray<NSString *> *rows = [body arrayByAddingObjectsFromArray:stepB ? feetB : feetA];
    [rows enumerateObjectsUsingBlock:^(NSString *row, NSUInteger y, BOOL *stop) {
        for (NSUInteger x = 0; x < row.length; x++) {
            NSColor *c = palette[[row substringWithRange:NSMakeRange(x, 1)]];
            if (!c) continue;
            [c setFill];
            [self pixelAt:x row:y];
        }
    }];
    [self drawFaceAt:t];
    [self drawMarkAt:t];
    if (self.sweaty) [self drawSweatAt:t];
}

/** A pale blue drop sliding down the side of the head. */
- (void)drawSweatAt:(NSTimeInterval)t {
    CGFloat fall = fmod(t, 1.4) * 2.5;
    [rgb(0x9FD8FF, 1 - fmod(t, 1.4) / 1.4 * 0.6) setFill];
    [self pixelAt:14.5 row:1 + fall];
    [rgb(0xDDF2FF, 1) setFill];
    [self pixelAt:14.5 row:0.5 + fall];
}

/** Eyes glance side to side while working, blink at rest, and turn to happy arches when done. */
- (void)drawFaceAt:(NSTimeInterval)t {
    NSColor *ink = rgb(0x2A1915, 1);
    CGFloat look = self.mood == MoodThinking && !self.panicked ? (fmod(t, 2.4) < 1.2 ? -1 : 1) : 0;
    BOOL calm = self.mood != MoodNeedsYou && self.mood != MoodDone && !self.panicked;
    BOOL blink = calm && (self.sleepy || fmod(t, 3.7) < 0.14);
    for (CGFloat eye = 4; eye <= 10; eye += 6) {
        CGFloat x = eye + look;
        [ink setFill];
        if (self.mood == MoodDone) {
            [self pixelAt:x - 0.5 row:5]; [self pixelAt:x + 0.5 row:4]; [self pixelAt:x + 1.5 row:5];
        } else if (blink) {
            [self pixelAt:x row:5]; [self pixelAt:x + 1 row:5];
        } else {
            [self pixelAt:x + 1 row:4]; [self pixelAt:x row:5]; [self pixelAt:x + 1 row:5];
            [NSColor.whiteColor setFill];
            [self pixelAt:x row:4];
        }
    }
    [ink setFill];
    if (self.mood == MoodDone) {
        [self pixelAt:7 row:7]; [self pixelAt:8 row:7];
    } else if (self.panicked) {
        [self pixelAt:7 row:7]; [self pixelAt:8 row:7]; [self pixelAt:7 row:8]; [self pixelAt:8 row:8];
    }
}

/** A floating "?" when Claude needs you, twinkling four-point sparkles when it is done. */
- (void)drawMarkAt:(NSTimeInterval)t {
    if (self.mood == MoodNeedsYou) {
        [NSColor.whiteColor setFill];
        CGFloat lift = round(sin(t * 5) * 2) / 2;
        NSArray<NSString *> *q = @[@"XXX", @"..X", @".X.", @"...", @".X."];
        [q enumerateObjectsUsingBlock:^(NSString *row, NSUInteger y, BOOL *stop) {
            for (NSUInteger x = 0; x < 3; x++)
                if ([row characterAtIndex:x] == 'X') NSRectFill(NSMakeRect(38 + x * 2, 26 - y * 2 + lift, 2, 2));
        }];
    }
    if (self.sleepy && self.mood == MoodReady) {
        for (int i = 0; i < 2; i++) {
            CGFloat phase = fmod(t / 2.4 + i * 0.5, 1);
            [[NSColor colorWithWhite:1 alpha:1 - phase] setFill];
            CGFloat x = 36 + phase * 4 + i * 2, y = 12 + phase * 14, d = i ? 1.5 : 1;
            NSRectFill(NSMakeRect(x, y + 2 * d, 3 * d, d));
            NSRectFill(NSMakeRect(x + d, y + d, d, d));
            NSRectFill(NSMakeRect(x, y, 3 * d, d));
        }
    }
    if (self.mood == MoodDone) {
        CGFloat spots[3][2] = {{2, 24}, {40, 26}, {42, 13}};
        for (int i = 0; i < 3; i++) {
            CGFloat phase = sin(t * 4 + i * 2.1);
            if (phase < 0) continue;
            [rgb(0xFFE08A, 0.5 + phase / 2) setFill];
            CGFloat arm = round(phase * 2) / 2 + 0.5, cx = spots[i][0], cy = spots[i][1];
            NSRectFill(NSMakeRect(cx - 0.75, cy - arm - 0.75, 1.5, arm * 2 + 1.5));
            NSRectFill(NSMakeRect(cx - arm - 0.75, cy - 0.75, arm * 2 + 1.5, 1.5));
        }
    }
}

@end

/** A thin rounded fill bar for context usage. */
@interface Bar : NSView
@property CGFloat fraction;
@property NSColor *color;
@end

@implementation Bar
- (NSSize)intrinsicContentSize { return NSMakeSize(34, 5); }
- (void)drawRect:(NSRect)dirty {
    [[NSColor colorWithWhite:1 alpha:0.18] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:2 yRadius:2] fill];
    NSRect fill = self.bounds;
    fill.size.width *= MAX(0, MIN(1, self.fraction));
    [(self.color ?: NSColor.whiteColor) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:2 yRadius:2] fill];
}
@end

static NSTextField *label(CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *l = [NSTextField labelWithString:@""];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    return l;
}

/** A caption-over-value column, like "CONTEXT / 118k/1M". */
static NSStackView *column(NSTextField *caption, NSView *value) {
    NSStackView *s = [NSStackView stackViewWithViews:@[caption, value]];
    s.orientation = NSUserInterfaceLayoutOrientationVertical;
    s.alignment = NSLayoutAttributeLeading;
    s.spacing = 0;
    return s;
}

/** "1h 12m" / "42m" until the given epoch seconds, or nil once it has passed. */
static NSString *countdown(double epoch) {
    double left = epoch - NSDate.date.timeIntervalSince1970;
    if (left <= 0) return nil;
    int h = left / 3600, m = fmod(left, 3600) / 60;
    return h ? [NSString stringWithFormat:@"%dh %dm", h, m] : [NSString stringWithFormat:@"%dm", MAX(m, 1)];
}

static NSString *tokens(double n) {
    if (n >= 1e6) return [NSString stringWithFormat:@"%gM", round(n / 1e5) / 10];
    if (n >= 1e3) return [NSString stringWithFormat:@"%.0fk", n / 1e3];
    return [NSString stringWithFormat:@"%.0f", n];
}

/** Maps a tool name to what the critter says it is doing. */
static NSString *activity(NSString *tool) {
    NSDictionary *names = @{@"Edit": @"Editing files", @"Write": @"Editing files", @"NotebookEdit": @"Editing files",
                            @"Read": @"Reading files", @"Grep": @"Searching", @"Glob": @"Searching",
                            @"Bash": @"Running commands", @"WebFetch": @"Browsing the web", @"WebSearch": @"Browsing the web",
                            @"Agent": @"Running agents", @"Task": @"Running agents"};
    if (!tool.length) return @"Working";
    return names[tool] ?: ([tool hasPrefix:@"mcp__"] ? @"Using tools" : tool);
}

/** Per-session files written by claude-touchbar-hook (<id>.state.json) and the statusline (<id>.status.json). */
static NSString *sessionDir(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@".claude/touchbar"]; }

/** Sessions with no hook event for this long are treated as closed. */
static const NSTimeInterval kStale = 12 * 3600;

static NSDictionary *readJSON(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [obj isKindOfClass:NSDictionary.class] ? obj : @{};
}

@interface App : NSObject <NSApplicationDelegate, NSTouchBarDelegate>
@property Critter *stripCritter, *modalCritter;
@property NSTouchBar *modal;
@property NSTextField *thread, *title, *subtitle, *modelCaption, *model, *context, *rollCaption, *rollValue;
@property NSArray<NSArray *> *rollItems;
@property NSUInteger rollIndex;
@property Bar *bar;
@property NSDate *turnStart;
@property NSString *activityText;
@property NSArray<NSDictionary *> *sessions;
@property NSDictionary *chosen, *chosenStats;
@property NSString *manualSid;
@end

@implementation App

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    self.stripCritter = [Critter new];
    NSButton *tap = [NSButton buttonWithTitle:@"" target:self action:@selector(pin)];
    tap.bordered = NO;
    tap.transparent = YES;
    NSView *stripView = [NSView new];
    for (NSView *v in @[self.stripCritter, tap]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [stripView addSubview:v];
        [NSLayoutConstraint activateConstraints:@[
            [v.centerXAnchor constraintEqualToAnchor:stripView.centerXAnchor],
            [v.centerYAnchor constraintEqualToAnchor:stripView.centerYAnchor]]];
    }
    [tap.widthAnchor constraintEqualToAnchor:stripView.widthAnchor].active = YES;
    [tap.heightAnchor constraintEqualToAnchor:stripView.heightAnchor].active = YES;
    [stripView.widthAnchor constraintEqualToConstant:46].active = YES;

    NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:kItemID];
    item.view = stripView;
    [NSTouchBarItem addSystemTrayItem:item];
    void *dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY);
    void (*setPresence)(NSString *, BOOL) = dfr ? dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") : NULL;
    if (!setPresence) { NSLog(@"DFRFoundation control strip API unavailable"); exit(1); }
    setPresence(kItemID, YES);

    [self buildModal];
    [NSTimer scheduledTimerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *t) { [self frame]; }];
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { [self refresh]; }];
    [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *t) { [self rollStats]; }];
    [self refresh];
}

- (void)buildModal {
    self.modalCritter = [Critter new];
    self.thread = label(8, NSFontWeightSemibold, rgb(0xF6B094, 0.9));
    self.title = label(14, NSFontWeightBold, NSColor.whiteColor);
    [self.thread.widthAnchor constraintLessThanOrEqualToConstant:200].active = YES;
    self.subtitle = label(12, NSFontWeightMedium, dimText());
    self.modelCaption = label(8, NSFontWeightSemibold, dimText());
    self.model = label(12, NSFontWeightBold, NSColor.whiteColor);
    self.context = label(12, NSFontWeightBold, NSColor.whiteColor);
    self.rollCaption = label(8, NSFontWeightSemibold, dimText());
    self.rollValue = label(12, NSFontWeightBold, NSColor.whiteColor);
    [self.rollValue.widthAnchor constraintGreaterThanOrEqualToConstant:64].active = YES;
    self.bar = [Bar new];
    [self onTap:self.thread do:@selector(cycleSession)];
    [self onTap:self.modalCritter do:@selector(cycleSession)];
    [self onTap:self.title do:@selector(jumpToTerminal)];
    [self onTap:self.subtitle do:@selector(jumpToTerminal)];
    [self.title setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.subtitle setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.modal = [NSTouchBar new];
    self.modal.delegate = self;
    self.modal.defaultItemIdentifiers = @[@"full"];
}

- (NSTouchBarItem *)touchBar:(NSTouchBar *)bar makeItemForIdentifier:(NSTouchBarItemIdentifier)identifier {
    NSTextField *(^caption)(NSString *) = ^(NSString *s) {
        NSTextField *c = label(8, NSFontWeightSemibold, dimText());
        c.stringValue = s;
        return c;
    };
    NSStackView *ctxRow = [NSStackView stackViewWithViews:@[self.bar, self.context]];
    ctxRow.spacing = 6;
    NSStackView *stats = [NSStackView stackViewWithViews:@[
        column(self.modelCaption, self.model), column(caption(@"CONTEXT"), ctxRow),
        column(self.rollCaption, self.rollValue)]];
    stats.spacing = 20;
    [stats setClippingResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *row = [NSStackView stackViewWithViews:@[self.modalCritter, column(self.thread, self.title), self.subtitle, [NSView new], stats]];
    row.spacing = 12;
    [row setCustomSpacing:18 afterView:self.subtitle];
    NSCustomTouchBarItem *full = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
    full.view = row;
    return full;
}

- (void)frame {
    for (Critter *c in @[self.stripCritter, self.modalCritter]) {
        c.t = NSProcessInfo.processInfo.systemUptime;
        c.needsDisplay = YES;
    }
}

/** Shows the session that most needs attention: one waiting on permission, else the one that acted last. */
- (void)refresh {
    NSMutableArray<NSDictionary *> *live = [NSMutableArray new];
    double now = NSDate.date.timeIntervalSince1970;
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:sessionDir() error:nil]) {
        if (![name hasSuffix:@".state.json"]) continue;
        NSMutableDictionary *s = [readJSON([sessionDir() stringByAppendingPathComponent:name]) mutableCopy];
        if (now - [s[@"t"] doubleValue] > kStale) continue;
        s[@"sid"] = [name stringByReplacingOccurrencesOfString:@".state.json" withString:@""];
        [live addObject:s];
    }
    [live sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"t"] compare:a[@"t"]]; }];
    self.sessions = live;
    NSUInteger manual = [live indexOfObjectPassingTest:^BOOL(NSDictionary *s, NSUInteger i, BOOL *stop) { return [s[@"sid"] isEqual:self.manualSid]; }];
    if (manual == NSNotFound) self.manualSid = nil;
    NSUInteger waiting = [live indexOfObjectPassingTest:^BOOL(NSDictionary *s, NSUInteger i, BOOL *stop) { return [s[@"e"] isEqual:@"Notification"]; }];
    NSUInteger pick = waiting != NSNotFound ? waiting : manual != NSNotFound ? manual : 0;
    NSDictionary *chosen = live.count ? live[pick] : @{};
    NSDictionary *stats = chosen[@"sid"] ? readJSON([sessionDir() stringByAppendingFormat:@"/%@.status.json", chosen[@"sid"]]) : @{};
    self.chosen = chosen;
    self.chosenStats = stats;
    NSString *name = stats[@"session_name"] ?: [chosen[@"cwd"] lastPathComponent] ?: @"Claude";
    name = name.uppercaseString;
    if (self.manualSid) name = [name stringByAppendingFormat:@"  %lu/%lu", pick + 1, live.count];
    else if (live.count > 1) name = [name stringByAppendingFormat:@"  +%lu", live.count - 1];
    self.thread.stringValue = name;
    id turn = chosen[@"turn"];
    self.turnStart = [turn isKindOfClass:NSNumber.class] ? [NSDate dateWithTimeIntervalSince1970:[turn doubleValue]] : nil;
    [self showState:chosen];
    [self showStats:stats];
    [self applyMoodOverlays];
    BOOL timed = self.stripCritter.mood == MoodThinking && self.turnStart;
    self.subtitle.stringValue = timed ? [self.activityText stringByAppendingFormat:@" · %.0fs", -self.turnStart.timeIntervalSinceNow]
                                      : self.activityText;
}

- (void)showState:(NSDictionary *)s {
    NSString *event = s[@"e"] ?: @"";
    double t = [s[@"t"] doubleValue];
    Mood previous = self.stripCritter.mood;

    Mood mood = MoodReady;
    NSString *title = @"Ready", *sub = @"Waiting for your prompt";
    if ([event isEqualToString:@"Notification"]) {
        mood = MoodNeedsYou; title = @"Needs you"; sub = s[@"msg"] ?: @"Claude is asking for permission";
    } else if ([event isEqualToString:@"Stop"] && NSDate.date.timeIntervalSince1970 - t < kDoneHold) {
        mood = MoodDone; title = @"Done!"; sub = @"All finished";
    } else if ([@[@"UserPromptSubmit", @"PreToolUse", @"PostToolUse"] containsObject:event]) {
        mood = MoodThinking; title = @"Thinking..";
        sub = activity([event isEqualToString:@"PreToolUse"] ? s[@"tool"] : nil);
    }
    self.stripCritter.mood = self.modalCritter.mood = mood;
    self.title.stringValue = title;
    self.activityText = sub;
    if (mood == MoodNeedsYou && previous != MoodNeedsYou) {
        [self pin];
        [self buzz];
    }
}

- (void)showStats:(NSDictionary *)j {
    NSString *effort = [j valueForKeyPath:@"effort.level"];
    self.modelCaption.stringValue = effort ? [@"MODEL · " stringByAppendingString:effort.uppercaseString] : @"MODEL";
    self.model.stringValue = [j valueForKeyPath:@"model.display_name"] ?: @"–";
    self.model.textColor = rgb(0x87BFFF, 1);
    double used = [[j valueForKeyPath:@"context_window.total_input_tokens"] doubleValue];
    double size = [[j valueForKeyPath:@"context_window.context_window_size"] doubleValue];
    self.context.stringValue = size ? [NSString stringWithFormat:@"%@/%@", tokens(used), tokens(size)] : @"–";
    double contextPct = [[j valueForKeyPath:@"context_window.used_percentage"] doubleValue];
    self.bar.fraction = contextPct / 100;
    self.bar.color = self.context.textColor = ramp(contextPct);
    self.bar.needsDisplay = YES;
    NSMutableArray<NSArray *> *roll = [NSMutableArray new];
    NSNumber *fiveH = [j valueForKeyPath:@"rate_limits.five_hour.used_percentage"];
    if (fiveH) [roll addObject:@[@"5H LIMIT", tinted([NSString stringWithFormat:@"%@%%", fiveH], ramp(fiveH.doubleValue))]];
    NSString *reset = countdown([[j valueForKeyPath:@"rate_limits.five_hour.resets_at"] doubleValue]);
    if (reset) [roll addObject:@[@"5H RESETS IN", tinted(reset, rgb(0xC8C8C8, 1))]];
    if (j[@"prompt_cache"]) {
        double left = [[j valueForKeyPath:@"prompt_cache.expires_at"] doubleValue] - NSDate.date.timeIntervalSince1970;
        NSColor *c = left <= 0 ? rgb(0x8A8A8A, 1) : left < 300 ? ramp(95) : left < 900 ? ramp(80) : ramp(0);
        [roll addObject:@[@"CACHE", tinted(countdown(left + NSDate.date.timeIntervalSince1970) ?: @"cold", c)]];
    }
    NSNumber *added = [j valueForKeyPath:@"cost.total_lines_added"], *removed = [j valueForKeyPath:@"cost.total_lines_removed"];
    if (added) {
        NSMutableAttributedString *lines = [tinted([NSString stringWithFormat:@"+%@ ", added], rgb(0x7EE787, 1)) mutableCopy];
        [lines appendAttributedString:tinted([NSString stringWithFormat:@"−%@", removed ?: @0], rgb(0xFF7B72, 1))];
        [roll addObject:@[@"LINES", lines]];
    }
    NSNumber *cost = [j valueForKeyPath:@"cost.total_cost_usd"];
    if (cost) [roll addObject:@[@"COST", tinted([NSString stringWithFormat:@"$%.2f", cost.doubleValue], rgb(0xF6C177, 1))]];
    self.rollItems = roll;
    [self showRollItem];
}

- (void)showRollItem {
    NSArray *item = self.rollItems.count ? self.rollItems[self.rollIndex % self.rollItems.count] : @[@"", tinted(@"–", dimText())];
    self.rollCaption.stringValue = item[0];
    self.rollValue.attributedStringValue = item[1];
}

/** Fades the rotating stat out, swaps in the next one, and fades it back in. */
- (void)rollStats {
    if (self.rollItems.count < 2) return;
    NSArray *views = @[self.rollCaption, self.rollValue];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.18;
        for (NSView *v in views) v.animator.alphaValue = 0;
    } completionHandler:^{
        self.rollIndex++;
        [self showRollItem];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.25;
            for (NSView *v in views) v.animator.alphaValue = 1;
        }];
    }];
}

/** Sweat above 80% context, panic at 90% of the 5h limit, doze after 10 idle minutes, fade when the cache is cold. */
- (void)applyMoodOverlays {
    NSDictionary *j = self.chosenStats;
    double context = [[j valueForKeyPath:@"context_window.used_percentage"] doubleValue];
    double fiveH = [[j valueForKeyPath:@"rate_limits.five_hour.used_percentage"] doubleValue];
    double idle = NSDate.date.timeIntervalSince1970 - [self.chosen[@"t"] doubleValue];
    BOOL cold = j[@"prompt_cache"] && !countdown([[j valueForKeyPath:@"prompt_cache.expires_at"] doubleValue]);
    for (Critter *c in @[self.stripCritter, self.modalCritter]) {
        c.sweaty = context >= 80;
        c.panicked = fiveH >= 90;
        c.sleepy = c.mood == MoodReady && idle > 600;
        c.faded = c.mood == MoodReady && cold;
    }
}

/** Three short trackpad taps; macOS only plays them while a finger rests on the trackpad. */
- (void)buzz {
    for (int i = 0; i < 3; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, i * 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternGeneric
                                                            performanceTime:NSHapticFeedbackPerformanceTimeNow];
        });
}

- (void)onTap:(NSView *)view do:(SEL)action {
    NSClickGestureRecognizer *tap = [[NSClickGestureRecognizer alloc] initWithTarget:self action:action];
    tap.allowedTouchTypes = NSTouchTypeMaskDirect;
    [view addGestureRecognizer:tap];
}

/** Steps through open sessions, newest first, then back to following the most recent one. */
- (void)cycleSession {
    NSArray *sids = [self.sessions valueForKey:@"sid"];
    if (sids.count < 2) return;
    NSUInteger at = [sids indexOfObject:self.chosen[@"sid"]];
    NSUInteger next = at == NSNotFound ? 0 : at + 1;
    self.manualSid = next < sids.count ? sids[next] : nil;
    [self refresh];
}

/**
 * Brings the shown session's terminal forward: the exact tab in Apple Terminal (matched by tty),
 * or the project's window in Zed, which exposes no way to pick a terminal tab from outside.
 */
- (void)jumpToTerminal {
    NSString *term = self.chosen[@"term"], *tty = self.chosen[@"tty"];
    NSString *dir = [self.chosenStats valueForKeyPath:@"workspace.project_dir"] ?: self.chosen[@"cwd"];
    if ([term isEqualToString:@"zed"] && dir) {
        [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:@"/Applications/Zed.app/Contents/MacOS/cli"]
                                    arguments:@[dir] error:nil terminationHandler:nil];
    } else if ([term isEqualToString:@"Apple_Terminal"] && tty.length) {
        NSString *src = [NSString stringWithFormat:@"tell application \"Terminal\"\n"
            "repeat with w in windows\nrepeat with t in tabs of w\n"
            "if tty of t is \"%@\" then\nset selected of t to true\nset index of w to 1\nactivate\nreturn\nend if\n"
            "end repeat\nend repeat\nend tell", tty];
        NSDictionary *err = nil;
        [[[NSAppleScript alloc] initWithSource:src] executeAndReturnError:&err];
        if (err) NSLog(@"jump failed: %@", err);
    }
}

- (void)pin {
    [NSTouchBar presentSystemModalTouchBar:self.modal systemTrayItemIdentifier:kItemID];
}

@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        App *delegate = [App new];
        app.delegate = delegate;
        [app run];
    }
}
