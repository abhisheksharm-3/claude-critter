/**
 * Puts an animated pixel critter in the Touch Bar Control Strip, in every app, showing what Claude Code is doing.
 * State comes from hooks (~/.claude/critter/<session>.state.json), stats from the statusline (<session>.status.json).
 * Tapping the critter pins a full-width view; a permission prompt or a long run finishing pins it on its own.
 */
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <EventKit/EventKit.h>
#import <dlfcn.h>

static NSString *const kItemID = @"com.github.claude-critter";

/** Seconds "Done!" stays up before falling back to "Ready". */
static const NSTimeInterval kDoneHold = 12;

/** A finished turn at least this long earns confetti. */
static const NSTimeInterval kPartyAfter = 300;

/** True on Macs that have a Touch Bar; the private Touch Bar API exists everywhere, so this asks the hardware. */
static BOOL hasTouchBarHardware(void) {
    CFMutableDictionaryRef match = IOServiceMatching("IOHIDDevice");
    CFDictionarySetValue(match, CFSTR(kIOPropertyMatchKey), (__bridge CFDictionaryRef)@{@"Product": @"TouchBarUserDevice"});
    io_iterator_t found = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &found) != KERN_SUCCESS) return NO;
    io_object_t device = IOIteratorNext(found);
    BOOL present = device != 0;
    if (device) IOObjectRelease(device);
    IOObjectRelease(found);
    return present;
}

@interface NSTouchBarItem (Private)
+ (void)addSystemTrayItem:(NSTouchBarItem *)item;
@end
@interface NSTouchBar (Private)
+ (void)presentSystemModalTouchBar:(NSTouchBar *)bar systemTrayItemIdentifier:(NSString *)identifier;
+ (void)minimizeSystemModalTouchBar:(NSTouchBar *)bar;
+ (void)presentSystemModalTouchBar:(NSTouchBar *)bar placement:(long long)placement systemTrayItemIdentifier:(NSString *)identifier;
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

/** Bold system font with fixed-width digits, so changing numbers never shift their neighbours. */
static NSFont *numberFont(CGFloat size, NSFontWeight weight) { return [NSFont monospacedDigitSystemFontOfSize:size weight:weight]; }
static NSFont *systemFont(CGFloat size, NSFontWeight weight) { return [NSFont systemFontOfSize:size weight:weight]; }

static NSAttributedString *tinted(NSString *text, NSColor *color) {
    return [[NSAttributedString alloc] initWithString:text attributes:@{
        NSForegroundColorAttributeName: color, NSFontAttributeName: numberFont(12, NSFontWeightBold)}];
}

/** A stable body colour per session, so threads are told apart at a glance. */
static NSColor *sessionHue(NSString *sid) {
    static const int hues[] = {0xE07F5F, 0x9D8CFF, 0x4FC7A0, 0x5AA9F0, 0xF2A65A, 0xE86A92};
    return rgb(hues[sid.hash % (sizeof hues / sizeof *hues)], 1);
}

/** Draws a pixel sprite whose top-left corner is at (x, top); each character maps to a colour, '.' is empty. */
static void drawSprite(NSArray<NSString *> *rows, NSDictionary<NSString *, NSColor *> *colors, CGFloat x, CGFloat top, CGFloat px) {
    [rows enumerateObjectsUsingBlock:^(NSString *row, NSUInteger y, BOOL *stop) {
        for (NSUInteger i = 0; i < row.length; i++) {
            NSColor *c = colors[[row substringWithRange:NSMakeRange(i, 1)]];
            if (!c) continue;
            [c setFill];
            NSRectFill(NSMakeRect(x + i * px, top - (y + 1) * px, px, px));
        }
    }];
}

/** True when the user turned on Reduce Motion; every move then becomes a plain fade. */
static BOOL reduceMotion(void) { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

/** Moves a view into place from (dx, dy) points away while fading it in, so content arrives from where it came. */
static void slideIn(NSView *view, CGFloat dx, CGFloat dy) {
    view.wantsLayer = YES;
    CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"transform.translation"];
    move.fromValue = [NSValue valueWithSize:reduceMotion() ? NSZeroSize : NSMakeSize(dx, dy)];
    move.toValue = [NSValue valueWithSize:NSZeroSize];
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @0;
    fade.toValue = @1;
    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[move, fade];
    group.duration = 0.3;
    group.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [view.layer addAnimation:group forKey:@"slideIn"];
}

/** Slides a view away toward (dx, 0) while fading it out, then runs done; the reverse of slideIn. */
static void slideOut(NSView *view, CGFloat dx, void (^done)(void)) {
    view.wantsLayer = YES;
    [CATransaction begin];
    [CATransaction setCompletionBlock:done];
    CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"transform.translation"];
    move.toValue = [NSValue valueWithSize:reduceMotion() ? NSZeroSize : NSMakeSize(dx, 0)];
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.toValue = @0;
    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[move, fade];
    group.duration = 0.22;
    group.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
    group.fillMode = kCAFillModeForwards;
    group.removedOnCompletion = NO;
    [view.layer addAnimation:group forKey:@"slideOut"];
    [CATransaction commit];
}

/**
 * A shaded 16x12 pixel blob with blush, glinting eyes and stepping feet, animated by mood.
 * It holds a prop for the current tool, glows by mood, squashes on every mood change, and has idle moments at rest.
 * Overlays: sweaty (context nearly full), panicked (near the 5h limit), sleepy (idle a while), faded (prompt cache cold).
 * With showsRing set it draws a context ring around itself, for the Control Strip where no numbers fit.
 */
@interface Critter : NSView
@property (nonatomic) Mood mood;
@property NSTimeInterval t;
@property BOOL sweaty, panicked, sleepy, faded, showsRing;
@property (nonatomic) NSColor *hue;
@property NSString *prop, *hat;
@property BOOL grooving, tired, tie;
@property NSTimeInterval petAt, snackAt;
@property CGFloat ring;
@property NSColor *ringColor;
@property CGFloat scale;
@property BOOL clickThrough;
@end

typedef NS_ENUM(NSInteger, Idle) { IdleNone, IdleStretch, IdleYawn, IdleWave, IdleLookUp };

@implementation Critter {
    CGFloat _bob, _jitter, _eyeLift;
    NSTimeInterval _moodChangedAt, _hueChangedAt;
    NSColor *_fromHue;
    NSDictionary<NSString *, NSColor *> *_palette;
}

- (NSSize)intrinsicContentSize { CGFloat k = self.scale ?: 1; return NSMakeSize(46 * k, 30 * k); }

- (NSView *)hitTest:(NSPoint)point { return self.clickThrough ? nil : [super hitTest:point]; }

static const CGFloat kPx = 2, kLeft = 3, kBase = 1.5;

- (void)setMood:(Mood)mood {
    if (mood != _mood) _moodChangedAt = self.t;
    _mood = mood;
}

/** Changing session colour cross-fades over 0.4 seconds rather than snapping. */
- (void)setHue:(NSColor *)hue {
    if ([hue isEqual:_hue]) return;
    _fromHue = _hue ?: hue;
    _hueChangedAt = self.t;
    _hue = hue;
}

- (void)updatePaletteAt:(NSTimeInterval)t {
    CGFloat p = reduceMotion() ? 1 : MIN(1, (t - _hueChangedAt) / 0.4);
    if (_palette && p >= 1 && _fromHue == _hue) return;
    NSColor *base = [_fromHue blendedColorWithFraction:p ofColor:_hue] ?: _hue;
    if (p >= 1) _fromHue = _hue;
    _palette = @{@"o": base, @"h": [base blendedColorWithFraction:0.4 ofColor:NSColor.whiteColor],
                 @"s": [base blendedColorWithFraction:0.25 ofColor:NSColor.blackColor], @"b": rgb(0xFF9E9E, 1)};
}

- (void)pixelAt:(CGFloat)col row:(CGFloat)row {
    NSRectFill(NSMakeRect(kLeft + col * kPx + _jitter, kBase + (11 - row) * kPx + _bob, kPx, kPx));
}

/** Which idle moment is playing at time t: one every 25 seconds, so it stays a treat, each lasting 1.8 seconds. */
- (Idle)idleAt:(NSTimeInterval)t {
    if (self.mood != MoodReady || self.sleepy || self.faded || reduceMotion() || fmod(t, 25) > 1.8) return IdleNone;
    NSInteger window = (NSInteger)(t / 25);
    return (Idle)(1 + (window * 7 + 3) % 4);
}

- (void)drawRect:(NSRect)dirty {
    static NSArray<NSString *> *body, *feetA, *feetB;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        body = @[@".....oooooo.....", @"...oohhoooooo...", @"..ohhooooooooo..", @".ohooooooooooos.",
                 @".oooooooooooooo.", @".oooooooooooooo.", @".obboooooooobbs.", @".ooooooooooooos.",
                 @"..soooooooooss..", @"...ssssssssss..."];
        feetA = @[@"....ss....ss...."];
        feetB = @[@"...ss......ss..."];
    });
    NSTimeInterval t = self.t;
    if (!_hue) self.hue = rgb(0xE07F5F, 1);
    [self updatePaletteAt:t];
    Mood mood = self.mood;
    Idle idle = [self idleAt:t];
    CGFloat idlePhase = sin(M_PI * MIN(1, fmod(t, 25) / 1.8));

    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (self.scale && self.scale != 1) CGContextScaleCTM(ctx, self.scale, self.scale);
    CGContextSetAlpha(ctx, self.faded ? 0.5 : 1);
    [self drawGlowAt:t];
    if (self.showsRing) [self drawRing];

    CGFloat pace = mood == MoodThinking ? 9 : 2.2;
    BOOL stepB = (NSInteger)(t * pace / M_PI) % 2;
    CGFloat bob = mood == MoodThinking ? fabs(sin(t * pace)) * 1.5
                : mood == MoodNeedsYou ? fabs(sin(t * 5)) * 3
                : mood == MoodDone     ? MAX(0, sin(t * 6)) * 3
                : self.grooving         ? fabs(sin(t * M_PI * 2)) * 1.5
                : self.sleepy || self.tired ? (sin(t * 1.2) + 1) * 0.25
                : (sin(t * 2.2) + 1) * 0.5;
    CGFloat feetBob = round(bob * 2) / 2;
    CGFloat bodyBob = feetBob + (idle == IdleStretch ? round(idlePhase * 5) / 2 : 0);
    _jitter = self.panicked ? (fmod(t * 14, 2) < 1 ? -0.5 : 0.5) : 0;
    _eyeLift = idle == IdleLookUp ? 1 : 0;

    CGFloat shadowWidth = 24 - feetBob * 2;
    [[self.hue colorWithAlphaComponent:0.22] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(kLeft + 16 - shadowWidth / 2, 0.5, shadowWidth, 2)] fill];

    [NSGraphicsContext saveGraphicsState];
    [self applySquashAt:t];
    _bob = feetBob;
    [self drawRows:stepB ? feetB : feetA from:10];
    _bob = bodyBob;
    [self drawRows:body from:0];
    [self drawFaceAt:t idle:idle];
    if (self.tie) [self drawTie];
    if (self.grooving) [self drawHeadphones];
    if (self.hat) [self drawHat];
    if (idle == IdleWave) [self drawWaveAt:t];
    if (self.sweaty) [self drawSweatAt:t];
    [NSGraphicsContext restoreGraphicsState];

    [self drawMarkAt:t];
    if (mood == MoodThinking && self.prop) [self drawPropAt:t];
    [self drawAffectionAt:t];
}

/** A tiny coral tie for when a meeting is coming up. */
- (void)drawTie {
    [rgb(0xC0392B, 1) setFill];
    [self pixelAt:7.5 row:7];
    [rgb(0xE74C3C, 1) setFill];
    [self pixelAt:7 row:8]; [self pixelAt:8 row:8];
    [self pixelAt:7.5 row:9];
}

/** Hearts floating up after a pet; a cookie flying in and getting munched after a snack. */
- (void)drawAffectionAt:(NSTimeInterval)t {
    CGFloat pet = t - self.petAt;
    if (self.petAt && pet >= 0 && pet < 1.6) {
        NSArray<NSString *> *heart = @[@"XX.XX", @"XXXXX", @"XXXXX", @".XXX.", @"..X.."];
        for (int i = 0; i < 3; i++) {
            CGFloat phase = pet / 1.6 - i * 0.22;
            if (phase < 0 || phase > 1) continue;
            CGFloat x = 34 + (i % 2) * 5 + sin(phase * 7 + i) * 1.5, top = 12 + phase * 16;
            drawSprite(heart, @{@"X": rgb(0xFF4F7B, MIN(1, (1 - phase) * 1.6))}, x, top, 1.4);
        }
    }
    CGFloat snack = t - self.snackAt;
    if (self.snackAt && snack >= 0 && snack < 1.6) {
        NSArray<NSString *> *cookie = @[@".XXX.", @"XcXXX", @"XXXcX", @".XXX."];
        if (snack < 0.6) {
            CGFloat x = 44 - snack / 0.6 * 22;
            drawSprite(cookie, @{@"X": rgb(0xD9A066, 1), @"c": rgb(0x5A3A2A, 1)}, x, 12 + sin(snack * 10) * 2, 1.5);
        } else if (fmod(snack * 8, 2) < 1) {
            [rgb(0xD9A066, 1) setFill];
            NSRectFill(NSMakeRect(30 + snack * 4, 6, 1.5, 1.5));
            NSRectFill(NSMakeRect(34 - snack * 3, 4, 1.5, 1.5));
        }
    }
}

- (void)drawRows:(NSArray<NSString *> *)rows from:(NSUInteger)firstRow {
    [rows enumerateObjectsUsingBlock:^(NSString *row, NSUInteger y, BOOL *stop) {
        for (NSUInteger x = 0; x < row.length; x++) {
            NSColor *c = self->_palette[[row substringWithRange:NSMakeRange(x, 1)]];
            if (!c) continue;
            [c setFill];
            [self pixelAt:x row:firstRow + y];
        }
    }];
}

/** Squash wide, then pop tall, for the third of a second after the mood changes. */
- (void)applySquashAt:(NSTimeInterval)t {
    CGFloat p = (t - _moodChangedAt) / 0.35;
    if (p < 0 || p > 1 || reduceMotion()) return;
    CGFloat wave = sin(p * M_PI * 2) * (1 - p);
    NSAffineTransform *squash = [NSAffineTransform transform];
    [squash translateXBy:kLeft + 16 yBy:kBase];
    [squash scaleXBy:1 + wave * 0.18 yBy:1 - wave * 0.22];
    [squash translateXBy:-(kLeft + 16) yBy:-kBase];
    [squash concat];
}

/** A soft halo by mood: the session's colour while thinking, a red pulse when it needs you, gold when done. */
- (void)drawGlowAt:(NSTimeInterval)t {
    NSColor *color = nil;
    CGFloat strength = 0;
    if (self.mood == MoodThinking) { color = self.hue; strength = 0.16 + sin(t * 3) * 0.05; }
    if (self.mood == MoodNeedsYou) { color = rgb(0xFF5F5F, 1); strength = 0.16 + sin(t * 4) * 0.12; }
    if (self.mood == MoodDone)     { color = rgb(0xFFE08A, 1); strength = 0.18; }
    if (!color) return;
    NSGradient *glow = [[NSGradient alloc] initWithColors:@[[color colorWithAlphaComponent:strength], [color colorWithAlphaComponent:0]]];
    NSRect area = NSMakeRect(kLeft - 2, 0, 38, 30);
    [glow drawInBezierPath:[NSBezierPath bezierPathWithOvalInRect:area] relativeCenterPosition:NSZeroPoint];
}

/**
 * A frame of pixel blocks around the critter with notched corners, filling block by block clockwise from the top
 * centre as context is used; the rest of the blocks stay faint.
 */
- (void)drawRing {
    const CGFloat u = 2;
    NSInteger cols = (NSInteger)(self.intrinsicContentSize.width / (self.scale ?: 1) / u), rows = 15;
    NSMutableArray<NSValue *> *cells = [NSMutableArray new];
    NSInteger mid = cols / 2;
    for (NSInteger x = mid; x <= cols - 2; x++) [cells addObject:[NSValue valueWithPoint:NSMakePoint(x, rows - 1)]];
    for (NSInteger y = rows - 2; y >= 1; y--) [cells addObject:[NSValue valueWithPoint:NSMakePoint(cols - 1, y)]];
    for (NSInteger x = cols - 2; x >= 1; x--) [cells addObject:[NSValue valueWithPoint:NSMakePoint(x, 0)]];
    for (NSInteger y = 1; y <= rows - 2; y++) [cells addObject:[NSValue valueWithPoint:NSMakePoint(0, y)]];
    for (NSInteger x = 1; x < mid; x++) [cells addObject:[NSValue valueWithPoint:NSMakePoint(x, rows - 1)]];
    NSInteger filled = (NSInteger)round(MAX(0, MIN(1, self.ring)) * cells.count);
    if (self.ring > 0 && filled == 0) filled = 1;
    NSColor *on = self.ringColor ?: NSColor.whiteColor, *off = [NSColor colorWithWhite:0.5 alpha:0.28];
    [cells enumerateObjectsUsingBlock:^(NSValue *cell, NSUInteger i, BOOL *stop) {
        NSPoint c = cell.pointValue;
        [((NSInteger)i < filled ? on : off) setFill];
        NSRectFill(NSMakeRect(c.x * u, c.y * u, u, u));
    }];
}

/** Headphones while music plays: a dark band over the head and a cup on each side in a lighter shade of the body. */
- (void)drawHeadphones {
    [rgb(0x2E2E38, 1) setFill];
    if (!self.hat) {
        for (CGFloat x = 4; x <= 11; x++) [self pixelAt:x row:-1];
        [self pixelAt:3 row:0]; [self pixelAt:12 row:0];
        [self pixelAt:2 row:1]; [self pixelAt:13 row:1];
    }
    [self pixelAt:1 row:2]; [self pixelAt:14 row:2];
    [rgb(0xFF9EB5, 1) setFill];
    for (CGFloat row = 3; row <= 5; row++) { [self pixelAt:0 row:row]; [self pixelAt:15 row:row]; }
}

/** A Santa hat in December, or a striped nightcap in the small hours, perched on the head. */
- (void)drawHat {
    BOOL night = [self.hat isEqualToString:@"night"];
    NSColor *cap = night ? rgb(0x5A6FD6, 1) : rgb(0xE0464E, 1), *stripe = night ? rgb(0x8FA0F0, 1) : cap;
    NSColor *trim = night ? rgb(0xC9D3FF, 1) : NSColor.whiteColor;
    [cap setFill];
    for (CGFloat x = 6; x <= 9; x++) [self pixelAt:x row:-2];
    for (CGFloat x = 5; x <= 10; x++) { [(((NSInteger)x % 2) ? stripe : cap) setFill]; [self pixelAt:x row:-1]; }
    [trim setFill];
    for (CGFloat x = 4; x <= 11; x++) [self pixelAt:x row:0];
    [self pixelAt:night ? 4 : 11 row:-2];
}

/** A pale blue drop sliding down the side of the head. */
- (void)drawSweatAt:(NSTimeInterval)t {
    CGFloat fall = fmod(t, 1.4) * 2.5;
    [rgb(0x9FD8FF, 1 - fmod(t, 1.4) / 1.4 * 0.6) setFill];
    [self pixelAt:14.5 row:1 + fall];
    [rgb(0xDDF2FF, 1) setFill];
    [self pixelAt:14.5 row:0.5 + fall];
}

/** A little arm waving from the right side. */
- (void)drawWaveAt:(NSTimeInterval)t {
    CGFloat lift = sin(t * 14) > 0 ? 1 : 0;
    [_palette[@"o"] setFill];
    [self pixelAt:15 row:5 - lift];
    [self pixelAt:15 row:4 - lift];
    [_palette[@"h"] setFill];
    [self pixelAt:15 row:3 - lift];
}

/** Eyes glance while working, blink at rest, turn to happy arches when done; idle moments yawn or look up. */
- (void)drawFaceAt:(NSTimeInterval)t idle:(Idle)idle {
    NSColor *ink = rgb(0x2A1915, 1);
    CGFloat look = self.mood == MoodThinking && !self.panicked ? (fmod(t, 2.4) < 1.2 ? -1 : 1) : 0;
    BOOL petting = self.petAt && t - self.petAt >= 0 && t - self.petAt < 1.6;
    BOOL munching = self.snackAt && t - self.snackAt >= 0.6 && t - self.snackAt < 1.6;
    BOOL calm = self.mood != MoodNeedsYou && self.mood != MoodDone && !self.panicked && !petting;
    BOOL blink = calm && (self.sleepy || idle == IdleYawn || fmod(t, 3.7) < 0.14);
    CGFloat eyeRow = 5 - _eyeLift;
    for (CGFloat eye = 4; eye <= 10; eye += 6) {
        CGFloat x = eye + look;
        [ink setFill];
        if (self.mood == MoodDone || petting) {
            [self pixelAt:x - 0.5 row:5]; [self pixelAt:x + 0.5 row:4]; [self pixelAt:x + 1.5 row:5];
        } else if (self.tired && calm) {
            [self pixelAt:x row:eyeRow]; [self pixelAt:x + 1 row:eyeRow];
            [NSColor.whiteColor setFill];
            [self pixelAt:x + 1 row:eyeRow];
        } else if (blink) {
            [self pixelAt:x row:eyeRow]; [self pixelAt:x + 1 row:eyeRow];
        } else {
            [self pixelAt:x + 1 row:eyeRow - 1]; [self pixelAt:x row:eyeRow]; [self pixelAt:x + 1 row:eyeRow];
            [NSColor.whiteColor setFill];
            [self pixelAt:x row:eyeRow - 1];
        }
    }
    [ink setFill];
    if (munching) {
        BOOL open = fmod(t * 8, 2) < 1;
        [self pixelAt:7 row:7]; [self pixelAt:8 row:7];
        if (open) { [self pixelAt:7 row:8]; [self pixelAt:8 row:8]; }
    } else if (self.mood == MoodDone || petting) {
        [self pixelAt:7 row:7]; [self pixelAt:8 row:7];
    } else if (self.panicked) {
        [self pixelAt:7 row:7]; [self pixelAt:8 row:7]; [self pixelAt:7 row:8]; [self pixelAt:8 row:8];
    } else if (idle == IdleYawn) {
        for (CGFloat row = 6.5; row <= 8; row += 0.5) { [self pixelAt:7 row:row]; [self pixelAt:8 row:row]; }
    }
}

/** A floating "?" when Claude needs you, drifting "z"s when it dozes, twinkling sparkles when it is done. */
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
    if (self.grooving && self.mood == MoodReady && !self.sleepy) {
        NSArray<NSString *> *note = @[@"..XX", @"..X.", @"..X.", @"XXX.", @"XX.."];
        for (int i = 0; i < 2; i++) {
            CGFloat phase = fmod(t / 1.8 + i * 0.5, 1);
            NSColor *ink = [rgb(i ? 0x9FD8FF : 0xFFD75F, 1) colorWithAlphaComponent:1 - phase];
            drawSprite(note, @{@"X": ink}, 36 + i * 4 + sin(phase * M_PI * 2) * 1.5, 14 + phase * 14, 1.2);
        }
    }
    if (self.sleepy && self.mood == MoodReady && !self.grooving) {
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

/**
 * The tool in hand: a scribbling pencil, a painting brush, a circling magnifier, a terminal with a blinking cursor,
 * a spinning globe, a hammer striking sparks, a bubbling flask, or a little buddy hopping along while agents run.
 */
- (void)drawPropAt:(NSTimeInterval)t {
    const CGFloat px = 1.5;
    if ([self.prop isEqualToString:@"build"]) { [self drawHammerAt:t pixel:px]; return; }
    if ([self.prop isEqualToString:@"brush"]) {
        drawSprite(@[@".....ww", @"....ww.", @"...ww..", @"..mm...", @".ppp...", @"pp....."],
                   @{@"w": rgb(0xC98B5A, 1), @"m": rgb(0xD0D8E0, 1), @"p": rgb(0xFF9EB5, 1)},
                   34 + round(sin(t * 7) * 3) / 2, 18 + round(cos(t * 7) * 2) / 2, px);
        return;
    }
    if ([self.prop isEqualToString:@"test"]) {
        drawSprite(@[@"..ggg..", @"..g.g..", @"..g.g..", @".g...g.", @"g.lll.g", @"glllllg", @".ggggg."],
                   @{@"g": rgb(0xD0E8F0, 0.85), @"l": rgb(0x7EE787, 1)}, 34, 16, px);
        for (int i = 0; i < 3; i++) {
            CGFloat rise = fmod(t * 0.9 + i / 3.0, 1);
            [rgb(0xB8F5BE, 1 - rise) setFill];
            NSRectFill(NSMakeRect(37 + (i - 1) * 2 + round(sin(t * 5 + i) * 2) / 2, 16 + rise * 10, px, px));
        }
        return;
    }
    if ([self.prop isEqualToString:@"buddy"]) {
        drawSprite(@[@"..oooo..", @".oooooo.", @".okooko.", @".oooooo.", @"..o..o.."],
                   @{@"o": rgb(0x4FC7A0, 1), @"k": rgb(0x1E2A24, 1)}, 33, 12 + round(fabs(sin(t * 8)) * 6) / 2, px);
        return;
    }
    if ([self.prop isEqualToString:@"edit"]) {
        drawSprite(@[@".....ee", @"....yee", @"...yyy.", @"..yyy..", @".wyy...", @".ww....", @"k......"],
                   @{@"e": rgb(0xFF9EB5, 1), @"y": rgb(0xFFD75F, 1), @"w": rgb(0xF2C9A0, 1), @"k": rgb(0x3A2A24, 1)},
                   34 + round(sin(t * 12) * 2) / 2, 19 + round(fabs(sin(t * 12)) * 2) / 2, px);
    } else if ([self.prop isEqualToString:@"search"]) {
        drawSprite(@[@".rrr...", @"rgggr..", @"rgggr..", @"rgggr..", @".rrrh..", @"....hh.", @".....hh"],
                   @{@"r": rgb(0xD0D8E0, 1), @"g": rgb(0x9FD8FF, 0.55), @"h": rgb(0x8B5A3C, 1)},
                   34 + round(cos(t * 4) * 3) / 2, 20 + round(sin(t * 4) * 2) / 2, px);
    } else if ([self.prop isEqualToString:@"run"]) {
        BOOL cursor = fmod(t, 0.8) < 0.45;
        drawSprite(@[@"BBBBBBBB", @"BbbbbbbB", @"BgbbbbbB", @"BbgbbbbB", cursor ? @"BgbcccbB" : @"BgbbbbbB", @"BBBBBBBB"],
                   @{@"B": rgb(0x6A6A78, 1), @"b": rgb(0x1E1E24, 1), @"g": rgb(0x7EE787, 1), @"c": NSColor.whiteColor},
                   33, 18, px);
    } else if ([self.prop isEqualToString:@"web"]) {
        NSArray<NSString *> *mask = @[@"..xxx..", @".xxxxx.", @"xxxxxxx", @"xxxxxxx", @"xxxxxxx", @".xxxxx.", @"..xxx.."];
        NSArray<NSString *> *land = @[@"..ll......l...", @".lll....lll...", @"llll...llll..l", @".ll.....lll.ll",
                                      @"..l......l..l.", @".........ll...", @"....l........."];
        NSInteger shift = (NSInteger)(t * 3) % 14;
        NSMutableArray<NSString *> *globe = [NSMutableArray new];
        for (NSUInteger y = 0; y < mask.count; y++) {
            NSMutableString *row = [NSMutableString new];
            for (NSUInteger x = 0; x < 7; x++) {
                BOOL inside = [mask[y] characterAtIndex:x] == 'x';
                BOOL ground = [land[y] characterAtIndex:(x + shift) % 14] == 'l';
                [row appendString:!inside ? @"." : ground ? @"l" : @"o"];
            }
            [globe addObject:row];
        }
        drawSprite(globe, @{@"o": rgb(0x5AA9F0, 1), @"l": rgb(0x7EE787, 1)}, 34, 19 + round(sin(t * 3) * 2) / 2, px);
    }
}

/** A hammer swinging from its grip, striking with a burst of sparks at the bottom of each swing. */
- (void)drawHammerAt:(NSTimeInterval)t pixel:(CGFloat)px {
    CGFloat phase = fmod(t * 2.4, 1);
    CGFloat angle = 38 * cos(phase * 2 * M_PI);
    NSPoint pivot = NSMakePoint(37.5, 6);
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *swing = [NSAffineTransform transform];
    [swing translateXBy:pivot.x yBy:pivot.y];
    [swing rotateByDegrees:angle];
    [swing translateXBy:-pivot.x yBy:-pivot.y];
    [swing concat];
    drawSprite(@[@"hhhhh", @"hhhhh", @"..w..", @"..w..", @"..w..", @"..w..", @"..g.."],
               @{@"h": rgb(0xB8C0CC, 1), @"w": rgb(0xC98B5A, 1), @"g": rgb(0x5A3A2A, 1)},
               pivot.x - 2.5 * px, pivot.y + 7 * px, px);
    [NSGraphicsContext restoreGraphicsState];
    if (fabs(phase - 0.5) > 0.09) return;
    CGFloat rad = angle * M_PI / 180;
    NSPoint head = NSMakePoint(pivot.x - sin(rad) * 6 * px, pivot.y + cos(rad) * 6 * px);
    [rgb(0xFFE08A, 1) setFill];
    CGFloat offsets[3][2] = {{3, 2}, {4, -1}, {2, -3}};
    for (int i = 0; i < 3; i++) NSRectFill(NSMakeRect(head.x + offsets[i][0], head.y + offsets[i][1], 1.5, 1.5));
}

@end

/**
 * A meter drawn like the pixel sliders: a recessed channel with notched corners, filled in the meter's colour and
 * shaded like the critter (a lighter row on top, a darker one beneath).
 */
@interface Bar : NSView
@property CGFloat fraction;
@property NSColor *color;
@end

@implementation Bar
- (NSSize)intrinsicContentSize { return NSMakeSize(40, 8); }
- (void)drawRect:(NSRect)dirty {
    const CGFloat u = 2;
    NSRect b = self.bounds;
    CGFloat h = MIN(8, floor(b.size.height / u) * u), y = round((b.size.height - h) / 2), w = floor(b.size.width / u) * u;
    CGFloat filled = round(MAX(0, MIN(1, self.fraction)) * w / u) * u;
    if (self.fraction > 0 && filled < u) filled = u;
    [[NSColor colorWithWhite:0.5 alpha:0.3] setFill];
    NSRectFill(NSMakeRect(u, y, w - 2 * u, h));
    NSRectFill(NSMakeRect(0, y + u, w, h - 2 * u));
    if (filled <= 0) return;
    NSColor *body = self.color ?: NSColor.whiteColor;
    [body setFill];
    NSRectFill(NSMakeRect(MIN(u, filled), y, MAX(0, filled - u), h));
    NSRectFill(NSMakeRect(0, y + u, filled, h - 2 * u));
    [[body blendedColorWithFraction:0.4 ofColor:NSColor.whiteColor] setFill];
    NSRectFill(NSMakeRect(MIN(u, filled), y + h - u, MAX(0, filled - u), u));
    [[body blendedColorWithFraction:0.3 ofColor:NSColor.blackColor] setFill];
    NSRectFill(NSMakeRect(MIN(u, filled), y, MAX(0, filled - u), u));
}
@end

/** Pixel confetti that bursts across the whole bar and falls away; it never takes touches. */
@interface Confetti : NSView
- (void)burstAt:(NSTimeInterval)now;
- (void)stepTo:(NSTimeInterval)now;
@end

typedef struct { CGFloat x, y, vx, vy; int color; } Piece;
enum { kPieces = 90 };

@implementation Confetti {
    Piece _pieces[kPieces];
    NSTimeInterval _start, _last;
}

- (NSView *)hitTest:(NSPoint)point { return nil; }

- (void)burstAt:(NSTimeInterval)now {
    if (reduceMotion()) return;
    _start = _last = now;
    CGFloat width = MAX(self.bounds.size.width, 600);
    for (int i = 0; i < kPieces; i++)
        _pieces[i] = (Piece){arc4random_uniform((uint32_t)width), arc4random_uniform(10), ((int)arc4random_uniform(80) - 40),
                             40 + arc4random_uniform(70), (int)arc4random_uniform(6)};
}

- (void)stepTo:(NSTimeInterval)now {
    if (!_start || now - _start > 3) return;
    CGFloat dt = now - _last;
    _last = now;
    for (int i = 0; i < kPieces; i++) {
        _pieces[i].vy -= 140 * dt;
        _pieces[i].x += _pieces[i].vx * dt;
        _pieces[i].y += _pieces[i].vy * dt;
    }
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    if (!_start || _last - _start > 3) return;
    static const int colors[] = {0xFF5F5F, 0xFFD75F, 0x5FFFD7, 0x5AA9F0, 0x9D8CFF, 0xFF9EB5};
    CGFloat fade = MIN(1, (3 - (_last - _start)) / 0.8);
    for (int i = 0; i < kPieces; i++) {
        [rgb(colors[_pieces[i].color], fade) setFill];
        NSRectFill(NSMakeRect(round(_pieces[i].x), round(_pieces[i].y), 2, 2));
    }
}

@end

/** Hold this long on "Allow" to approve; shorter touches do nothing, so a stray brush can never approve a command. */
static const NSTimeInterval kHoldToAllow = 0.7;

/** A button that fires only after being held, filling from left to right while you hold it. */
@interface HoldButton : NSView
@property (copy) void (^onHold)(void);
@property NSString *title;
- (void)stepTo:(NSTimeInterval)now;
- (void)reset;
@end

@implementation HoldButton {
    NSTimeInterval _pressedAt;
    CGFloat _progress;
    BOOL _fired;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) self.allowedTouchTypes = NSTouchTypeMaskDirect;
    return self;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(112, 30); }

- (void)reset { _pressedAt = 0; _progress = 0; _fired = NO; self.needsDisplay = YES; }

- (void)touchesBeganWithEvent:(NSEvent *)event { if (!_fired) _pressedAt = NSProcessInfo.processInfo.systemUptime; }
- (void)touchesEndedWithEvent:(NSEvent *)event { if (!_fired) [self reset]; }
- (void)touchesCancelledWithEvent:(NSEvent *)event { if (!_fired) [self reset]; }
- (void)mouseDown:(NSEvent *)event { [self touchesBeganWithEvent:event]; }
- (void)mouseUp:(NSEvent *)event { [self touchesEndedWithEvent:event]; }

- (void)stepTo:(NSTimeInterval)now {
    if (!_pressedAt || _fired) return;
    _progress = MIN(1, (now - _pressedAt) / kHoldToAllow);
    self.needsDisplay = YES;
    if (_progress < 1) return;
    _fired = YES;
    if (self.onHold) self.onHold();
}

- (void)drawRect:(NSRect)dirty {
    if (self.hidden) return;
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:6 yRadius:6];
    [rgb(0x1F3B2A, 1) setFill];
    [shape fill];
    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    [rgb(0x3FB950, 1) setFill];
    NSRectFill(NSMakeRect(0, 0, self.bounds.size.width * _progress, self.bounds.size.height));
    [NSGraphicsContext restoreGraphicsState];
    NSString *text = _fired ? @"Allowed" : _progress > 0 ? @"Keep holding…" : self.title;
    NSDictionary *style = @{NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
                            NSForegroundColorAttributeName: NSColor.whiteColor};
    NSSize size = [text sizeWithAttributes:style];
    [text drawAtPoint:NSMakePoint((self.bounds.size.width - size.width) / 2, (self.bounds.size.height - size.height) / 2) withAttributes:style];
}

@end


/** Claude's warm coral, and the cream used for quiet controls beside it. */
static NSColor *coral(CGFloat alpha) { return rgb(0xD97757, alpha); }
static NSColor *cream(CGFloat alpha) { return rgb(0xF5E6D3, alpha); }

/** A colour that follows the system theme: one value in light mode, another in dark. */
static NSColor *adaptive(int light, int dark, CGFloat alpha) {
    return [NSColor colorWithName:nil dynamicProvider:^NSColor *(NSAppearance *appearance) {
        BOOL isDark = [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] == NSAppearanceNameDarkAqua;
        return rgb(isDark ? dark : light, alpha);
    }];
}
static NSColor *popInk(void) { return adaptive(0x2B2622, 0xF4EFE9, 1); }
static NSColor *popDim(void) { return adaptive(0x2B2622, 0xF4EFE9, 0.58); }
static NSColor *popPlate(CGFloat alpha) { return adaptive(0x2B2622, 0xFFFFFF, alpha); }
static NSColor *popCoralInk(void) { return adaptive(0xB4553A, 0xF0A58A, 1); }

/**
 * A seek bar made of pixel blocks that fill in coral as the song plays, with a cream playhead.
 * Tap or drag it, on the Touch Bar or with the mouse; it seeks when you let go.
 */
@interface PixelSeek : NSView
@property CGFloat fraction;
@property BOOL dragging;
@property (copy) void (^onSeek)(CGFloat fraction);
@end

@implementation PixelSeek

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) self.allowedTouchTypes = NSTouchTypeMaskDirect;
    return self;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(150, 18); }

/**
 * Draws a recessed pixel channel, the played part in coral shaded like the critter (light row on top, dark below),
 * and a tiny pixel critter riding along as the playhead.
 */
- (void)drawRect:(NSRect)dirty {
    const CGFloat u = 2;
    NSRect b = self.bounds;
    CGFloat left = 7, width = b.size.width - 14, h = 4 * u, y = round((b.size.height - h) / 2);
    CGFloat filled = round(MAX(0, MIN(1, self.fraction)) * width / u) * u;
    [[NSColor colorWithWhite:0.5 alpha:0.28] setFill];
    NSRectFill(NSMakeRect(left + u, y, width - 2 * u, h));
    NSRectFill(NSMakeRect(left, y + u, width, h - 2 * u));
    if (filled > 0) {
        NSColor *body = coral(1), *light = [body blendedColorWithFraction:0.35 ofColor:NSColor.whiteColor];
        NSColor *dark = [body blendedColorWithFraction:0.3 ofColor:NSColor.blackColor];
        [body setFill];
        NSRectFill(NSMakeRect(left + u, y, MAX(0, filled - u), h));
        NSRectFill(NSMakeRect(left, y + u, filled, h - 2 * u));
        [light setFill];
        NSRectFill(NSMakeRect(left + u, y + h - u, MAX(0, filled - u), u));
        [dark setFill];
        NSRectFill(NSMakeRect(left + u, y, MAX(0, filled - u), u));
    }
    [self drawRiderAt:left + filled centerY:y + h / 2];
}

/** The playhead: a little pixel critter, a touch bigger while being dragged. */
- (void)drawRiderAt:(CGFloat)x centerY:(CGFloat)cy {
    NSArray<NSString *> *rider = @[@".ooooo.", @"ohoooos", @"oeoooes", @"ooooooo", @".s.s.s."];
    CGFloat p = self.dragging ? 2 : 1.7;
    CGFloat w = rider.firstObject.length * p, top = round(cy + rider.count * p / 2 + 1);
    NSColor *body = cream(1);
    NSDictionary *palette = @{@"o": body, @"h": NSColor.whiteColor, @"s": [body blendedColorWithFraction:0.3 ofColor:coral(1)],
                              @"e": rgb(0x2A1915, 1)};
    drawSprite(rider, palette, round(x - w / 2), top, p);
}

- (void)followX:(CGFloat)x {
    self.dragging = YES;
    self.fraction = MAX(0, MIN(1, (x - 3) / (self.bounds.size.width - 6)));
    self.needsDisplay = YES;
}

- (void)finish {
    self.dragging = NO;
    if (self.onSeek) self.onSeek(self.fraction);
}

- (CGFloat)touchX:(NSEvent *)event {
    NSTouch *touch = [event touchesMatchingPhase:NSTouchPhaseAny inView:self].anyObject;
    return [touch locationInView:self].x;
}

- (void)touchesBeganWithEvent:(NSEvent *)event { [self followX:[self touchX:event]]; }
- (void)touchesMovedWithEvent:(NSEvent *)event { [self followX:[self touchX:event]]; }
- (void)touchesEndedWithEvent:(NSEvent *)event { [self finish]; }
- (void)touchesCancelledWithEvent:(NSEvent *)event { self.dragging = NO; }
- (void)mouseDown:(NSEvent *)event { [self followX:[self convertPoint:event.locationInWindow fromView:nil].x]; }
- (void)mouseDragged:(NSEvent *)event { [self followX:[self convertPoint:event.locationInWindow fromView:nil].x]; }
- (void)mouseUp:(NSEvent *)event { [self finish]; }

@end

static NSTextField *label(NSFont *font, NSColor *color) {
    NSTextField *l = [NSTextField labelWithString:@""];
    l.font = font;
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

/** True when a shell command looks like the given kind of work, matched on whole words. */
static BOOL commandIs(NSString *cmd, NSString *pattern) {
    return [cmd rangeOfString:pattern options:NSRegularExpressionSearch | NSCaseInsensitiveSearch].location != NSNotFound;
}

/** Maps a tool name (and, for Bash, its command) to what the critter says it is doing and the prop it holds. */
static NSArray<NSString *> *activity(NSString *tool, NSString *cmd) {
    if ([tool isEqualToString:@"Bash"] && cmd.length) {
        if (commandIs(cmd, @"\\b(test|tests|jest|vitest|pytest|rspec|mocha|spec)\\b")) return @[@"Running tests", @"test"];
        if (commandIs(cmd, @"\\b(build|make|compile|install|clang|gcc|swiftc|cargo|gradle|gradlew|xcodebuild|tsc|webpack|vite)\\b"))
            return @[@"Building", @"build"];
    }
    NSDictionary *known = @{@"Edit": @[@"Editing files", @"edit"], @"Write": @[@"Writing files", @"brush"],
                            @"NotebookEdit": @[@"Editing files", @"edit"], @"Read": @[@"Reading files", @"search"],
                            @"Grep": @[@"Searching", @"search"], @"Glob": @[@"Searching", @"search"],
                            @"Bash": @[@"Running commands", @"run"], @"WebFetch": @[@"Browsing the web", @"web"],
                            @"WebSearch": @[@"Browsing the web", @"web"], @"Agent": @[@"Running agents", @"buddy"],
                            @"Task": @[@"Running agents", @"buddy"]};
    if (!tool.length) return @[@"Working", @""];
    return known[tool] ?: @[[tool hasPrefix:@"mcp__"] ? @"Using tools" : tool, @""];
}

/** The word on the title while Claude works: one per turn, changing every 45 seconds. */
static NSString *workingWord(NSDate *turnStart) {
    static NSArray<NSString *> *words;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        words = @[@"Noodling", @"Percolating", @"Tinkering", @"Mulling", @"Brewing", @"Whittling", @"Scheming",
                  @"Untangling", @"Puzzling", @"Simmering", @"Rummaging", @"Doodling", @"Fiddling", @"Pondering",
                  @"Cogitating", @"Marinating", @"Sleuthing", @"Kneading", @"Conjuring", @"Wrangling", @"Spelunking",
                  @"Hatching", @"Sculpting", @"Crunching", @"Musing", @"Stitching", @"Juggling", @"Distilling",
                  @"Plotting", @"Mapping", @"Weaving", @"Polishing", @"Hunting", @"Assembling", @"Riffing",
                  @"Gardening", @"Baking", @"Whisking", @"Sifting", @"Fermenting", @"Tempering", @"Glazing",
                  @"Folding", @"Braiding", @"Knitting", @"Crocheting", @"Quilting", @"Embroidering", @"Tailoring",
                  @"Hemming", @"Carving", @"Chiseling", @"Sanding", @"Varnishing", @"Soldering", @"Welding",
                  @"Forging", @"Smelting", @"Tuning", @"Calibrating", @"Charting", @"Surveying", @"Scouting",
                  @"Foraging", @"Trekking", @"Wandering", @"Meandering", @"Rambling", @"Roaming", @"Orbiting",
                  @"Stargazing", @"Daydreaming", @"Brainstorming", @"Hypothesizing", @"Theorizing", @"Deducing",
                  @"Inferring", @"Reckoning", @"Tallying", @"Tabulating", @"Composing", @"Harmonizing",
                  @"Improvising", @"Jamming", @"Strumming", @"Drumming", @"Humming", @"Whistling", @"Choreographing",
                  @"Pirouetting", @"Papercrafting", @"Collaging", @"Sketching", @"Inking", @"Painting", @"Shading",
                  @"Burnishing", @"Gilding", @"Mosaicking", @"Tessellating", @"Excavating", @"Unearthing",
                  @"Decoding", @"Deciphering", @"Transmuting", @"Alchemizing", @"Enchanting", @"Spellcasting",
                  @"Summoning", @"Divining", @"Sprouting", @"Blossoming", @"Germinating", @"Pollinating",
                  @"Composting", @"Pruning", @"Grafting", @"Harvesting", @"Bundling", @"Packing", @"Shuffling",
                  @"Sorting", @"Stacking", @"Nesting", @"Tidying", @"Fluffing", @"Burrowing", @"Waddling",
                  @"Scampering", @"Zooming"];
    });
    NSTimeInterval start = turnStart.timeIntervalSince1970;
    NSInteger index = (NSInteger)start * 7 + (NSInteger)(MAX(0, -turnStart.timeIntervalSinceNow) / 45);
    return [words[(NSUInteger)labs(index) % words.count] stringByAppendingString:@"…"];
}

/**
 * Strange but true, for the idle line: the built-in list plus any lines in ~/.claude/critter-facts.txt,
 * re-read every minute so new facts show up without a restart.
 */
static NSString *oddFact(NSUInteger n) {
    static NSArray<NSString *> *builtIn, *facts;
    static NSTimeInterval loadedAt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        builtIn = @[@"Octopuses have three hearts and blue blood.",
                  @"Wombats poop cubes.",
                  @"A day on Venus is longer than its year.",
                  @"Bananas are berries. Strawberries aren't.",
                  @"Sharks are older than trees.",
                  @"Oxford University is older than the Aztec Empire.",
                  @"Cleopatra lived closer to the Moon landing than to the pyramids.",
                  @"A group of flamingos is called a flamboyance.",
                  @"Scotland's national animal is the unicorn.",
                  @"There are more chess games than atoms in the universe.",
                  @"The Eiffel Tower grows about 15 cm in summer.",
                  @"Butterflies taste with their feet.",
                  @"Lightning is about five times hotter than the Sun's surface.",
                  @"The shortest war in history lasted under an hour.",
                  @"Koala fingerprints are almost identical to ours.",
                  @"An ostrich's eye is bigger than its brain.",
                  @"The Pringles can inventor is buried in one.",
                  @"A teaspoon of neutron star weighs about a billion tons.",
                  @"Some turtles breathe through their butts.",
                  @"Your stomach grows a new lining every few days.",
                  @"The first computer bug was an actual moth.",
                  @"The first webcam watched a coffee pot.",
                  @"JavaScript was written in 10 days. It shows.",
                  @"Apollo 11's computer had about 4 KB of RAM.",
                  @"The first 1 GB hard drive weighed over 500 pounds.",
                  @"Nintendo started in 1889, selling playing cards.",
                  @"Peanuts aren't nuts. They're beans.",
                  @"A fluffy cloud can weigh over a million pounds.",
                  @"Pigeons can tell a Picasso from a Monet.",
                  @"Rats laugh when you tickle them.",
                  @"Crows remember faces and hold grudges.",
                  @"The dot on an i is called a tittle.",
                  @"Humans glow in the dark, just too faintly to see.",
                  @"Hawaiian pizza was invented in Canada.",
                  @"The US Supreme Court has a basketball court upstairs.",
                  @"Sea otters hold hands so they don't drift apart.",
                  @"Honey from Egyptian tombs was still edible.",
                  @"Jupiter could fit every other planet inside it.",
                  @"Git hosted its own code four days after it was started.",
                  @"Astronauts say space smells like seared steak."];
    });
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!facts || now - loadedAt > 60) {
        loadedAt = now;
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".claude/critter-facts.txt"];
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
        NSPredicate *real = [NSPredicate predicateWithFormat:@"length > 0 AND NOT SELF BEGINSWITH '#'"];
        NSMutableArray *lines = [NSMutableArray new];
        for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet])
            [lines addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
        facts = [builtIn arrayByAddingObjectsFromArray:[lines filteredArrayUsingPredicate:real]];
    }
    return facts[(n * 17) % facts.count];
}

/** Per-session files written by claude-critter-hook (<id>.state.json) and the statusline (<id>.status.json). */
static NSString *sessionDir(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@".claude/critter"]; }

/** Sessions with no hook event for this long are treated as closed. */
static const NSTimeInterval kStale = 12 * 3600;

static NSArray *readJSONArray(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [obj isKindOfClass:NSArray.class] ? obj : nil;
}

static NSDictionary *readJSON(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [obj isKindOfClass:NSDictionary.class] ? obj : @{};
}




/** "now" / "42s" / "12m" / "3h 5m" for a span of seconds. */
static NSString *ago(double seconds) {
    if (seconds < 5) return @"now";
    if (seconds < 60) return [NSString stringWithFormat:@"%.0fs", seconds];
    if (seconds < 3600) return [NSString stringWithFormat:@"%.0fm", floor(seconds / 60)];
    return [NSString stringWithFormat:@"%.0fh %.0fm", floor(seconds / 3600), fmod(floor(seconds / 60), 60)];
}

/** "0:42" / "12:05" / "1:02:05", the clock-style elapsed time used beside the menu bar critter. */
static NSString *clockTime(double seconds) {
    long s = (long)MAX(0, seconds);
    return s >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", s / 3600, s / 60 % 60, s % 60]
                     : [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
}

static NSDate *turnStartOf(NSDictionary *s) {
    id turn = s[@"turn"];
    return [turn isKindOfClass:NSNumber.class] ? [NSDate dateWithTimeIntervalSince1970:[turn doubleValue]] : nil;
}

/**
 * What a session is doing, read from its latest hook event: mood, title, the line under it, and the prop in hand.
 * idleLine is what to say when it is simply waiting for a prompt.
 */
static NSDictionary *describeSession(NSDictionary *s, NSString *idleLine) {
    NSString *event = s[@"e"] ?: @"";
    double t = [s[@"t"] doubleValue];
    NSDictionary *ask = s[@"ask"];
    if (ask) {
        NSString *summary = [ask[@"summary"] length] ? ask[@"summary"] : @"wants permission";
        BOOL allowable = [ask[@"allowable"] boolValue];
        return @{@"mood": @(MoodNeedsYou), @"title": @"Needs you",
                 @"sub": [NSString stringWithFormat:@"%@%@ · %@", allowable ? @"" : @"Review in terminal · ", ask[@"tool"] ?: @"Tool", summary]};
    }
    if ([event isEqualToString:@"Notification"])
        return @{@"mood": @(MoodNeedsYou), @"title": @"Needs you", @"sub": s[@"msg"] ?: @"Claude is asking for permission"};
    if ([event isEqualToString:@"Stop"] && NSDate.date.timeIntervalSince1970 - t < kDoneHold)
        return @{@"mood": @(MoodDone), @"title": @"Done!", @"sub": @"All finished"};
    if ([@[@"UserPromptSubmit", @"PreToolUse", @"PostToolUse"] containsObject:event]) {
        BOOL tool = [event isEqualToString:@"PreToolUse"];
        NSArray<NSString *> *doing = activity(tool ? s[@"tool"] : nil, tool && [s[@"cmd"] isKindOfClass:NSString.class] ? s[@"cmd"] : nil);
        NSDate *turn = turnStartOf(s);
        NSMutableDictionary *d = [@{@"mood": @(MoodThinking), @"title": turn ? workingWord(turn) : @"Thinking…", @"sub": doing[0]} mutableCopy];
        if (doing[1].length) d[@"prop"] = doing[1];
        return d;
    }
    return @{@"mood": @(MoodReady), @"title": @"Ready", @"sub": idleLine};
}



/** The song's album art with softly rounded corners; a pixel music note stands in until the cover arrives. */
@interface CoverArt : NSView
@property NSImage *image;
@property CGFloat side;
@end

@implementation CoverArt
- (NSSize)intrinsicContentSize { return NSMakeSize(self.side ?: 32, self.side ?: 32); }
- (void)drawRect:(NSRect)dirty {
    CGFloat radius = MAX(3, self.bounds.size.width / 8);
    NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:radius yRadius:radius];
    [NSGraphicsContext saveGraphicsState];
    [frame addClip];
    if (self.image) {
        NSGraphicsContext.currentContext.imageInterpolation = NSImageInterpolationHigh;
        [self.image drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    } else {
        [coral(0.35) setFill];
        NSRectFill(self.bounds);
        [cream(0.9) setFill];
        CGFloat u = self.bounds.size.width / 8;
        for (NSArray *dot in @[@[@4, @2], @[@4, @3], @[@4, @4], @[@4, @5], @[@3, @5], @[@2, @5], @[@2, @6], @[@3, @6], @[@5, @2], @[@6, @3]])
            NSRectFill(NSMakeRect([dot[0] doubleValue] * u, self.bounds.size.height - ([dot[1] doubleValue] + 1) * u, u, u));
    }
    [NSGraphicsContext restoreGraphicsState];
}
@end

/**
 * The three most vivid colours in a cover, for the ambient glow, each differing in hue from the last. A cover with too
 * little colour (black and white, grey, washed out) gets Claude's coral palette instead of a dull grey glow.
 */
static NSArray<NSColor *> *coverPalette(NSImage *cover) {
    if (!cover) return @[coral(1), cream(1)];
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:8 pixelsHigh:8 bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [cover drawInRect:NSMakeRect(0, 0, 8, 8) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
    [NSGraphicsContext restoreGraphicsState];
    NSMutableArray<NSColor *> *pixels = [NSMutableArray new];
    for (NSInteger y = 0; y < 8; y++)
        for (NSInteger x = 0; x < 8; x++) [pixels addObject:[[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace]];
    NSArray<NSColor *> *vivid = [pixels filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSColor *c, NSDictionary *b) {
        return c.brightnessComponent > 0.18 && c.saturationComponent > 0.18;
    }]];
    if (vivid.count < 3) return @[coral(1), rgb(0xE86A92, 1), cream(1)];
    NSArray<NSColor *> *pool = [vivid sortedArrayUsingComparator:^NSComparisonResult(NSColor *a, NSColor *b) {
        CGFloat sa = a.saturationComponent * a.brightnessComponent, sb = b.saturationComponent * b.brightnessComponent;
        return sa > sb ? NSOrderedAscending : sa < sb ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableArray<NSColor *> *picks = [NSMutableArray new];
    for (NSColor *c in pool) {
        BOOL distinct = YES;
        for (NSColor *p in picks) {
            CGFloat dh = fabs(c.hueComponent - p.hueComponent);
            distinct = distinct && MIN(dh, 1 - dh) > 0.07;
        }
        if (distinct) [picks addObject:c];
        if (picks.count == 3) break;
    }
    if (!picks.count) [picks addObject:pool.firstObject ?: coral(1)];
    while (picks.count < 3) [picks addObject:[picks.lastObject blendedColorWithFraction:0.35 ofColor:NSColor.whiteColor]];
    return picks;
}

/** Slow drifting clouds of colour taken from the album cover, painted behind the whole Touch Bar and the menu music card. */
@interface Glow : NSView
@property NSArray<NSColor *> *colors;
@property BOOL fading, fadesToBlack;
@property NSTimeInterval t;
@property CGFloat radius, strength;
@end

@implementation Glow

- (NSView *)hitTest:(NSPoint)point { return nil; }

- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    NSArray<NSColor *> *colors = self.colors ?: @[coral(1)];
    BOOL dark = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] == NSAppearanceNameDarkAqua;
    CGFloat strength = (self.strength ?: 1) * (dark ? 0.55 : 0.35);
    NSTimeInterval t = reduceMotion() ? 0 : self.t;
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:b xRadius:self.radius yRadius:self.radius];
    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    [[colors.firstObject colorWithAlphaComponent:strength * 0.35] setFill];
    NSRectFill(b);
    [colors enumerateObjectsUsingBlock:^(NSColor *c, NSUInteger i, BOOL *stop) {
        CGFloat x = b.size.width * (0.5 + 0.38 * sin(t * (0.21 + i * 0.07) + i * 2.1));
        CGFloat y = b.size.height * (0.5 + 0.45 * cos(t * (0.17 + i * 0.05) + i * 1.3));
        CGFloat r = MAX(b.size.width, b.size.height) * (0.55 + 0.1 * sin(t * 0.3 + i));
        NSGradient *cloud = [[NSGradient alloc] initWithColors:@[[c colorWithAlphaComponent:strength], [c colorWithAlphaComponent:0]]];
        [cloud drawFromCenter:NSMakePoint(x, y) radius:0 toCenter:NSMakePoint(x, y) radius:r options:0];
    }];
    if (self.fadesToBlack) [self fadeEdgesInto:b];
    [NSGraphicsContext restoreGraphicsState];
}

- (void)viewDidChangeEffectiveAppearance { self.needsDisplay = YES; }

/** Dissolves the glow gradually into the Touch Bar's black at both ends, so the colour never ends in a visible line. */
- (void)fadeEdgesInto:(NSRect)b {
    NSArray *shades = @[NSColor.blackColor, [NSColor colorWithWhite:0 alpha:0.55], [NSColor colorWithWhite:0 alpha:0.15], [NSColor colorWithWhite:0 alpha:0]];
    CGFloat stops[] = {0, 0.3, 0.65, 1};
    NSGradient *fade = [[NSGradient alloc] initWithColors:shades atLocations:stops colorSpace:NSColorSpace.sRGBColorSpace];
    CGFloat side = MIN(140, b.size.width / 6);
    [fade drawInRect:NSMakeRect(0, 0, side, b.size.height) angle:0];
    [fade drawInRect:NSMakeRect(NSMaxX(b) - side, 0, side, b.size.height) angle:180];
}

@end

/** Lays a glow behind everything else in a view, filling it. */
static Glow *glowBehind(NSView *view, CGFloat radius) {
    Glow *glow = [Glow new];
    glow.radius = radius;
    glow.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:glow positioned:NSWindowBelow relativeTo:nil];
    [NSLayoutConstraint activateConstraints:@[
        [glow.leadingAnchor constraintEqualToAnchor:view.leadingAnchor], [glow.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [glow.topAnchor constraintEqualToAnchor:view.topAnchor], [glow.bottomAnchor constraintEqualToAnchor:view.bottomAnchor]]];
    return glow;
}

/** The Touch Bar's now-playing chip: just the album art, dimmed while paused. Tap to open the controls. */
@interface MusicChip : NSView
@property CoverArt *art;
@property (nonatomic) BOOL playing;
@end

@implementation MusicChip

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.art = [CoverArt new];
    self.art.side = 24;
    self.art.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.art];
    [NSLayoutConstraint activateConstraints:@[
        [self.art.centerXAnchor constraintEqualToAnchor:self.centerXAnchor], [self.art.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.widthAnchor constraintEqualToConstant:30], [self.heightAnchor constraintEqualToConstant:30]]];
    return self;
}

- (void)setPlaying:(BOOL)playing {
    _playing = playing;
    self.art.alphaValue = playing ? 1 : 0.45;
}

@end

/** Pixel-art icons for the controls, drawn in the critter's style; 'X' marks a pixel. */
static NSDictionary<NSString *, NSArray<NSString *> *> *pixelIcons(void) {
    static NSDictionary *icons;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        icons = @{
            @"sun": @[@"X...X...X", @".X.....X.", @"...XXX...", @"..XXXXX..", @"X.XXXXX.X", @"..XXXXX..", @"...XXX...", @".X.....X.", @"X...X...X"],
            @"speaker": @[@"...X.....", @"..XX..X..", @"XXXX...X.", @"XXXX.X.X.", @"XXXX.X.X.", @"XXXX...X.", @"..XX..X..", @"...X....."],
            @"muted": @[@"...X.....", @"..XX.....", @"XXXX.X.X.", @"XXXX..X..", @"XXXX.X.X.", @"XXXX.....", @"..XX.....", @"...X....."],
            @"previous": @[@"...X...X", @"..XX..XX", @".XXX.XXX", @"XXXXXXXX", @".XXX.XXX", @"..XX..XX", @"...X...X"],
            @"next": @[@"X...X...", @"XX..XX..", @"XXX.XXX.", @"XXXXXXXX", @"XXX.XXX.", @"XX..XX..", @"X...X..."],
            @"play": @[@"X......", @"XXX....", @"XXXXX..", @"XXXXXXX", @"XXXXX..", @"XXX....", @"X......"],
            @"pause": @[@"XX..XX", @"XX..XX", @"XX..XX", @"XX..XX", @"XX..XX", @"XX..XX", @"XX..XX"],
            @"down": @[@"X.....X", @".X...X.", @"..X.X..", @"...X..."],
            @"close": @[@"X...X", @".X.X.", @"..X..", @".X.X.", @"X...X"],
            @"gamepad": @[@".XXXXXXX.", @"XX.XXXX.X", @"X...XX.XX", @"XX.XXXXXX", @".XXX.XXX."],
            @"doc": @[@"XXXX.", @"X..XX", @"X...X", @"X.X.X", @"X...X", @"X.X.X", @"XXXXX"],
            @"clock": @[@".XXX.", @"X.X.X", @"X.XXX", @"X...X", @".XXX."],
        };
    });
    return icons;
}

/**
 * A button drawn as a pixel-art icon, optionally on a rounded coral plate. It works with a finger on the Touch Bar and
 * with the mouse, dims while pressed, and sends its action when let go.
 */
@interface PixelButton : NSView
@property (nonatomic) NSString *icon;
@property NSColor *ink, *plate;
@property CGFloat unit, width;
@property (weak) id target;
@property SEL action;
@property (copy) NSString *sid;
@property BOOL pressed;
@end

@implementation PixelButton

+ (instancetype)icon:(NSString *)icon width:(CGFloat)width target:(id)target action:(SEL)action {
    PixelButton *b = [PixelButton new];
    b.icon = icon;
    b.width = width;
    b.target = target;
    b.action = action;
    b.unit = 2;
    b.ink = cream(0.9);
    b.allowedTouchTypes = NSTouchTypeMaskDirect;
    return b;
}

- (void)setIcon:(NSString *)icon { _icon = icon; self.needsDisplay = YES; }
- (NSSize)intrinsicContentSize { return NSMakeSize(self.width ?: 30, 30); }

- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    if (self.plate) [self drawPixelPlateIn:b];
    NSArray<NSString *> *rows = pixelIcons()[self.icon];
    CGFloat u = self.unit, w = rows.firstObject.length * u, h = rows.count * u;
    CGFloat x0 = round((b.size.width - w) / 2), top = round((b.size.height + h) / 2);
    [[self.ink colorWithAlphaComponent:self.pressed ? 0.5 : self.ink.alphaComponent] setFill];
    [rows enumerateObjectsUsingBlock:^(NSString *row, NSUInteger y, BOOL *stop) {
        for (NSUInteger x = 0; x < row.length; x++)
            if ([row characterAtIndex:x] == 'X') NSRectFill(NSMakeRect(x0 + x * u, top - (y + 1) * u, u, u));
    }];
}

/**
 * A coral block shaded like the critter's body: corners notched a pixel in, a lighter row along the top, a darker row
 * along the bottom. Pressing sinks it a pixel and drops the shadow.
 */
- (void)drawPixelPlateIn:(NSRect)b {
    const CGFloat u = 2;
    CGFloat h = MIN(26, b.size.height - 2), w = b.size.width - 2 * u;
    CGFloat x = round((b.size.width - w) / 2), y = round((b.size.height - h) / 2) - (self.pressed ? u / 2 : 0);
    NSColor *body = self.plate, *light = [self.plate blendedColorWithFraction:0.35 ofColor:NSColor.whiteColor];
    NSColor *dark = [self.plate blendedColorWithFraction:0.3 ofColor:NSColor.blackColor];
    [(self.pressed ? body : dark) setFill];
    NSRectFill(NSMakeRect(x + u, y, w - 2 * u, u));
    [body setFill];
    NSRectFill(NSMakeRect(x, y + u, w, h - 2 * u));
    NSRectFill(NSMakeRect(x + u, y + u, w - 2 * u, h - u));
    [light setFill];
    NSRectFill(NSMakeRect(x + u, y + h - u, w - 2 * u, u));
    NSRectFill(NSMakeRect(x, y + h - 2 * u, u, u));
    [dark setFill];
    NSRectFill(NSMakeRect(x + w - u, y + u, u, u));
}

- (void)press:(BOOL)down {
    self.pressed = down;
    self.needsDisplay = YES;
}

- (void)fire {
    [self press:NO];
    if (self.target && self.action) [NSApp sendAction:self.action to:self.target from:self];
}

- (void)touchesBeganWithEvent:(NSEvent *)event { [self press:YES]; }
- (void)touchesEndedWithEvent:(NSEvent *)event { [self fire]; }
- (void)touchesCancelledWithEvent:(NSEvent *)event { [self press:NO]; }
- (void)mouseDown:(NSEvent *)event { [self press:YES]; }
- (void)mouseUp:(NSEvent *)event { [self fire]; }

@end

/** Previous / play-pause / next, with play-pause as the one coral button; returns the stack and hands back play-pause. */
static NSStackView *transportControls(id target, CGFloat width, PixelButton *__strong *playPause) {
    BOOL touchBar = width > 40;
    NSColor *ink = touchBar ? cream(0.9) : popInk();
    PixelButton *previous = [PixelButton icon:@"previous" width:width target:target action:@selector(mediaPrevious)];
    PixelButton *next = [PixelButton icon:@"next" width:width target:target action:@selector(mediaNext)];
    PixelButton *play = [PixelButton icon:@"play" width:width target:target action:@selector(mediaPlayPause)];
    previous.ink = next.ink = ink;
    play.ink = NSColor.whiteColor;
    play.plate = coral(1);
    if (!touchBar) previous.unit = next.unit = play.unit = 1.5;
    *playPause = play;
    NSStackView *controls = [NSStackView stackViewWithViews:@[previous, play, next]];
    controls.spacing = touchBar ? 2 : 4;
    return controls;
}

/** One session on the stage: its critter, its name underneath, and a speech bubble when it is asking something. */
@interface Actor : NSView
@property Critter *critter;
@property NSTextField *name, *bubble;
@property (copy) void (^onClick)(void);
@end

@implementation Actor

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.critter = [Critter new];
    self.critter.clickThrough = YES;
    self.name = [NSTextField labelWithString:@""];
    self.name.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightSemibold];
    self.name.alignment = NSTextAlignmentCenter;
    self.name.lineBreakMode = NSLineBreakByTruncatingTail;
    self.bubble = [NSTextField labelWithString:@""];
    self.bubble.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightBold];
    self.bubble.textColor = rgb(0x2A1915, 1);
    self.bubble.drawsBackground = YES;
    self.bubble.backgroundColor = cream(1);
    self.bubble.wantsLayer = YES;
    self.bubble.layer.cornerRadius = 4;
    self.bubble.lineBreakMode = NSLineBreakByTruncatingTail;
    for (NSView *v in @[self.critter, self.name, self.bubble]) [self addSubview:v];
    return self;
}

- (NSView *)hitTest:(NSPoint)point { return NSPointInRect([self convertPoint:point fromView:self.superview], self.bounds) ? self : nil; }
- (void)mouseDown:(NSEvent *)event {}
- (void)mouseUp:(NSEvent *)event { if (self.onClick) self.onClick(); }

/** Lays the actor out with its critter at the given scale; the front actor is drawn bigger and lower on the stage. */
- (void)layoutWithScale:(CGFloat)scale {
    self.critter.scale = scale;
    NSSize c = self.critter.intrinsicContentSize;
    CGFloat w = self.bounds.size.width;
    self.name.frame = NSMakeRect(0, 0, w, 14);
    self.critter.frame = NSMakeRect((w - c.width) / 2 + 6 * scale, 15, c.width, c.height);
    [self.bubble sizeToFit];
    NSSize b = self.bubble.frame.size;
    CGFloat bw = MIN(b.width + 10, w + 30);
    self.bubble.frame = NSMakeRect((w - bw) / 2, NSMaxY(self.critter.frame) - 2, bw, b.height + 2);
}

@end

/**
 * The pixel stage at the top of the menu: every open session as a critter, a sun by day and a moon by night (it follows
 * the system theme), the session that needs you stepping forward with its question in a speech bubble.
 */
@interface StageView : NSView
@property NSMutableDictionary<NSString *, Actor *> *actors;
@property NSArray<NSString *> *order;
@property NSString *front;
@property NSTextField *caption;
@end

@implementation StageView

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.actors = [NSMutableDictionary new];
    self.caption = [NSTextField labelWithString:@""];
    self.caption.font = [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightSemibold];
    [self addSubview:self.caption];
    return self;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(NSViewNoIntrinsicMetric, 138); }

- (BOOL)isDark { return [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] == NSAppearanceNameDarkAqua; }

- (void)drawRect:(NSRect)dirty {
    BOOL dark = self.isDark;
    NSRect b = self.bounds;
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:b xRadius:12 yRadius:12];
    [NSGraphicsContext saveGraphicsState];
    [shape addClip];
    NSGradient *sky = dark ? [[NSGradient alloc] initWithStartingColor:rgb(0x2A2232, 1) endingColor:rgb(0x3E2C38, 1)]
                           : [[NSGradient alloc] initWithStartingColor:rgb(0x9FD1F2, 1) endingColor:rgb(0xF7E3CF, 1)];
    [sky drawInRect:b angle:-90];
    CGFloat ground = 40;
    [(dark ? rgb(0x47303A, 1) : rgb(0xC9A27F, 1)) setFill];
    NSRectFill(NSMakeRect(0, 0, b.size.width, ground));
    [(dark ? rgb(0x553844, 1) : rgb(0xD9B592, 1)) setFill];
    NSRectFill(NSMakeRect(0, ground - 3, b.size.width, 3));
    const CGFloat u = 4;
    NSArray<NSString *> *disc = @[@"..XXXX..", @".XXXXXX.", @"XXXXXXXX", @"XXXXXXXX", @"XXXXXXXX", @"XXXXXXXX", @".XXXXXX.", @"..XXXX.."];
    NSColor *body = dark ? cream(0.9) : coral(1);
    [disc enumerateObjectsUsingBlock:^(NSString *row, NSUInteger y, BOOL *stop) {
        for (NSUInteger x = 0; x < row.length; x++) {
            BOOL bite = dark && x >= 5 && y >= 1 && y <= 6;
            if ([row characterAtIndex:x] != 'X' || bite) continue;
            [body setFill];
            NSRectFill(NSMakeRect(b.size.width - 52 + x * u, b.size.height - 18 - y * u, u, u));
        }
    }];
    if (dark) {
        [cream(0.7) setFill];
        for (NSArray *star in @[@[@40, @30], @[@120, @20], @[@210, @34], @[@290, @16], @[@170, @52]])
            NSRectFill(NSMakeRect([star[0] doubleValue], b.size.height - [star[1] doubleValue], 2, 2));
    }
    [NSGraphicsContext restoreGraphicsState];
}

- (void)viewDidChangeEffectiveAppearance { self.needsDisplay = YES; }

/** Places the actors evenly across the stage, the front one bigger and lower. */
- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    self.caption.textColor = self.isDark ? cream(0.75) : rgb(0x2B2622, 0.7);
    [self.caption sizeToFit];
    self.caption.frame = NSMakeRect(12, b.size.height - 22, self.caption.frame.size.width, 14);
    NSUInteger n = self.order.count;
    CGFloat slot = n ? MIN(84, (b.size.width - 24) / n) : 84;
    CGFloat start = (b.size.width - slot * n) / 2;
    [self.order enumerateObjectsUsingBlock:^(NSString *sid, NSUInteger i, BOOL *stop) {
        Actor *a = self.actors[sid];
        BOOL front = [sid isEqual:self.front];
        a.frame = NSMakeRect(start + i * slot - (front ? 10 : 0), front ? 6 : 20, slot + (front ? 20 : 0), 104);
        a.name.textColor = self.isDark ? cream(0.8) : rgb(0x2B2622, 0.8);
        [a layoutWithScale:front ? 2.0 : (n > 5 ? 1.25 : 1.5)];
    }];
}

@end

/** The slim music panel in the menu: pixel album art, the song, transport controls and the pixel seek bar. */
@interface MusicCard : NSView
@property CoverArt *art;
@property NSTextField *song, *time;
@property PixelButton *playPause;
@property PixelSeek *seek;
@property Glow *glow;
@end

@implementation MusicCard

- (instancetype)initWithTarget:(id)target {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.art = [CoverArt new];
    self.art.side = 40;
    self.song = label(systemFont(12, NSFontWeightSemibold), popInk());
    [self.song setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *line = [NSStackView stackViewWithViews:@[self.song]];
    PixelButton *play = nil;
    NSStackView *controls = transportControls(target, 26, &play);
    self.playPause = play;
    self.seek = [PixelSeek new];
    __weak id weakTarget = target;
    self.seek.onSeek = ^(CGFloat fraction) { [weakTarget performSelector:@selector(seekToFraction:) withObject:@(fraction)]; };
    self.time = label(numberFont(10, NSFontWeightMedium), popDim());
    [self.time setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *bottom = [NSStackView stackViewWithViews:@[controls, self.seek, self.time]];
    bottom.spacing = 8;
    NSStackView *text = [NSStackView stackViewWithViews:@[line, bottom]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 3;
    NSStackView *row = [NSStackView stackViewWithViews:@[self.art, text]];
    row.spacing = 12;
    row.edgeInsets = NSEdgeInsetsMake(10, 10, 10, 12);
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor], [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]]];
    self.glow = glowBehind(self, 12);
    return self;
}

@end

/**
 * One session in the menu list: critter, name and what it is doing, context and cost. A session waiting on you expands
 * with the exact command and Deny / Hold to allow / Open terminal. Clicking the row opens the session's terminal.
 */
@interface SessionRow : NSView
@property NSString *sid;
@property Critter *critter;
@property NSTextField *name, *doing, *meta, *command;
@property Bar *bar;
@property NSStackView *askControls;
@property HoldButton *allow;
@property BOOL waiting;
@property (copy) void (^onClick)(void);
- (instancetype)initWithSid:(NSString *)sid target:(id)target;
- (void)showSession:(NSDictionary *)s stats:(NSDictionary *)j;
@end

@implementation SessionRow

- (instancetype)initWithSid:(NSString *)sid target:(id)target {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.sid = sid;
    self.critter = [Critter new];
    self.critter.scale = 0.8;
    self.critter.clickThrough = YES;
    self.critter.hue = sessionHue(sid);
    self.name = label(systemFont(13, NSFontWeightSemibold), popInk());
    self.doing = label(systemFont(11.5, NSFontWeightRegular), popDim());
    self.meta = label(numberFont(11, NSFontWeightMedium), popDim());
    self.bar = [Bar new];
    [self.bar.widthAnchor constraintEqualToConstant:42].active = YES;
    for (NSTextField *f in @[self.name, self.doing])
        [f setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *text = [NSStackView stackViewWithViews:@[self.name, self.doing]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 1;
    NSStackView *right = [NSStackView stackViewWithViews:@[self.meta, self.bar]];
    right.orientation = NSUserInterfaceLayoutOrientationVertical;
    right.alignment = NSLayoutAttributeTrailing;
    right.spacing = 4;
    [right setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *line = [NSStackView stackViewWithViews:@[self.critter, text, [NSView new], right]];
    line.spacing = 10;

    self.command = label([NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightMedium], adaptive(0x5A2A1C, 0xF5E6D3, 1));
    self.command.drawsBackground = YES;
    self.command.backgroundColor = popPlate(0.08);
    NSButton *deny = [NSButton buttonWithTitle:@"Deny" target:target action:@selector(denyFromRow:)];
    deny.identifier = sid;
    NSButton *terminal = [NSButton buttonWithTitle:@"Open terminal" target:target action:@selector(skipFromRow:)];
    terminal.identifier = sid;
    self.allow = [HoldButton new];
    self.allow.title = @"Hold to allow";
    __weak id weakTarget = target;
    self.allow.onHold = ^{ [weakTarget performSelector:@selector(allowFromRow:) withObject:sid]; };
    NSStackView *buttons = [NSStackView stackViewWithViews:@[deny, self.allow, terminal]];
    buttons.spacing = 8;
    self.askControls = [NSStackView stackViewWithViews:@[self.command, buttons]];
    self.askControls.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.askControls.alignment = NSLayoutAttributeLeading;
    self.askControls.spacing = 8;
    self.askControls.edgeInsets = NSEdgeInsetsMake(0, 46, 0, 0);
    self.askControls.hidden = YES;

    NSStackView *stack = [NSStackView stackViewWithViews:@[line, self.askControls]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.edgeInsets = NSEdgeInsetsMake(8, 8, 8, 10);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor], [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [line.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-18],
        [self.command.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-64]]];
    return self;
}

- (void)showSession:(NSDictionary *)s stats:(NSDictionary *)j {
    double now = NSDate.date.timeIntervalSince1970, t = [s[@"t"] doubleValue];
    NSDictionary *d = describeSession(s, [s[@"e"] isEqual:@"Stop"] ? [@"Finished " stringByAppendingFormat:@"%@ ago", ago(now - t)]
                                                                   : [@"Idle " stringByAppendingString:ago(now - t)]);
    Mood mood = [d[@"mood"] integerValue];
    NSDictionary *ask = s[@"ask"];
    self.waiting = mood == MoodNeedsYou;
    self.critter.mood = mood;
    self.critter.prop = d[@"prop"];
    self.name.stringValue = j[@"session_name"] ?: [s[@"cwd"] lastPathComponent] ?: @"Claude";
    NSString *doing = ask ? [NSString stringWithFormat:@"Wants to use %@", ask[@"tool"] ?: @"a tool"] : d[@"sub"];
    NSDate *turn = turnStartOf(s);
    if (mood == MoodThinking && turn) doing = [doing stringByAppendingFormat:@" · %@", ago(-turn.timeIntervalSinceNow)];
    self.doing.stringValue = doing;
    self.doing.textColor = self.waiting ? adaptive(0xC0392B, 0xFF9A90, 1) : popDim();
    double context = [[j valueForKeyPath:@"context_window.used_percentage"] doubleValue];
    NSNumber *cost = [j valueForKeyPath:@"cost.total_cost_usd"];
    BOOL hasStats = j[@"context_window"] != nil;
    self.meta.stringValue = !hasStats ? @"" : cost ? [NSString stringWithFormat:@"%.0f%% · $%.2f", context, cost.doubleValue]
                                                   : [NSString stringWithFormat:@"%.0f%%", context];
    self.bar.hidden = !hasStats;
    self.bar.fraction = context / 100;
    self.bar.color = ramp(context);
    self.bar.needsDisplay = YES;
    self.command.stringValue = [NSString stringWithFormat:@"  %@  ", [ask[@"summary"] length] ? ask[@"summary"] : @"(see terminal)"];
    self.askControls.hidden = !ask;
    self.allow.hidden = ![ask[@"allowable"] boolValue];
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    NSBezierPath *shape = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:10 yRadius:10];
    if (self.waiting) {
        [rgb(0xFF5F5F, 0.12) setFill];
        [shape fill];
        [rgb(0xFF5F5F, 0.35) setStroke];
        [shape stroke];
    }
}

- (void)mouseDown:(NSEvent *)event {}
- (void)mouseUp:(NSEvent *)event { if (self.onClick) self.onClick(); }

@end

/**
 * What sits in the menu bar. With one session: the critter with its context ring and the state in words ("Noodling…
 * 1:45"). With several: the whole team as tiny critters. Either way a red pill when a session needs you, gold for Done!.
 */
/**
 * One line of menu bar text, drawn by hand. AppKit redraws the status item once per menu bar copy
 * under that copy's appearance, and an NSTextField re-lays itself out on each appearance change,
 * which queues the next redraw: a 60 Hz loop that cost most of the app's CPU.
 */
@interface MenuLabel : NSView
@property (nonatomic) NSString *stringValue;
@property (nonatomic) NSColor *textColor;
@property NSFont *font;
@end

@implementation MenuLabel

- (NSDictionary *)attributes { return @{NSFontAttributeName: self.font, NSForegroundColorAttributeName: self.textColor}; }

- (void)setStringValue:(NSString *)value {
    if ([value isEqualToString:_stringValue]) return;
    _stringValue = [value copy];
    [self invalidateIntrinsicContentSize];
    self.needsDisplay = YES;
}

- (void)setTextColor:(NSColor *)color {
    if ([color isEqual:_textColor]) return;
    _textColor = color;
    self.needsDisplay = YES;
}

- (NSSize)intrinsicContentSize {
    NSSize size = [self.stringValue ?: @"" sizeWithAttributes:self.attributes];
    return NSMakeSize(ceil(size.width), ceil(size.height));
}

- (void)drawRect:(NSRect)dirty {
    NSSize size = self.intrinsicContentSize;
    [self.stringValue ?: @"" drawAtPoint:NSMakePoint(0, (self.bounds.size.height - size.height) / 2) withAttributes:self.attributes];
}

@end

@interface MenuBarView : NSView
@property Critter *critter;
@property MenuLabel *title, *time;
@property NSStackView *text, *team;
@property NSColor *pill;
@end

@implementation MenuBarView

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.critter = [Critter new];
    self.critter.scale = 0.7;
    self.critter.showsRing = YES;
    self.critter.clickThrough = YES;
    self.team = [NSStackView stackViewWithViews:@[]];
    self.team.spacing = -4;
    self.title = [MenuLabel new];
    self.title.font = systemFont(12, NSFontWeightSemibold);
    self.title.textColor = NSColor.labelColor;
    self.time = [MenuLabel new];
    self.time.font = numberFont(11, NSFontWeightMedium);
    self.time.textColor = NSColor.secondaryLabelColor;
    self.text = [NSStackView stackViewWithViews:@[self.title, self.time]];
    self.text.spacing = 5;
    self.text.edgeInsets = NSEdgeInsetsMake(0, 6, 0, 6);
    NSStackView *row = [NSStackView stackViewWithViews:@[self.critter, self.team, self.text]];
    row.spacing = 3;
    row.edgeInsets = NSEdgeInsetsMake(0, 1, 0, 4);
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor], [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]]];
    return self;
}

- (NSView *)hitTest:(NSPoint)point { return nil; }

- (void)drawRect:(NSRect)dirty {
    if (!self.pill || self.text.hidden) return;
    NSRect r = NSInsetRect([self convertRect:self.text.bounds fromView:self.text], 0, 2.5);
    [self.pill setFill];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:r.size.height / 2 yRadius:r.size.height / 2] fill];
}

/** Shows one tiny critter per session (up to six) in place of the single critter, reusing views by session. */
- (void)showTeam:(NSArray<NSDictionary *> *)members {
    while (self.team.arrangedSubviews.count > members.count) [self.team removeView:self.team.arrangedSubviews.lastObject];
    while (self.team.arrangedSubviews.count < members.count) {
        Critter *c = [Critter new];
        c.scale = 0.6;
        c.clickThrough = YES;
        [self.team addArrangedSubview:c];
    }
    [members enumerateObjectsUsingBlock:^(NSDictionary *m, NSUInteger i, BOOL *stop) {
        Critter *c = (Critter *)self.team.arrangedSubviews[i];
        c.hue = m[@"hue"];
        c.mood = [m[@"mood"] integerValue];
        c.prop = m[@"prop"];
    }];
    self.team.hidden = members.count == 0;
    self.critter.hidden = members.count > 0;
}

@end

/** A line of text that scrolls right to left on a loop, for Claude's last reply. */
@interface Marquee : NSView
@property (nonatomic) NSString *text;
@property NSTimeInterval t, startedAt;
@end

@implementation Marquee
- (NSSize)intrinsicContentSize { return NSMakeSize(NSViewNoIntrinsicMetric, 18); }
/**
 * Fades the text itself out at the ends with a transparency mask, so it dissolves into whatever is behind it (the
 * black bar or the music glow) instead of being covered by dark patches.
 */
- (void)fadeEndsScrolling:(BOOL)scrolling {
    self.wantsLayer = YES;
    CAGradientLayer *mask = (CAGradientLayer *)self.layer.mask;
    if (![mask isKindOfClass:CAGradientLayer.class]) {
        mask = [CAGradientLayer layer];
        mask.startPoint = CGPointMake(0, 0.5);
        mask.endPoint = CGPointMake(1, 0.5);
        mask.colors = @[(id)NSColor.clearColor.CGColor, (id)NSColor.blackColor.CGColor, (id)NSColor.blackColor.CGColor, (id)NSColor.clearColor.CGColor];
        self.layer.mask = mask;
    }
    CGFloat w = MAX(1, self.bounds.size.width), edge = scrolling ? 18 / w : 0;
    mask.locations = @[@0, @(edge), @(1 - edge), @1];
    mask.frame = self.bounds;
}

- (void)setText:(NSString *)text {
    if ([text isEqual:_text]) return;
    _text = text;
    self.startedAt = self.t;
}
- (void)drawRect:(NSRect)dirty {
    if (!self.text.length) return;
    NSDictionary *style = @{NSFontAttributeName: systemFont(12, NSFontWeightMedium), NSForegroundColorAttributeName: cream(0.85)};
    CGFloat width = [self.text sizeWithAttributes:style].width, gap = 60;
    CGFloat w = self.bounds.size.width, y = (self.bounds.size.height - 15) / 2;
    CGFloat travel = width + gap, offset = reduceMotion() ? 0 : fmod(MAX(0, self.t - self.startedAt - 1.2) * 34, travel);
    if (width <= w) offset = 0;
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(self.bounds);
    [self.text drawAtPoint:NSMakePoint(-offset, y) withAttributes:style];
    if (width > w) [self.text drawAtPoint:NSMakePoint(-offset + travel, y) withAttributes:style];
    [NSGraphicsContext restoreGraphicsState];
    [self fadeEndsScrolling:width > w];
}
@end

/** A small coral pill with a pixel icon and a short label, for the files chip and the meeting reminder. */
@interface Pill : NSView
@property NSString *icon;
@property NSTextField *text;
@property NSColor *tint;
@property (weak) id target;
@property SEL action;
@end

@implementation Pill
- (instancetype)initWithIcon:(NSString *)icon target:(id)target action:(SEL)action {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.icon = icon;
    self.target = target;
    self.action = action;
    self.tint = coral(1);
    self.allowedTouchTypes = NSTouchTypeMaskDirect;
    self.text = label(systemFont(11, NSFontWeightSemibold), cream(1));
    self.text.translatesAutoresizingMaskIntoConstraints = NO;
    [self.text setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self addSubview:self.text];
    [NSLayoutConstraint activateConstraints:@[
        [self.text.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:26],
        [self.text.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
        [self.text.centerYAnchor constraintEqualToAnchor:self.centerYAnchor], [self.heightAnchor constraintEqualToConstant:26]]];
    return self;
}
- (void)drawRect:(NSRect)dirty {
    [[self.tint colorWithAlphaComponent:0.22] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:7 yRadius:7] fill];
    NSArray<NSString *> *rows = pixelIcons()[self.icon];
    CGFloat u = 1.5, top = (self.bounds.size.height + rows.count * u) / 2;
    drawSprite(rows, @{@"X": cream(0.95)}, 10, top, u);
}
- (void)touchesEndedWithEvent:(NSEvent *)event { if (self.target) [NSApp sendAction:self.action to:self.target from:self]; }
- (void)mouseDown:(NSEvent *)event {}
- (void)mouseUp:(NSEvent *)event { if (self.target) [NSApp sendAction:self.action to:self.target from:self]; }
@end

/** One changed file in the files strip: its name and line counts. Tap to open it. */
@interface FileTile : NSView
@property NSString *path;
@property (copy) void (^onOpen)(NSString *path);
@end

@implementation FileTile
- (instancetype)initWithPath:(NSString *)path added:(NSInteger)added removed:(NSInteger)removed {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.path = path;
    self.allowedTouchTypes = NSTouchTypeMaskDirect;
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:path.lastPathComponent
        attributes:@{NSFontAttributeName: systemFont(11, NSFontWeightSemibold), NSForegroundColorAttributeName: cream(1)}];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"  +%ld", (long)added]
        attributes:@{NSFontAttributeName: numberFont(10, NSFontWeightBold), NSForegroundColorAttributeName: rgb(0x7EE787, 1)}]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@" −%ld", (long)removed]
        attributes:@{NSFontAttributeName: numberFont(10, NSFontWeightBold), NSForegroundColorAttributeName: rgb(0xFF7B72, 1)}]];
    NSTextField *field = [NSTextField labelWithAttributedString:text];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [field.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10], [field.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
        [field.centerYAnchor constraintEqualToAnchor:self.centerYAnchor], [self.heightAnchor constraintEqualToConstant:26]]];
    return self;
}
- (void)drawRect:(NSRect)dirty {
    [[NSColor colorWithWhite:1 alpha:0.1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:7 yRadius:7] fill];
}
- (void)touchesEndedWithEvent:(NSEvent *)event { if (self.onOpen) self.onOpen(self.path); }
- (void)mouseDown:(NSEvent *)event {}
- (void)mouseUp:(NSEvent *)event { if (self.onOpen) self.onOpen(self.path); }
@end

typedef struct { CGFloat x, w, h; } Obstacle;
enum { kMaxObstacles = 8 };

/**
 * A little runner for long waits: the critter dashes along, tap to jump the pixel bugs. It speeds up over time, keeps a
 * best score, and is closed by the app the moment Claude needs you or finishes.
 */
@interface RunnerGame : NSView
@property NSTimeInterval last;
@property CGFloat y, vy, speed, score, spawnIn;
@property BOOL over;
@property NSColor *hue;
@end

@implementation RunnerGame {
    Obstacle _obstacles[kMaxObstacles];
    int _count;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) { self.allowedTouchTypes = NSTouchTypeMaskDirect; [self restart]; }
    return self;
}

- (NSSize)intrinsicContentSize { return NSMakeSize(620, 30); }

- (void)restart {
    _count = 0;
    self.y = 0; self.vy = 0; self.speed = 130; self.score = 0; self.spawnIn = 0.8; self.over = NO; self.last = 0;
}

- (void)jump {
    if (self.over) { [self restart]; return; }
    if (self.y <= 0.01) self.vy = 150;
}

- (void)touchesBeganWithEvent:(NSEvent *)event { [self jump]; }
- (void)mouseDown:(NSEvent *)event { [self jump]; }

- (void)stepTo:(NSTimeInterval)now {
    CGFloat dt = self.last ? MIN(0.05, now - self.last) : 0;
    self.last = now;
    if (!self.over && dt > 0) {
        self.vy -= 520 * dt;
        self.y = MAX(0, self.y + self.vy * dt);
        if (self.y == 0) self.vy = MAX(0, self.vy);
        self.speed += 5 * dt;
        self.score += dt * 10;
        for (int i = 0; i < _count; i++) _obstacles[i].x -= self.speed * dt;
        while (_count && _obstacles[0].x + _obstacles[0].w < 0) {
            memmove(_obstacles, _obstacles + 1, sizeof(Obstacle) * --_count);
        }
        self.spawnIn -= dt;
        if (self.spawnIn <= 0 && _count < kMaxObstacles) {
            _obstacles[_count++] = (Obstacle){self.bounds.size.width + 10, 9, 6 + arc4random_uniform(3) * 1.5};
            self.spawnIn = 0.7 + arc4random_uniform(100) / 80.0 * (130 / self.speed);
        }
        NSRect me = NSMakeRect(28, 3 + self.y, 14, 10);
        for (int i = 0; i < _count; i++)
            if (NSIntersectsRect(NSInsetRect(me, 2, 1), NSMakeRect(_obstacles[i].x, 3, _obstacles[i].w, _obstacles[i].h))) {
                self.over = YES;
                NSInteger best = [NSUserDefaults.standardUserDefaults integerForKey:@"bestRun"];
                if ((NSInteger)self.score > best) [NSUserDefaults.standardUserDefaults setInteger:(NSInteger)self.score forKey:@"bestRun"];
            }
    }
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    [[NSColor colorWithWhite:0.5 alpha:0.35] setFill];
    for (CGFloat x = fmod(-self.score * 13, 8); x < b.size.width; x += 8) NSRectFill(NSMakeRect(x, 1, 4, 1));
    NSColor *body = self.hue ?: coral(1);
    NSArray<NSString *> *runner = fmod(self.score, 2) < 1 ? @[@"..oooo..", @".oooooo.", @"ooeooeoo", @"oooooooo", @".o....o."]
                                                          : @[@"..oooo..", @".oooooo.", @"ooeooeoo", @"oooooooo", @"..o..o.."];
    drawSprite(runner, @{@"o": body, @"e": rgb(0x2A1915, 1)}, 28, 3 + self.y + 10, 1.75);
    for (int i = 0; i < _count; i++) {
        Obstacle o = _obstacles[i];
        drawSprite(@[@"X.X.X", @".XXX.", @"XXXXX", @".X.X."], @{@"X": rgb(0x7EE787, 1)}, o.x, 3 + o.h, o.w / 5);
    }
    NSInteger best = [NSUserDefaults.standardUserDefaults integerForKey:@"bestRun"];
    NSString *hud = self.over ? [NSString stringWithFormat:@"%ld  ·  tap to run again  ·  best %ld", (long)self.score, (long)MAX(best, (NSInteger)self.score)]
                              : [NSString stringWithFormat:@"%ld   best %ld", (long)self.score, (long)best];
    NSDictionary *style = @{NSFontAttributeName: numberFont(11, NSFontWeightBold), NSForegroundColorAttributeName: cream(self.over ? 1 : 0.7)};
    NSSize size = [hud sizeWithAttributes:style];
    [hud drawAtPoint:NSMakePoint(b.size.width - size.width - 6, b.size.height - size.height - 2) withAttributes:style];
}

@end

/** The Touch Bar's full-width status row, wired to the app's actions; the app owns the state and pushes values in. */
@interface Panel : NSObject
@property PixelButton *playPause;
@property MusicChip *musicChip;
@property CoverArt *art;
@property Glow *glow;
@property NSStackView *volumeBox, *systemStrip, *brightnessGroup, *volumeGroup, *filesStrip, *filesList, *gameStrip;
@property Marquee *marquee;
@property Pill *filesPill, *meetingPill;
@property NSView *modelColumn;
@property PixelButton *gameButton;
@property RunnerGame *game;
@property PixelButton *mute;
@property PixelSeek *volume, *brightness;
@property NSStackView *mediaStrip;
@property NSTextField *song, *songTime;
@property PixelSeek *seek;
@property Critter *critter;
@property Confetti *confetti;
@property NSTextField *thread, *title, *subtitle, *modelCaption, *model, *context, *rollCaption, *rollValue;
@property Bar *bar;
@property NSStackView *info, *stats, *askControls;
@property HoldButton *allow;
@property NSView *root;
- (instancetype)initWithTarget:(id)target;
@end

@implementation Panel

- (void)onTap:(NSView *)view target:(id)target action:(SEL)action {
    NSClickGestureRecognizer *tap = [[NSClickGestureRecognizer alloc] initWithTarget:target action:action];
    tap.allowedTouchTypes = NSTouchTypeMaskDirect;
    [view addGestureRecognizer:tap];
}

- (instancetype)initWithTarget:(id)target {
    if (!(self = [super init])) return nil;
    const CGFloat k = 1;
    self.critter = [Critter new];
    self.confetti = [Confetti new];
    self.thread = label(systemFont(8, NSFontWeightSemibold), rgb(0xF6B094, 0.9));
    self.title = label(systemFont(14, NSFontWeightBold), NSColor.whiteColor);
    self.subtitle = label(numberFont(12, NSFontWeightMedium), dimText());
    self.subtitle.usesSingleLineMode = NO;
    self.subtitle.lineBreakMode = NSLineBreakByWordWrapping;
    self.subtitle.cell.truncatesLastVisibleLine = YES;
    self.modelCaption = label(systemFont(8 * k, NSFontWeightSemibold), dimText());
    self.model = label(systemFont(12 * k, NSFontWeightBold), rgb(0x87BFFF, 1));
    self.context = label(numberFont(12 * k, NSFontWeightBold), NSColor.whiteColor);
    self.rollCaption = label(systemFont(8 * k, NSFontWeightSemibold), dimText());
    self.rollValue = label(numberFont(12 * k, NSFontWeightBold), NSColor.whiteColor);
    [self.rollCaption.widthAnchor constraintEqualToConstant:68].active = YES;
    [self.rollValue.widthAnchor constraintEqualToConstant:68].active = YES;
    [self.thread.widthAnchor constraintLessThanOrEqualToConstant:200].active = YES;
    self.bar = [Bar new];

    [self onTap:self.thread target:target action:@selector(cycleSession)];
    [self onTap:self.critter target:target action:@selector(petCritter)];
    NSPanGestureRecognizer *feed = [[NSPanGestureRecognizer alloc] initWithTarget:target action:@selector(feedCritter:)];
    feed.allowedTouchTypes = NSTouchTypeMaskDirect;
    [self.critter addGestureRecognizer:feed];
    [self onTap:self.title target:target action:@selector(jumpToTerminal)];
    [self onTap:self.subtitle target:target action:@selector(subtitleTapped)];

    NSStackView *ctxRow = [NSStackView stackViewWithViews:@[self.bar, self.context]];
    ctxRow.spacing = 6;
    NSTextField *ctxCaption = label(systemFont(8 * k, NSFontWeightSemibold), dimText());
    ctxCaption.stringValue = @"CONTEXT";
    self.modelColumn = column(self.modelCaption, self.model);
    self.stats = [NSStackView stackViewWithViews:@[self.modelColumn, column(ctxCaption, ctxRow), column(self.rollCaption, self.rollValue)]];
    self.stats.spacing = 20;
    [self.stats setClippingResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSButton *deny = [NSButton buttonWithTitle:@"Deny" target:target action:@selector(denyAsk)];
    deny.bezelColor = rgb(0x8E2B2B, 1);
    NSButton *terminal = [NSButton buttonWithTitle:@"Terminal" target:target action:@selector(skipAsk)];
    self.allow = [HoldButton new];
    self.allow.title = @"Hold to allow";
    __weak id weakTarget = target;
    self.allow.onHold = ^{ [weakTarget performSelector:@selector(allowAsk)]; };
    self.askControls = [NSStackView stackViewWithViews:@[deny, self.allow, terminal]];
    self.askControls.spacing = 8;
    self.askControls.hidden = YES;

    [self buildMediaWithTarget:target];
    [self buildVolumeWithTarget:target];
    [self buildExtrasWithTarget:target];

    NSPanGestureRecognizer *swipe = [[NSPanGestureRecognizer alloc] initWithTarget:target action:@selector(swiped:)];
    swipe.allowedTouchTypes = NSTouchTypeMaskDirect;
    [self.title setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.subtitle setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 1 forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSView *content = [self rowLayout];
    [self.info addGestureRecognizer:swipe];
    self.root = [NSView new];
    self.glow = [Glow new];
    self.glow.strength = 0.85;
    self.glow.fadesToBlack = YES;
    self.glow.alphaValue = 0;
    for (NSView *v in @[self.glow, content, self.confetti]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.root addSubview:v];
        [NSLayoutConstraint activateConstraints:@[
            [v.leadingAnchor constraintEqualToAnchor:self.root.leadingAnchor], [v.trailingAnchor constraintEqualToAnchor:self.root.trailingAnchor],
            [v.topAnchor constraintEqualToAnchor:self.root.topAnchor], [v.bottomAnchor constraintEqualToAnchor:self.root.bottomAnchor]]];
    }
    return self;
}


/**
 * Music controls: a ♪ button that opens a strip with the song, previous / play-pause / next, and a seek slider with
 * elapsed and total time. On the Touch Bar the strip replaces the stats while open; in the card it is always shown.
 */
- (void)buildMediaWithTarget:(id)target {
    self.musicChip = [MusicChip new];
    self.musicChip.hidden = YES;
    [self onTap:self.musicChip target:target action:@selector(toggleMedia)];

    self.art = [CoverArt new];
    self.art.side = 20;
    self.song = label(systemFont(11, NSFontWeightSemibold), NSColor.whiteColor);
    self.song.usesSingleLineMode = YES;
    self.song.maximumNumberOfLines = 1;
    self.song.cell.truncatesLastVisibleLine = YES;
    [self.song.widthAnchor constraintLessThanOrEqualToConstant:190].active = YES;
    [self.song.widthAnchor constraintGreaterThanOrEqualToConstant:110].active = YES;
    NSStackView *nowPlaying = [NSStackView stackViewWithViews:@[self.art, self.song]];
    nowPlaying.spacing = 7;

    NSStackView *controls = transportControls(target, 42, &_playPause);
    self.seek = [PixelSeek new];
    __weak id weakTarget = target;
    self.seek.onSeek = ^(CGFloat fraction) { [weakTarget performSelector:@selector(seekToFraction:) withObject:@(fraction)]; };
    self.songTime = label(numberFont(10, NSFontWeightMedium), cream(0.6));
    [self.songTime setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *timeline = [NSStackView stackViewWithViews:@[self.seek, self.songTime]];
    timeline.spacing = 8;

    PixelButton *close = [PixelButton icon:@"close" width:30 target:target action:@selector(toggleMedia)];
    close.ink = cream(0.45);
    self.mediaStrip = [NSStackView stackViewWithViews:@[nowPlaying, controls, timeline, close]];
    self.mediaStrip.spacing = 10;
    self.mediaStrip.edgeInsets = NSEdgeInsetsMake(0, 8, 0, 4);
    self.mediaStrip.hidden = YES;
}

/**
 * Full-width mode's stand-in for the Control Strip it hides: ☀︎ opens a brightness slider, 🔊 a volume slider with mute,
 * and ⌄ tucks the bar away so the current app's own Touch Bar comes back.
 */
- (void)buildVolumeWithTarget:(id)target {
    PixelButton *tuck = [PixelButton icon:@"down" width:32 target:target action:@selector(toggleBar)];
    tuck.ink = cream(0.5);
    self.volumeBox = [NSStackView stackViewWithViews:@[[PixelButton icon:@"sun" width:34 target:target action:@selector(toggleBrightness)],
                                                      [PixelButton icon:@"speaker" width:34 target:target action:@selector(toggleVolume)], tuck]];
    self.volumeBox.spacing = 2;
    self.volumeBox.hidden = YES;

    __weak id weakTarget = target;
    PixelButton *sun = [PixelButton icon:@"sun" width:30 target:nil action:NULL];
    self.brightness = [PixelSeek new];
    [self.brightness.widthAnchor constraintEqualToConstant:300].active = YES;
    self.brightness.onSeek = ^(CGFloat fraction) { [weakTarget performSelector:@selector(setBrightnessFraction:) withObject:@(fraction)]; };
    self.mute = [PixelButton icon:@"speaker" width:34 target:target action:@selector(toggleMute)];
    self.volume = [PixelSeek new];
    [self.volume.widthAnchor constraintEqualToConstant:300].active = YES;
    self.volume.onSeek = ^(CGFloat fraction) { [weakTarget performSelector:@selector(setVolumeFraction:) withObject:@(fraction)]; };
    PixelButton *close = [PixelButton icon:@"close" width:30 target:target action:@selector(closeSystemControls)];
    close.ink = cream(0.45);
    self.brightnessGroup = [NSStackView stackViewWithViews:@[sun, self.brightness]];
    self.volumeGroup = [NSStackView stackViewWithViews:@[self.mute, self.volume]];
    self.brightnessGroup.spacing = self.volumeGroup.spacing = 8;
    self.systemStrip = [NSStackView stackViewWithViews:@[self.brightnessGroup, self.volumeGroup, close]];
    self.systemStrip.spacing = 12;
    self.systemStrip.hidden = YES;
}

/** Claude's last reply, the files and meeting pills, the files strip, and the waiting-room game. */
- (void)buildExtrasWithTarget:(id)target {
    self.marquee = [Marquee new];
    [self.marquee.widthAnchor constraintLessThanOrEqualToConstant:300].active = YES;
    [self.marquee.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
    [self.marquee setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 2 forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.marquee.hidden = YES;
    self.filesPill = [[Pill alloc] initWithIcon:@"doc" target:target action:@selector(toggleFiles)];
    self.filesPill.hidden = YES;
    self.meetingPill = [[Pill alloc] initWithIcon:@"clock" target:nil action:NULL];
    self.meetingPill.tint = rgb(0x5AA9F0, 1);
    self.meetingPill.hidden = YES;
    self.gameButton = [PixelButton icon:@"gamepad" width:36 target:target action:@selector(toggleGame)];
    self.gameButton.hidden = YES;

    self.filesList = [NSStackView stackViewWithViews:@[]];
    self.filesList.spacing = 6;
    NSScrollView *scroll = [NSScrollView new];
    scroll.documentView = self.filesList;
    scroll.drawsBackground = NO;
    scroll.hasHorizontalScroller = NO;
    [scroll.widthAnchor constraintEqualToConstant:560].active = YES;
    [scroll.heightAnchor constraintEqualToConstant:30].active = YES;
    PixelButton *closeFiles = [PixelButton icon:@"close" width:30 target:target action:@selector(toggleFiles)];
    closeFiles.ink = cream(0.45);
    self.filesStrip = [NSStackView stackViewWithViews:@[scroll, closeFiles]];
    self.filesStrip.spacing = 8;
    self.filesStrip.hidden = YES;

    self.game = [RunnerGame new];
    PixelButton *closeGame = [PixelButton icon:@"close" width:30 target:target action:@selector(toggleGame)];
    closeGame.ink = cream(0.45);
    self.gameStrip = [NSStackView stackViewWithViews:@[self.game, closeGame]];
    self.gameStrip.spacing = 8;
    self.gameStrip.hidden = YES;
}

/** The Touch Bar: critter, status, then stats or the controls that replace them, in one 30-point row. */
- (NSView *)rowLayout {
    self.info = [NSStackView stackViewWithViews:@[column(self.thread, self.title), self.subtitle, self.marquee]];
    self.info.spacing = 12;
    NSStackView *row = [NSStackView stackViewWithViews:@[self.critter, self.info, [NSView new], self.meetingPill, self.filesPill, self.gameButton,
                                                        self.stats, self.musicChip, self.mediaStrip, self.systemStrip, self.filesStrip,
                                                        self.gameStrip, self.askControls, self.volumeBox]];
    row.spacing = 12;
    [row setCustomSpacing:18 afterView:self.info];
    [row setCustomSpacing:4 afterView:self.stats];
    [row setCustomSpacing:16 afterView:self.musicChip];
    [row setCustomSpacing:16 afterView:self.mediaStrip];
    [row setCustomSpacing:16 afterView:self.askControls];
    return row;
}

- (CGFloat)subtitleWidth:(BOOL)expanded { return expanded ? 720 : 250; }

@end


/** One account usage limit in the popover footer: "5H", a thin bar coloured by how full it is, the percentage, and when it resets. */
@interface LimitMeter : NSView
@property NSTextField *caption, *percent, *resets;
@property Bar *bar;
@end

@implementation LimitMeter

- (instancetype)initWithCaption:(NSString *)caption {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.caption = label(systemFont(9, NSFontWeightBold), dimText());
    self.caption.stringValue = caption;
    self.percent = label(numberFont(12, NSFontWeightBold), NSColor.whiteColor);
    self.resets = label(numberFont(10, NSFontWeightRegular), [NSColor colorWithWhite:1 alpha:0.45]);
    self.bar = [Bar new];
    [self.bar.widthAnchor constraintEqualToConstant:54].active = YES;
    NSStackView *row = [NSStackView stackViewWithViews:@[self.caption, self.bar, self.percent, self.resets]];
    row.spacing = 7;
    [row setCustomSpacing:10 afterView:self.percent];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [row.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor],
        [row.topAnchor constraintEqualToAnchor:self.topAnchor], [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]]];
    return self;
}

/** Shows a limit from the statusline's rate_limits entry; hides itself when the statusline doesn't report it. */
- (void)showLimit:(NSDictionary *)limit {
    NSNumber *used = limit[@"used_percentage"];
    self.hidden = !used;
    if (!used) return;
    self.bar.fraction = used.doubleValue / 100;
    self.bar.color = self.percent.textColor = ramp(used.doubleValue);
    self.bar.needsDisplay = YES;
    self.percent.stringValue = [NSString stringWithFormat:@"%@%%", used];
    double resets = [limit[@"resets_at"] doubleValue], left = resets - NSDate.date.timeIntervalSince1970;
    self.resets.stringValue = left <= 0 ? @"" : left < 86400 ? [@"in " stringByAppendingString:countdown(resets)]
                                                             : [NSString stringWithFormat:@"in %.0fd %.0fh", floor(left / 86400), fmod(floor(left / 3600), 24)];
}

@end

/** A pixel-style switch with its label: a blocky track that turns coral and slides its knob across when on. */
@interface PixelToggle : NSView
@property (nonatomic) BOOL on;
@property NSTextField *title;
@property (weak) id target;
@property SEL action;
@end

@implementation PixelToggle

- (instancetype)initWithTitle:(NSString *)title on:(BOOL)on target:(id)target action:(SEL)action {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    _on = on;
    self.target = target;
    self.action = action;
    self.title = label(systemFont(11, NSFontWeightMedium), popDim());
    self.title.stringValue = title;
    self.title.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.title];
    [NSLayoutConstraint activateConstraints:@[
        [self.title.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:34],
        [self.title.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor],
        [self.title.centerYAnchor constraintEqualToAnchor:self.centerYAnchor], [self.heightAnchor constraintEqualToConstant:18]]];
    return self;
}

- (void)setOn:(BOOL)on { _on = on; self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty {
    const CGFloat u = 2;
    NSRect track = NSMakeRect(0, (self.bounds.size.height - 12) / 2, 26, 12);
    [(self.on ? coral(1) : popPlate(0.18)) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:3 yRadius:3] fill];
    CGFloat knobX = self.on ? NSMaxX(track) - 10 : NSMinX(track) + 2;
    [(self.on ? NSColor.whiteColor : popInk()) setFill];
    NSRectFill(NSMakeRect(knobX, NSMinY(track) + 2, 4 * u, 4 * u));
}

- (void)mouseDown:(NSEvent *)event {}
- (void)mouseUp:(NSEvent *)event {
    self.on = !self.on;
    if (self.target && self.action) [NSApp sendAction:self.action to:self.target from:self];
}

@end

@interface App : NSObject <NSApplicationDelegate, NSTouchBarDelegate>
@property Critter *stripCritter;
@property Panel *bar;
@property NSStackView *list, *rowsStack, *meters;
@property NSTextField *footnote;
@property LimitMeter *fiveHour, *sevenDay;
@property MenuBarView *menuView;
@property StageView *stage;
@property MusicCard *musicCard;
@property (nonatomic) NSImage *artwork;
@property NSArray<NSColor *> *palette;
@property NSString *artworkFor;
@property NSMutableDictionary<NSString *, SessionRow *> *rows;
@property NSTouchBar *modal;
@property NSStatusItem *statusItem;
@property NSPopover *popover;
@property NSArray<NSArray *> *rollItems;
@property NSUInteger rollIndex;
@property NSDate *turnStart, *expandedUntil;
@property NSString *activityText, *shownSid, *manualSid, *expandedLine;
@property NSArray<NSDictionary *> *sessions;
@property NSDictionary *chosen, *chosenStats, *ask;
@property double shownTokens, targetTokens, windowTokens, shownCost, targetCost;
@property CGFloat swipeDirection;
@property NSMutableSet<NSString *> *handledEvents;
@property Mood mood;
@property BOOL pinned, hasTouchBar;
@property NSDictionary *nowPlaying, *player;
@property BOOL mediaOpen;
@property NSString *systemOpen;
@property BOOL filesOpen, gameOpen;
@property NSMutableDictionary<NSString *, id> *replies;
@property NSArray<NSDictionary *> *files;
@property NSDictionary *meeting;
@property id eventStore;
@property NSHashTable<NSView *> *closing;
@property NSTimeInterval systemTouchedAt;
@property NSTimeInterval mediaTouchedAt, playerPolledAt;
@property NSUInteger frameCount;
@end

/**
 * Menu bar critters redraw on every third 30 fps frame. Each menu bar redraw makes AppKit re-render
 * the status item on the CPU once per display, which cost most of the app's CPU at 30 fps.
 */
static const NSUInteger kMenuBarFrameStride = 3;

@implementation App

- (NSArray<Panel *> *)panels { return @[self.bar]; }

- (NSArray<Critter *> *)critters {
    NSMutableArray *all = [NSMutableArray arrayWithObjects:self.stripCritter, self.bar.critter, nil];
    if (self.menuView) [all addObject:self.menuView.critter];
    return all;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    self.handledEvents = [NSMutableSet new];
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"keepAwake": @YES}];
    [self listenForMusic];
    [self watchCalendar];
    self.bar = [[Panel alloc] initWithTarget:self];
    if (hasTouchBarHardware()) [self setUpTouchBar];
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"hideMenuBar"]) [self setUpMenuBar];
    [NSTimer scheduledTimerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *t) { [self frame]; }];
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { [self refresh]; }];
    [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *t) { [self rollStats]; }];
    [self refresh];
}

/** The critter in the Control Strip, and the full-width bar it opens. Skipped quietly on Macs without the private API. */
- (void)setUpTouchBar {
    self.stripCritter = [Critter new];
    self.stripCritter.showsRing = YES;
    NSButton *tap = [NSButton buttonWithTitle:@"" target:self action:@selector(toggleBar)];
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

    self.modal = [NSTouchBar new];
    self.modal.delegate = self;
    self.modal.defaultItemIdentifiers = @[@"full"];
    void *dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY);
    void (*setPresence)(NSString *, BOOL) = dfr ? dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") : NULL;
    if (!setPresence || ![NSTouchBarItem respondsToSelector:@selector(addSystemTrayItem:)]) return;
    NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:kItemID];
    item.view = stripView;
    [NSTouchBarItem addSystemTrayItem:item];
    setPresence(kItemID, YES);
    self.hasTouchBar = YES;

    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"pinBar": @YES, @"fullWidth": @NO}];
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"pinBar"]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self pin]; });
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    for (NSNotificationName name in @[NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification])
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (self.pinned) [self pin];
        }];
}

/** The menu bar item and its popover: the pixel stage, every session as an inbox row, music, and usage limits. */
- (void)setUpMenuBar {
    self.rows = [NSMutableDictionary new];
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = self.statusItem.button;
    button.target = self;
    button.action = @selector(togglePopover);
    self.menuView = [MenuBarView new];
    self.menuView.translatesAutoresizingMaskIntoConstraints = NO;
    [button addSubview:self.menuView];
    [NSLayoutConstraint activateConstraints:@[
        [self.menuView.leadingAnchor constraintEqualToAnchor:button.leadingAnchor],
        [self.menuView.centerYAnchor constraintEqualToAnchor:button.centerYAnchor],
        [self.menuView.heightAnchor constraintEqualToConstant:22]]];

    self.stage = [StageView new];
    self.rowsStack = [NSStackView stackViewWithViews:@[]];
    self.rowsStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.rowsStack.spacing = 2;
    self.musicCard = [[MusicCard alloc] initWithTarget:self];
    self.fiveHour = [[LimitMeter alloc] initWithCaption:@"5H"];
    self.sevenDay = [[LimitMeter alloc] initWithCaption:@"7D"];
    self.meters = [NSStackView stackViewWithViews:@[self.fiveHour, self.sevenDay]];
    self.meters.distribution = NSStackViewDistributionFillEqually;
    self.meters.spacing = 16;
    self.footnote = label(systemFont(11, NSFontWeightRegular), popDim());
    NSBox *rule = [NSBox new];
    rule.boxType = NSBoxSeparator;
    PixelToggle *fullWidth = [[PixelToggle alloc] initWithTitle:@"Full-width Touch Bar"
                                                             on:[NSUserDefaults.standardUserDefaults boolForKey:@"fullWidth"]
                                                         target:self action:@selector(toggleFullWidth:)];
    fullWidth.hidden = !self.hasTouchBar;
    self.list = [NSStackView stackViewWithViews:@[self.stage, self.rowsStack, self.musicCard, rule, self.meters, self.footnote, fullWidth]];
    self.list.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.list.alignment = NSLayoutAttributeLeading;
    self.list.spacing = 10;
    [self.list setCustomSpacing:14 afterView:self.stage];
    self.list.edgeInsets = NSEdgeInsetsMake(12, 12, 14, 12);
    [self.list.widthAnchor constraintEqualToConstant:420].active = YES;
    for (NSView *v in @[self.stage, self.rowsStack, self.musicCard, rule, self.meters])
        [v.widthAnchor constraintEqualToAnchor:self.list.widthAnchor constant:-24].active = YES;

    NSViewController *controller = [NSViewController new];
    controller.view = self.list;
    self.popover = [NSPopover new];
    self.popover.contentViewController = controller;
    self.popover.behavior = NSPopoverBehaviorTransient;
}

- (void)togglePopover {
    if (self.popover.shown) { [self.popover performClose:nil]; return; }
    [NSApp activateIgnoringOtherApps:YES];
    self.popover.appearance = NSApp.effectiveAppearance;
    [self refresh];
    [self.popover showRelativeToRect:self.statusItem.button.bounds ofView:self.statusItem.button preferredEdge:NSRectEdgeMinY];
}

/** Sizes the popover to its content, which grows and shrinks as sessions and permission buttons come and go. */
- (void)fitPopover {
    [self.list layoutSubtreeIfNeeded];
    NSSize size = self.list.fittingSize;
    if (!NSEqualSizes(size, self.popover.contentSize)) self.popover.contentSize = size;
}

/** Waiting sessions first, then working, just finished, and idle. */
static NSInteger urgency(NSDictionary *s) {
    switch ([describeSession(s, @"")[@"mood"] integerValue]) {
        case MoodNeedsYou: return 0;
        case MoodThinking: return 1;
        case MoodDone: return 2;
        default: return 3;
    }
}

/**
 * While any session is working, waiting on you, or just finished, tells macOS the user is active every 20 seconds so
 * the Touch Bar stays lit. This also keeps the main display awake; idle sessions let everything sleep as usual.
 * `defaults write claude-critter keepAwake -bool NO` turns it off.
 */
- (void)keepAwakeWhileBusy {
    static NSTimeInterval lastNudge;
    BOOL busy = NO;
    for (NSDictionary *s in self.sessions) busy = busy || urgency(s) < 3;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!self.hasTouchBar || !busy || now - lastNudge < 20 || ![NSUserDefaults.standardUserDefaults boolForKey:@"keepAwake"]) return;
    lastNudge = now;
    IOPMAssertionID assertion;
    IOPMAssertionDeclareUserActivity(CFSTR("Claude Code is working"), kIOPMUserActiveLocal, &assertion);
}

/** Sessions in a stable order, so critters on the stage and in the menu bar don't shuffle as they take turns. */
- (NSArray<NSDictionary *> *)stableSessions {
    return [self.sessions sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"sid"] compare:b[@"sid"]]; }];
}

- (NSString *)nameOf:(NSDictionary *)s stats:(NSDictionary *)j {
    return j[@"session_name"] ?: [s[@"cwd"] lastPathComponent] ?: @"Claude";
}

/** Updates what the menu bar shows, and the popover when it is open. */
- (void)refreshMenu {
    if (!self.statusItem) return;
    NSUInteger waiting = 0, working = 0;
    for (NSDictionary *s in self.sessions) {
        NSInteger u = urgency(s);
        waiting += u == 0;
        working += u == 1;
    }
    MenuBarView *m = self.menuView;
    NSArray<NSDictionary *> *stable = [self stableSessions];
    NSMutableArray *team = [NSMutableArray new];
    if (stable.count > 1)
        for (NSDictionary *s in [stable subarrayWithRange:NSMakeRange(0, MIN(stable.count, 6))]) {
            NSDictionary *d = describeSession(s, @"");
            [team addObject:@{@"hue": sessionHue(s[@"sid"]), @"mood": d[@"mood"], @"prop": d[@"prop"] ?: NSNull.null}];
        }
    [m showTeam:team];
    for (Critter *c in m.team.arrangedSubviews) if ((id)c.prop == NSNull.null) c.prop = nil;

    NSString *title = @"", *time = @"";
    NSColor *pill = nil, *ink = NSColor.labelColor;
    if (waiting) {
        title = waiting > 1 ? [NSString stringWithFormat:@"%lu need you", waiting] : @"Needs you";
        pill = rgb(0xE5484D, 1);
        ink = NSColor.whiteColor;
    } else if (!team.count && self.mood == MoodThinking) {
        title = self.bar.title.stringValue;
        if (self.turnStart) time = clockTime(-self.turnStart.timeIntervalSinceNow);
    } else if (!team.count && self.mood == MoodDone) {
        title = @"Done!";
        pill = rgb(0xFFD75F, 0.28);
    } else if (!team.count && self.nowPlaying) {
        NSString *song = self.nowPlaying[@"title"];
        title = [@"♪ " stringByAppendingString:song.length > 24 ? [[song substringToIndex:23] stringByAppendingString:@"…"] : song];
        ink = NSColor.secondaryLabelColor;
    }
    if (![m.title.stringValue isEqualToString:title] && title.length) slideIn(m.text, 0, -6);
    m.title.stringValue = title;
    m.title.textColor = ink;
    m.time.stringValue = time;
    m.time.hidden = !time.length;
    m.text.hidden = !title.length;
    m.pill = pill;
    m.needsDisplay = YES;
    [m layoutSubtreeIfNeeded];
    CGFloat width = ceil(m.fittingSize.width);
    if (fabs(self.statusItem.length - width) > 0.5) self.statusItem.length = width;
    if (!self.popover.shown) return;

    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    if (waiting) [parts addObject:[NSString stringWithFormat:@"%lu waiting", waiting]];
    if (working) [parts addObject:[NSString stringWithFormat:@"%lu working", working]];
    if (!parts.count) [parts addObject:[NSString stringWithFormat:@"%lu open", self.sessions.count]];
    NSInteger streak = [self streak];
    if (streak > 1) [parts addObject:[NSString stringWithFormat:@"%ld-day streak", (long)streak]];
    if ([self meetingLine]) [parts addObject:[self meetingLine]];
    self.stage.caption.stringValue = [parts componentsJoinedByString:@" · "];
    [self showStage:stable];

    NSArray<NSDictionary *> *ordered = [self.sessions sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ua = urgency(a), ub = urgency(b);
        return ua != ub ? (ua < ub ? NSOrderedAscending : NSOrderedDescending) : [b[@"t"] compare:a[@"t"]];
    }];
    NSMutableArray<NSView *> *views = [NSMutableArray new];
    NSDictionary *anyStats = nil;
    for (NSDictionary *s in ordered) {
        SessionRow *row = self.rows[s[@"sid"]];
        if (!row) {
            row = [[SessionRow alloc] initWithSid:s[@"sid"] target:self];
            __weak App *weakSelf = self;
            NSString *sid = s[@"sid"];
            row.onClick = ^{ [weakSelf jumpToSid:sid]; };
            self.rows[s[@"sid"]] = row;
        }
        NSDictionary *stats = [self statsFor:s[@"sid"]];
        if (!anyStats && stats[@"rate_limits"]) anyStats = stats;
        [row showSession:s stats:stats];
        row.critter.hat = self.stripCritter.hat;
        [views addObject:row];
    }
    for (NSString *sid in self.rows.allKeys)
        if (![[ordered valueForKey:@"sid"] containsObject:sid]) [self.rows removeObjectForKey:sid];
    [self.rowsStack setViews:views inGravity:NSStackViewGravityTop];
    for (NSView *v in views) [v.widthAnchor constraintEqualToAnchor:self.rowsStack.widthAnchor].active = YES;
    [self.fiveHour showLimit:[anyStats valueForKeyPath:@"rate_limits.five_hour"]];
    [self.sevenDay showLimit:[anyStats valueForKeyPath:@"rate_limits.seven_day"]];
    BOOL hasLimits = !self.fiveHour.hidden || !self.sevenDay.hidden;
    self.meters.hidden = !hasLimits;
    self.footnote.stringValue = !self.sessions.count ? @"No Claude sessions yet. Start one in a terminal and it appears here."
                                                     : @"Usage limits appear after the next reply.";
    self.footnote.hidden = hasLimits && self.sessions.count;
    [self fitPopover];
}

- (NSDictionary *)statsFor:(NSString *)sid {
    return [sid isEqual:self.chosen[@"sid"]] ? self.chosenStats : readJSON([sessionDir() stringByAppendingFormat:@"/%@.status.json", sid]);
}

/** Puts every session on the stage; the one waiting on you steps forward with its question in a bubble. */
- (void)showStage:(NSArray<NSDictionary *> *)stable {
    StageView *stage = self.stage;
    NSArray<NSDictionary *> *shown = [stable subarrayWithRange:NSMakeRange(0, MIN(stable.count, 7))];
    NSString *front = nil;
    for (NSDictionary *s in shown) if (urgency(s) == 0) { front = s[@"sid"]; break; }
    for (NSDictionary *s in shown) {
        Actor *a = stage.actors[s[@"sid"]];
        if (!a) {
            a = [Actor new];
            a.critter.hue = sessionHue(s[@"sid"]);
            __weak App *weakSelf = self;
            NSString *sid = s[@"sid"];
            a.onClick = ^{ [weakSelf jumpToSid:sid]; };
            stage.actors[s[@"sid"]] = a;
            [stage addSubview:a];
        }
        NSDictionary *d = describeSession(s, @"");
        a.critter.mood = [d[@"mood"] integerValue];
        a.critter.prop = d[@"prop"];
        a.critter.hat = self.stripCritter.hat;
        a.critter.grooving = self.nowPlaying != nil;
        double idle = NSDate.date.timeIntervalSince1970 - [s[@"t"] doubleValue];
        a.critter.sleepy = a.critter.mood == MoodReady && idle > 600;
        NSString *name = [[self nameOf:s stats:[self statsFor:s[@"sid"]]] lowercaseString];
        a.name.stringValue = name.length > 14 ? [[name substringToIndex:13] stringByAppendingString:@"…"] : name;
        NSDictionary *ask = s[@"ask"];
        NSString *question = [ask[@"summary"] length] ? ask[@"summary"] : @"";
        a.bubble.stringValue = question.length > 18 ? [[question substringToIndex:17] stringByAppendingString:@"…?"] :
                               question.length ? [question stringByAppendingString:@"?"] : @"?";
        a.bubble.hidden = ![s[@"sid"] isEqual:front];
    }
    NSArray *keep = [shown valueForKey:@"sid"];
    for (NSString *sid in stage.actors.allKeys)
        if (![keep containsObject:sid]) { [stage.actors[sid] removeFromSuperview]; [stage.actors removeObjectForKey:sid]; }
    stage.order = keep;
    stage.front = front;
    stage.needsLayout = YES;
}

- (NSDictionary *)sessionWithSid:(NSString *)sid {
    for (NSDictionary *s in self.sessions) if ([s[@"sid"] isEqual:sid]) return s;
    return nil;
}

- (void)jumpToSid:(NSString *)sid {
    NSDictionary *s = [self sessionWithSid:sid];
    if (!s) return;
    [self.popover performClose:nil];
    [self jumpToSession:s stats:[self statsFor:sid]];
}

- (void)denyFromRow:(NSButton *)sender { [self answer:@"deny" forSession:[self sessionWithSid:sender.identifier]]; }
- (void)allowFromRow:(NSString *)sid { [self answer:@"allow" forSession:[self sessionWithSid:sid]]; }
- (void)skipFromRow:(NSButton *)sender {
    [self answer:@"skip" forSession:[self sessionWithSid:sender.identifier]];
    [self jumpToSid:sender.identifier];
}

- (NSTouchBarItem *)touchBar:(NSTouchBar *)bar makeItemForIdentifier:(NSTouchBarItemIdentifier)identifier {
    NSCustomTouchBarItem *full = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
    full.view = self.bar.root;
    return full;
}

- (void)frame {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL isMenuBarFrame = self.frameCount++ % kMenuBarFrameStride == 0;
    for (Critter *c in self.critters) {
        if (c == self.menuView.critter && !isMenuBarFrame) continue;
        c.t = now;
        c.needsDisplay = YES;
    }
    for (Panel *p in self.panels) {
        [p.confetti stepTo:now];
        [p.allow stepTo:now];
    }
    Panel *bar = self.bar;
    if (!bar.gameStrip.hidden) [bar.game stepTo:now];
    if (!bar.marquee.hidden) {
        bar.marquee.t = now;
        bar.marquee.needsDisplay = YES;
    }
    if (self.bar.glow.alphaValue > 0) {
        self.bar.glow.t = now;
        self.bar.glow.needsDisplay = YES;
    }
    if (self.popover.shown && !self.musicCard.hidden) {
        self.musicCard.glow.t = now;
        self.musicCard.glow.needsDisplay = YES;
    }
    if (self.menuView && isMenuBarFrame) {
        for (Critter *c in self.menuView.team.arrangedSubviews) {
            c.t = now;
            c.needsDisplay = YES;
        }
    }
    if (self.popover.shown) {
        NSMutableArray<Critter *> *popCritters = [NSMutableArray new];
        for (SessionRow *row in self.rows.allValues) [popCritters addObject:row.critter];
        for (Actor *a in self.stage.actors.allValues) [popCritters addObject:a.critter];
        for (Critter *c in popCritters) {
            c.t = now;
            c.needsDisplay = YES;
        }
        for (SessionRow *row in self.rows.allValues) [row.allow stepTo:now];
    }
    [self rollNumbers];
}

/** Eases the shown token count and cost toward their latest values, so they count up instead of jumping. */
- (void)rollNumbers {
    if (fabs(self.targetTokens - self.shownTokens) < 1 && fabs(self.targetCost - self.shownCost) < 0.005) return;
    self.shownTokens += (self.targetTokens - self.shownTokens) * 0.15;
    self.shownCost += (self.targetCost - self.shownCost) * 0.15;
    if (fabs(self.targetTokens - self.shownTokens) < 1) self.shownTokens = self.targetTokens;
    if (fabs(self.targetCost - self.shownCost) < 0.005) self.shownCost = self.targetCost;
    [self showContext];
    [self showRollItem];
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
        NSDictionary *ask = readJSON([sessionDir() stringByAppendingFormat:@"/%@.ask.json", s[@"sid"]]);
        BOOL answered = [self.handledEvents containsObject:[@"answered:" stringByAppendingString:ask[@"id"] ?: @""]];
        BOOL movedOn = ![s[@"e"] isEqual:@"Notification"] && [s[@"t"] doubleValue] > [ask[@"t"] doubleValue];
        if (ask[@"id"] && !answered && !movedOn && now - [ask[@"t"] doubleValue] < 45) s[@"ask"] = ask;
        [live addObject:s];
    }
    [live sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"t"] compare:a[@"t"]]; }];
    self.sessions = live;
    NSUInteger manual = [live indexOfObjectPassingTest:^BOOL(NSDictionary *s, NSUInteger i, BOOL *stop) { return [s[@"sid"] isEqual:self.manualSid]; }];
    if (manual == NSNotFound) self.manualSid = nil;
    NSUInteger waiting = [live indexOfObjectPassingTest:^BOOL(NSDictionary *s, NSUInteger i, BOOL *stop) { return s[@"ask"] || [s[@"e"] isEqual:@"Notification"]; }];
    NSUInteger pick = waiting != NSNotFound ? waiting : manual != NSNotFound ? manual : 0;
    NSDictionary *chosen = live.count ? live[pick] : @{};
    NSDictionary *stats = chosen[@"sid"] ? readJSON([sessionDir() stringByAppendingFormat:@"/%@.status.json", chosen[@"sid"]]) : @{};
    self.chosen = chosen;
    self.chosenStats = stats;

    NSColor *hue = sessionHue(chosen[@"sid"] ?: @"");
    for (Critter *c in self.critters) c.hue = hue;
    NSString *name = stats[@"session_name"] ?: [chosen[@"cwd"] lastPathComponent] ?: @"Claude";
    name = name.uppercaseString;
    if (self.manualSid && live.count > 1) name = [name stringByAppendingFormat:@"  %lu/%lu", pick + 1, live.count];
    else if (live.count > 1) name = [name stringByAppendingFormat:@"  +%lu", live.count - 1];
    for (Panel *p in self.panels) {
        p.thread.textColor = [hue blendedColorWithFraction:0.45 ofColor:NSColor.whiteColor];
        p.thread.stringValue = name;
    }

    id turn = chosen[@"turn"];
    self.turnStart = [turn isKindOfClass:NSNumber.class] ? [NSDate dateWithTimeIntervalSince1970:[turn doubleValue]] : nil;
    BOOL sessionChanged = ![chosen[@"sid"] isEqual:self.shownSid];
    self.shownSid = chosen[@"sid"];
    if (sessionChanged && self.swipeDirection) {
        for (Panel *p in self.panels) for (NSView *v in @[p.info, p.stats]) slideIn(v, self.swipeDirection * 28, 0);
        self.swipeDirection = 0;
    }
    NSArray *changed = chosen[@"sid"] ? readJSONArray([sessionDir() stringByAppendingFormat:@"/%@.files.json", chosen[@"sid"]]) : nil;
    self.files = changed ?: @[];
    if (!self.files.count) self.filesOpen = NO;
    [self showState:chosen sessionChanged:sessionChanged];
    [self showStats:stats snap:sessionChanged];
    [self applyMoodOverlays];
    [self applySeason];
    [self showMedia];
    BOOL timed = self.mood == MoodThinking && self.turnStart;
    [self showSubtitle:timed ? [self.activityText stringByAppendingFormat:@" · %.0fs", -self.turnStart.timeIntervalSinceNow]
                            : self.activityText];
    [self refreshMenu];
    [self keepAwakeWhileBusy];
    static NSTimeInterval volumeReadAt;
    NSTimeInterval uptime = NSProcessInfo.processInfo.systemUptime;
    if (uptime - volumeReadAt > 3) {
        volumeReadAt = uptime;
        [self showVolume];
    }
}

- (void)showState:(NSDictionary *)s sessionChanged:(BOOL)sessionChanged {
    if (self.expandedLine && self.expandedUntil.timeIntervalSinceNow < 0) self.expandedLine = nil;
    NSDictionary *d = describeSession(s, self.expandedLine ?: [self idleLine]);
    Mood mood = [d[@"mood"] integerValue];
    NSString *title = d[@"title"], *sub = d[@"sub"], *prop = d[@"prop"];
    NSDictionary *ask = s[@"ask"];
    self.mood = mood;
    for (Critter *c in self.critters) {
        c.mood = mood;
        c.prop = prop;
    }
    BOOL fullWidth = [NSUserDefaults.standardUserDefaults boolForKey:@"fullWidth"];
    if (self.systemOpen && NSProcessInfo.processInfo.systemUptime - self.systemTouchedAt > 15) self.systemOpen = nil;
    BOOL systemShowing = fullWidth && self.systemOpen && !ask;
    if (mood != MoodThinking) self.gameOpen = NO;
    BOOL gameShowing = self.gameOpen && !ask;
    BOOL filesShowing = self.filesOpen && self.files.count && !ask && !gameShowing;
    BOOL mediaShowing = self.mediaOpen && self.player && !ask && !systemShowing && !gameShowing && !filesShowing;
    NSString *reply = [self replyFor:s mood:mood];
    BOOL titleChanged = ![self.bar.title.stringValue isEqualToString:title];
    BOOL subChanged = ![self.activityText isEqualToString:sub];
    if (![ask[@"id"] isEqual:self.ask[@"id"]]) for (Panel *p in self.panels) [p.allow reset];
    if (mood != MoodReady) self.expandedLine = nil;
    for (Panel *p in self.panels) {
        if (titleChanged) {
            p.title.stringValue = title;
            if (!sessionChanged) slideIn(p.title, 0, -7);
        }
        if (subChanged && !sessionChanged) slideIn(p.subtitle, 0, -7);
        p.askControls.hidden = !ask;
        p.allow.hidden = ![ask[@"allowable"] boolValue];
        [self showStrip:p.mediaStrip visible:mediaShowing];
        [self showStrip:p.systemStrip visible:systemShowing];
        [self showStrip:p.filesStrip visible:filesShowing];
        [self showStrip:p.gameStrip visible:gameShowing];
        BOOL stripOut = mediaShowing || systemShowing || filesShowing || gameShowing || self.closing.count;
        BOOL settled = mood == MoodDone || mood == MoodReady;
        p.marquee.hidden = stripOut || ask || !settled || !reply || self.expandedLine;
        p.marquee.text = reply;
        p.subtitle.hidden = !p.marquee.hidden;
        p.gameButton.hidden = stripOut || mood != MoodThinking;
        p.filesPill.hidden = stripOut || ask || !settled || !self.files.count;
        p.filesPill.text.stringValue = [NSString stringWithFormat:@"%lu file%@", self.files.count, self.files.count == 1 ? @"" : @"s"];
        p.meetingPill.hidden = stripOut || ask || ![self meetingLine];
        p.meetingPill.text.stringValue = [self meetingLine] ?: @"";
        p.modelColumn.hidden = !p.filesPill.hidden || !p.meetingPill.hidden;
        p.stats.hidden = ask || self.expandedLine || stripOut;
        p.info.hidden = stripOut;
        if (self.systemOpen) {
            p.brightnessGroup.hidden = ![self.systemOpen isEqual:@"brightness"];
            p.volumeGroup.hidden = ![self.systemOpen isEqual:@"volume"];
        }
        p.volumeBox.hidden = !fullWidth || systemShowing;
        p.musicChip.hidden = !self.player || stripOut || ask;
    }
    self.activityText = sub;
    self.ask = ask;
    [self reactOnceTo:s mood:mood];
}

/**
 * Shows a music or brightness/volume strip at once, but hides it by sliding it out first, then brings the status and
 * stats back in, so closing mirrors opening instead of snapping.
 */
- (void)showStrip:(NSView *)strip visible:(BOOL)visible {
    if (!self.closing) self.closing = [NSHashTable weakObjectsHashTable];
    if (visible) {
        if ([self.closing containsObject:strip]) {
            [strip.layer removeAnimationForKey:@"slideOut"];
            [self.closing removeObject:strip];
        }
        strip.hidden = NO;
        return;
    }
    if (strip.hidden || [self.closing containsObject:strip]) return;
    [self.closing addObject:strip];
    slideOut(strip, 24, ^{
        if (![self.closing containsObject:strip]) return;
        [self.closing removeObject:strip];
        strip.hidden = YES;
        [strip.layer removeAnimationForKey:@"slideOut"];
        [self refresh];
        for (NSView *v in @[self.bar.info, self.bar.stats]) if (!v.hidden) slideIn(v, -18, 0);
    });
}

/**
 * Claude's last reply for a finished session, read once from the tail of its transcript: the final text it wrote,
 * flattened to one line and trimmed. Kept until the next prompt, so it shows while the session is Done or Ready.
 */
- (NSString *)replyFor:(NSDictionary *)s mood:(Mood)mood {
    if (!self.replies) self.replies = [NSMutableDictionary new];
    NSString *sid = s[@"sid"], *path = s[@"transcript"];
    if (!sid || (mood != MoodDone && mood != MoodReady)) return nil;
    if (![s[@"e"] isEqual:@"Stop"] || ![path isKindOfClass:NSString.class]) return nil;
    NSString *key = [NSString stringWithFormat:@"%@:%@", sid, s[@"t"]];
    id cached = self.replies[key];
    if (cached) return cached == NSNull.null ? nil : cached;
    NSString *reply = lastAssistantText(path);
    self.replies[key] = reply ?: NSNull.null;
    return reply;
}

static NSString *lastAssistantText(NSString *path) {
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!file) return nil;
    unsigned long long size = [file seekToEndOfFile];
    [file seekToFileOffset:size > 400000 ? size - 400000 : 0];
    NSString *tail = [[NSString alloc] initWithData:[file readDataToEndOfFile] encoding:NSUTF8StringEncoding];
    [file closeFile];
    for (NSString *line in [[tail componentsSeparatedByString:@"\n"] reverseObjectEnumerator]) {
        if (![line containsString:@"\"assistant\""]) continue;
        NSDictionary *entry = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"type"] isEqual:@"assistant"]) continue;
        NSMutableArray *texts = [NSMutableArray new];
        for (NSDictionary *block in [entry valueForKeyPath:@"message.content"])
            if ([block isKindOfClass:NSDictionary.class] && [block[@"type"] isEqual:@"text"] && [block[@"text"] length]) [texts addObject:block[@"text"]];
        if (!texts.count) continue;
        NSString *text = [texts componentsJoinedByString:@" "];
        for (NSString *mark in @[@"**", @"`", @"#", @"> ", @"- "]) text = [text stringByReplacingOccurrencesOfString:mark withString:@""];
        NSArray *words = [[text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                          filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
        text = [words componentsJoinedByString:@" "];
        return text.length > 260 ? [[text substringToIndex:259] stringByAppendingString:@"…"] : (text.length ? text : nil);
    }
    return nil;
}

/** "Standup in 4m" from 15 minutes before the next calendar event until 5 minutes after it starts, else nil. */
- (NSString *)meetingLine {
    NSDate *start = self.meeting[@"start"];
    if (!start) return nil;
    double until = start.timeIntervalSinceNow;
    if (until > 900 || until < -300) return nil;
    NSString *title = self.meeting[@"title"];
    if (title.length > 18) title = [[title substringToIndex:17] stringByAppendingString:@"…"];
    return until <= 30 ? [title stringByAppendingString:@" now"] : [NSString stringWithFormat:@"%@ in %.0fm", title, ceil(until / 60)];
}

/** Asks once for calendar access and then checks the next event every minute; silently does nothing if refused. */
- (void)watchCalendar {
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"calendar": @YES}];
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"calendar"]) return;
    EKEventStore *store = [EKEventStore new];
    self.eventStore = store;
    [store requestFullAccessToEventsWithCompletion:^(BOOL granted, NSError *error) {
        if (!granted) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self checkCalendar];
            [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(NSTimer *t) { [self checkCalendar]; }];
        });
    }];
}

- (void)checkCalendar {
    EKEventStore *store = self.eventStore;
    NSPredicate *window = [store predicateForEventsWithStartDate:[NSDate dateWithTimeIntervalSinceNow:-300]
                                                        endDate:[NSDate dateWithTimeIntervalSinceNow:7200] calendars:nil];
    EKEvent *next = nil;
    for (EKEvent *event in [store eventsMatchingPredicate:window]) {
        if (event.allDay || event.status == EKEventStatusCanceled || event.startDate.timeIntervalSinceNow < -300) continue;
        if (!next || [event.startDate compare:next.startDate] == NSOrderedAscending) next = event;
    }
    self.meeting = next ? @{@"title": next.title ?: @"Meeting", @"start": next.startDate} : nil;
}

/** Counts consecutive days with at least one Claude session, updated once a day. */
- (NSInteger)streak {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *today = [NSISO8601DateFormatter stringFromDate:NSDate.date timeZone:NSTimeZone.localTimeZone
                                               formatOptions:NSISO8601DateFormatWithFullDate];
    NSString *last = [d stringForKey:@"streakDay"];
    if (self.sessions.count && ![last isEqual:today]) {
        NSString *yesterday = [NSISO8601DateFormatter stringFromDate:[NSDate dateWithTimeIntervalSinceNow:-86400]
                                                            timeZone:NSTimeZone.localTimeZone formatOptions:NSISO8601DateFormatWithFullDate];
        [d setInteger:[last isEqual:yesterday] ? [d integerForKey:@"streak"] + 1 : 1 forKey:@"streak"];
        [d setObject:today forKey:@"streakDay"];
    }
    return [d integerForKey:@"streak"];
}

- (void)petCritter {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (Critter *c in self.critters) c.petAt = now;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setInteger:[d integerForKey:@"pets"] + 1 forKey:@"pets"];
}

- (void)feedCritter:(NSPanGestureRecognizer *)pan {
    if (pan.state != NSGestureRecognizerStateEnded || fabs([pan translationInView:pan.view].x) < 8) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (Critter *c in self.critters) c.snackAt = now;
}

- (void)toggleGame {
    self.gameOpen = !self.gameOpen;
    if (self.gameOpen) {
        self.mediaOpen = NO;
        self.systemOpen = nil;
        self.filesOpen = NO;
        [self.bar.game restart];
        self.bar.game.hue = self.bar.critter.hue;
        slideIn(self.bar.gameStrip, 24, 0);
    }
    [self refresh];
}

/** Opens the strip of files the last turn changed; each opens in Zed, or the default editor without it. */
- (void)toggleFiles {
    self.filesOpen = !self.filesOpen;
    if (self.filesOpen) {
        self.mediaOpen = NO;
        self.systemOpen = nil;
        NSMutableArray *tiles = [NSMutableArray new];
        __weak App *weakSelf = self;
        for (NSDictionary *f in self.files) {
            FileTile *tile = [[FileTile alloc] initWithPath:f[@"path"] added:[f[@"added"] integerValue] removed:[f[@"removed"] integerValue]];
            tile.onOpen = ^(NSString *path) { [weakSelf openFile:path]; };
            [tiles addObject:tile];
        }
        [self.bar.filesList setViews:tiles inGravity:NSStackViewGravityLeading];
        [self.bar.filesList layoutSubtreeIfNeeded];
        [self.bar.filesList setFrameSize:self.bar.filesList.fittingSize];
        slideIn(self.bar.filesStrip, 24, 0);
    }
    [self refresh];
}

/**
 * Opens a changed file in a text editor. The paths come from Claude's tool calls, so anything that is not a plain
 * existing file, or whose type would run something when opened, is refused, and nothing is opened with its default app.
 */
- (void)openFile:(NSString *)path {
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    NSSet *launchable = [NSSet setWithArray:@[@"app", @"command", @"terminal", @"tool", @"fileloc", @"inetloc", @"webloc",
                                              @"workflow", @"action", @"pkg", @"mpkg", @"dmg", @"scpt", @"applescript"]];
    if (!path.isAbsolutePath || ![attributes.fileType isEqual:NSFileTypeRegular] ||
        [launchable containsObject:path.pathExtension.lowercaseString] || [NSWorkspace.sharedWorkspace isFilePackageAtPath:path]) return;
    NSURL *zed = [NSURL fileURLWithPath:@"/Applications/Zed.app/Contents/MacOS/cli"];
    if ([NSFileManager.defaultManager isExecutableFileAtPath:zed.path])
        [NSTask launchedTaskWithExecutableURL:zed arguments:@[@"--", path] error:nil terminationHandler:nil];
    else
        [NSTask launchedTaskWithExecutableURL:[NSURL fileURLWithPath:@"/usr/bin/open"] arguments:@[@"-t", @"--", path] error:nil terminationHandler:nil];
}

/** Pops the bar up for each new permission prompt, and throws confetti when a long turn finishes, once per event. */
- (void)reactOnceTo:(NSDictionary *)s mood:(Mood)mood {
    if (mood != MoodNeedsYou && mood != MoodDone) return;
    NSString *key = s[@"ask"] ? [@"ask:" stringByAppendingString:s[@"ask"][@"id"]] : [NSString stringWithFormat:@"%@:%@", s[@"sid"], s[@"t"]];
    if ([self.handledEvents containsObject:key]) return;
    [self.handledEvents addObject:key];
    if (mood == MoodNeedsYou) {
        [self pin];
        [self buzz];
        return;
    }
    BOOL timed = [s[@"turn"] isKindOfClass:NSNumber.class];
    if (timed && [s[@"t"] doubleValue] - [s[@"turn"] doubleValue] >= kPartyAfter) {
        [self pin];
        for (Panel *p in self.panels) [p.confetti burstAt:NSProcessInfo.processInfo.systemUptime];
    }
}

- (void)showStats:(NSDictionary *)j snap:(BOOL)snap {
    NSString *effort = [j valueForKeyPath:@"effort.level"];
    double contextPct = [[j valueForKeyPath:@"context_window.used_percentage"] doubleValue];
    for (Panel *p in self.panels) {
        p.modelCaption.stringValue = effort ? [@"MODEL · " stringByAppendingString:effort.uppercaseString] : @"MODEL";
        p.model.stringValue = [j valueForKeyPath:@"model.display_name"] ?: @"–";
        p.bar.fraction = contextPct / 100;
        p.bar.color = p.context.textColor = ramp(contextPct);
        p.bar.needsDisplay = YES;
    }
    for (Critter *c in @[self.stripCritter, self.menuView.critter ?: self.stripCritter]) {
        c.ring = contextPct / 100;
        c.ringColor = ramp(contextPct);
    }
    self.targetTokens = [[j valueForKeyPath:@"context_window.total_input_tokens"] doubleValue];
    self.windowTokens = [[j valueForKeyPath:@"context_window.context_window_size"] doubleValue];
    self.targetCost = [[j valueForKeyPath:@"cost.total_cost_usd"] doubleValue];
    if (snap) {
        self.shownTokens = self.targetTokens;
        self.shownCost = self.targetCost;
    }
    [self showContext];

    double expires = [[j valueForKeyPath:@"prompt_cache.expires_at"] doubleValue];
    double left = expires - NSDate.date.timeIntervalSince1970;
    NSColor *cacheColor = left <= 0 ? rgb(0x8A8A8A, 1) : left < 300 ? ramp(95) : left < 900 ? ramp(80) : ramp(0);
    NSAttributedString *cache = j[@"prompt_cache"] ? tinted(countdown(expires) ?: @"cold", cacheColor) : nil;
    NSNumber *added = [j valueForKeyPath:@"cost.total_lines_added"], *removed = [j valueForKeyPath:@"cost.total_lines_removed"];
    NSMutableAttributedString *lines = nil;
    if (added.integerValue || removed.integerValue) {
        lines = [tinted([NSString stringWithFormat:@"+%@ ", added], rgb(0x7EE787, 1)) mutableCopy];
        [lines appendAttributedString:tinted([NSString stringWithFormat:@"−%@", removed ?: @0], rgb(0xFF7B72, 1))];
    }

    NSMutableArray<NSArray *> *roll = [NSMutableArray new];
    for (NSArray<NSString *> *w in @[@[@"five_hour", @"5H"], @[@"seven_day", @"7D"]]) {
        NSDictionary *window = [j valueForKeyPath:[@"rate_limits." stringByAppendingString:w[0]]];
        NSNumber *used = window[@"used_percentage"];
        if (!used) continue;
        double resets = [window[@"resets_at"] doubleValue], until = resets - NSDate.date.timeIntervalSince1970;
        NSString *when = until <= 0 ? nil : until < 86400 ? countdown(resets)
                                                          : [NSString stringWithFormat:@"%.0fd %.0fh", floor(until / 86400), fmod(floor(until / 3600), 24)];
        NSString *caption = when ? [NSString stringWithFormat:@"%@ · %@", w[1], when.uppercaseString] : [w[1] stringByAppendingString:@" LIMIT"];
        [roll addObject:@[caption, tinted([NSString stringWithFormat:@"%@%%", used], ramp(used.doubleValue))]];
    }
    if (cache && left < 900) [roll addObject:@[@"CACHE", cache]];
    if (lines) [roll addObject:@[@"LINES", lines]];
    if ([j valueForKeyPath:@"cost.total_cost_usd"]) [roll addObject:@[@"COST", NSNull.null]];
    self.rollItems = roll;

    [self showRollItem];
}

- (void)showContext {
    NSString *text = self.windowTokens ? [NSString stringWithFormat:@"%@/%@", tokens(self.shownTokens), tokens(self.windowTokens)] : @"–";
    for (Panel *p in self.panels) p.context.stringValue = text;
}

- (void)showRollItem {
    NSArray *item = self.rollItems.count ? self.rollItems[self.rollIndex % self.rollItems.count] : @[@"", tinted(@"–", dimText())];
    NSAttributedString *value = item[1] == NSNull.null
        ? tinted([NSString stringWithFormat:@"$%.2f", self.shownCost], rgb(0xF6C177, 1)) : item[1];
    for (Panel *p in self.panels) {
        p.rollCaption.stringValue = item[0];
        p.rollValue.attributedStringValue = value;
    }
}

/** Ticks the rotating stat to the next one, rising into place like a ticker. */
- (void)rollStats {
    if (self.rollItems.count < 2) return;
    self.rollIndex++;
    [self showRollItem];
    for (Panel *p in self.panels) {
        slideIn(p.rollCaption, 0, -6);
        slideIn(p.rollValue, 0, -6);
    }
}

/** Sweat above 80% context, panic at 90% of the 5h limit, doze after 10 idle minutes, fade when the cache is cold. */
- (void)applyMoodOverlays {
    NSDictionary *j = self.chosenStats;
    double context = [[j valueForKeyPath:@"context_window.used_percentage"] doubleValue];
    double fiveH = [[j valueForKeyPath:@"rate_limits.five_hour.used_percentage"] doubleValue];
    double idle = NSDate.date.timeIntervalSince1970 - [self.chosen[@"t"] doubleValue];
    BOOL cold = j[@"prompt_cache"] && !countdown([[j valueForKeyPath:@"prompt_cache.expires_at"] doubleValue]);
    BOOL longHaul = [[j valueForKeyPath:@"cost.total_duration_ms"] doubleValue] > 3 * 3600 * 1000;
    BOOL meetingSoon = [self meetingLine] != nil;
    for (Critter *c in self.critters) {
        c.tired = longHaul;
        c.tie = meetingSoon;
        c.grooving = self.nowPlaying != nil;
        c.sweaty = context >= 80;
        c.panicked = fiveH >= 90;
        c.sleepy = c.mood == MoodReady && idle > 600;
        c.faded = c.mood == MoodReady && cold;
    }
}

/**
 * What the critter says while idle: every 15 seconds it alternates a strange-but-true fact with a fact
 * about this session's real usage. Between 1 and 5am every third line nudges you toward bed.
 */
- (NSString *)idleLine {
    NSUInteger slot = (NSUInteger)(NSDate.date.timeIntervalSince1970 / 15);
    NSInteger hour = [NSCalendar.currentCalendar component:NSCalendarUnitHour fromDate:NSDate.date];
    if (hour >= 1 && hour < 5 && slot % 3 == 0) return @"It's late. Wrap up and get some sleep?";
    if (self.nowPlaying && slot % 3 == 1) return [self songLine];
    if (slot % 2 == 0) return oddFact(slot / 2);
    NSArray<NSString *> *usage = [self usageFacts];
    return usage.count ? usage[(slot / 2) % usage.count] : oddFact(slot / 2 + 7);
}

/** Facts drawn from the shown session's real numbers; only the ones the statusline actually reports. */
- (NSArray<NSString *> *)usageFacts {
    NSDictionary *j = self.chosenStats;
    NSMutableArray<NSString *> *facts = [NSMutableArray new];
    double used = [[j valueForKeyPath:@"context_window.total_input_tokens"] doubleValue];
    if (used >= 150000) [facts addObject:[NSString stringWithFormat:@"This session holds about %.0f copies of The Hobbit.", used / 125000]];
    double cost = [[j valueForKeyPath:@"cost.total_cost_usd"] doubleValue];
    if (cost >= 4) [facts addObject:[NSString stringWithFormat:@"$%.2f so far. That's about %.0f coffees.", cost, floor(cost / 4)]];
    NSInteger added = [[j valueForKeyPath:@"cost.total_lines_added"] integerValue];
    NSInteger removed = [[j valueForKeyPath:@"cost.total_lines_removed"] integerValue];
    if (added + removed > 0) [facts addObject:[NSString stringWithFormat:@"Claude wrote %ld lines and deleted %ld here.", (long)added, (long)removed]];
    double hits = [[j valueForKeyPath:@"prompt_cache.hit_ratio"] doubleValue];
    if (hits > 0.5) [facts addObject:[NSString stringWithFormat:@"%.0f%% of this chat is reheated from cache.", hits * 100]];
    double minutes = [[j valueForKeyPath:@"cost.total_duration_ms"] doubleValue] / 60000;
    if (minutes >= 60) [facts addObject:[NSString stringWithFormat:@"You two have been at it for %.0fh %.0fm.", floor(minutes / 60), fmod(minutes, 60)]];
    if (self.sessions.count >= 3) [facts addObject:[NSString stringWithFormat:@"%lu Claudes open at once. Who's watching who?", self.sessions.count]];
    return facts;
}

/** Long lines wrap onto two lines in smaller type; an opened fact gets the stats' room too. */
- (void)showSubtitle:(NSString *)text {
    BOOL wraps = text.length > 40;
    for (Panel *p in self.panels) {
        p.subtitle.font = numberFont(wraps ? 10 : 12, NSFontWeightMedium);
        p.subtitle.maximumNumberOfLines = wraps ? 2 : 1;
        p.subtitle.preferredMaxLayoutWidth = [p subtitleWidth:self.expandedLine != nil];
        p.subtitle.stringValue = text;
    }
}

/** Tapping the line while idle opens the whole fact for 8 seconds (tap again to close); otherwise it jumps to the terminal. */
- (void)subtitleTapped {
    if (self.mood != MoodReady) { [self jumpToTerminal]; return; }
    BOOL open = self.expandedLine != nil;
    self.expandedLine = open ? nil : self.activityText;
    self.expandedUntil = [NSDate dateWithTimeIntervalSinceNow:8];
    if (!open) slideIn(self.bar.subtitle, 0, -7);
    [self refresh];
}

/**
 * Spotify and Apple Music announce every play, pause and track change system-wide, so the critter can listen without
 * permissions or polling. It only learns about a song when one of those changes happens.
 */
- (void)listenForMusic {
    NSDictionary *apps = @{@"com.spotify.client.PlaybackStateChanged": @"Spotify", @"com.apple.Music.playerInfo": @"Music"};
    for (NSString *name in apps)
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSDictionary *info = note.userInfo;
            NSString *state = info[@"Player State"];
            double duration = [(info[@"Duration"] ?: info[@"Total Time"]) doubleValue] / 1000;
            [self setPlayerApp:apps[name] title:info[@"Name"] artist:info[@"Artist"] state:state
                      position:[info[@"Playback Position"] doubleValue] duration:duration];
            [self refresh];
        }];
    for (NSString *app in @[@"Spotify", @"Music"]) if ([self askPlayer:app]) break;
}

/** Records the player's state; a stopped or empty player clears it, a paused one stays so it can be resumed. */
- (void)setPlayerApp:(NSString *)app title:(NSString *)title artist:(NSString *)artist state:(NSString *)state
            position:(double)position duration:(double)duration {
    if ([state isEqual:@"Stopped"] || !title.length) {
        self.player = self.nowPlaying = nil;
        self.mediaOpen = NO;
    } else {
        BOOL playing = [state.lowercaseString isEqual:@"playing"];
        self.player = @{@"app": app, @"title": title, @"artist": artist ?: @"", @"playing": @(playing),
                        @"position": @(position), @"positionAt": @(NSDate.date.timeIntervalSince1970),
                        @"duration": @(duration ?: [self.player[@"duration"] doubleValue])};
        self.nowPlaying = playing ? self.player : nil;
    }
}

static NSString *const kBundleIds[] = {@"com.spotify.client", @"com.apple.Music"};

/** True when the player app is running; the critter never launches a music app by asking about it. */
static BOOL playerRunning(NSString *app) {
    NSString *bundle = [app isEqual:@"Spotify"] ? kBundleIds[0] : kBundleIds[1];
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle].count > 0;
}

/** Runs one AppleScript command against a running player and returns its result, or nil. */
- (NSString *)tellPlayer:(NSString *)app command:(NSString *)command {
    if (!playerRunning(app)) return nil;
    NSDictionary *err = nil;
    NSString *src = [NSString stringWithFormat:@"tell application \"%@\" to %@", app, command];
    NSAppleEventDescriptor *result = [[[NSAppleScript alloc] initWithSource:src] executeAndReturnError:&err];
    if (err) NSLog(@"%@ didn't answer: %@", app, err[NSAppleScriptErrorMessage]);
    return err ? nil : result.stringValue ?: @"";
}

/** Asks a running player what it is playing, so the critter knows the song without waiting for the next change. */
- (BOOL)askPlayer:(NSString *)app {
    NSString *duration = [app isEqual:@"Spotify"] ? @"(duration of current track) / 1000" : @"duration of current track";
    NSString *answer = [self tellPlayer:app command:[NSString stringWithFormat:
        @"return (name of current track) & tab & (artist of current track) & tab & (player state as string) & tab & (player position as string) & tab & (%@ as string)", duration]];
    NSArray<NSString *> *f = [[answer stringByReplacingOccurrencesOfString:@"," withString:@"."] componentsSeparatedByString:@"\t"];
    if (f.count < 5) return NO;
    [self setPlayerApp:app title:f[0] artist:f[1] state:f[2] position:f[3].doubleValue duration:f[4].doubleValue];
    return YES;
}

/** Where the song is now: the last known position plus time played since. */
- (double)songPosition {
    double position = [self.player[@"position"] doubleValue];
    if ([self.player[@"playing"] boolValue]) position += NSDate.date.timeIntervalSince1970 - [self.player[@"positionAt"] doubleValue];
    return MIN(position, [self.player[@"duration"] doubleValue] ?: position);
}

- (void)toggleMedia {
    self.mediaOpen = !self.mediaOpen;
    if (self.mediaOpen) self.systemOpen = nil;
    self.mediaTouchedAt = NSProcessInfo.processInfo.systemUptime;
    if (self.mediaOpen && self.player) [self askPlayer:self.player[@"app"]];
    if (self.mediaOpen) slideIn(self.bar.mediaStrip, 24, 0);
    [self refresh];
}

/** Sends a control to the player, then reads its state back so the strip shows the result straight away. */
- (void)controlPlayer:(NSString *)command {
    NSString *app = self.player[@"app"];
    if (!app) return;
    self.mediaTouchedAt = NSProcessInfo.processInfo.systemUptime;
    [self tellPlayer:app command:command];
    [self askPlayer:app];
    [self refresh];
}

- (void)mediaPlayPause { [self controlPlayer:@"playpause"]; }
- (void)mediaNext { [self controlPlayer:@"next track"]; }
- (void)mediaPrevious { [self controlPlayer:@"previous track"]; }
- (void)seekToFraction:(NSNumber *)fraction {
    double duration = [self.player[@"duration"] doubleValue];
    if (duration) [self controlPlayer:[NSString stringWithFormat:@"set player position to %.1f", fraction.doubleValue * duration]];
}

/** The song as one line: the title in the given colour, then the artist in soft coral. */
static NSAttributedString *songTitle(NSDictionary *song, NSFont *font, NSColor *ink, NSColor *artistInk) {
    NSMutableParagraphStyle *oneLine = [NSMutableParagraphStyle new];
    oneLine.lineBreakMode = NSLineBreakByTruncatingTail;
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:song[@"title"] ?: @""
        attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: ink, NSParagraphStyleAttributeName: oneLine}];
    if ([song[@"artist"] length])
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:song[@"artist"]]
            attributes:@{NSFontAttributeName: systemFont(font.pointSize, NSFontWeightMedium), NSForegroundColorAttributeName: artistInk,
                         NSParagraphStyleAttributeName: oneLine}]];
    return line;
}

/** Shrinks a cover to 160x160, enough for a crisp 40-point thumbnail on Retina without holding the full image. */
static NSImage *thumbnail(NSImage *cover) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:160 pixelsHigh:160 bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    NSGraphicsContext.currentContext.imageInterpolation = NSImageInterpolationHigh;
    [cover drawInRect:NSMakeRect(0, 0, 160, 160) fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1];
    [NSGraphicsContext restoreGraphicsState];
    NSImage *small = [[NSImage alloc] initWithSize:NSMakeSize(160, 160)];
    [small addRepresentation:rep];
    return small;
}

- (void)setArtwork:(NSImage *)artwork {
    _artwork = artwork;
    self.palette = coverPalette(artwork);
    self.bar.glow.colors = self.musicCard.glow.colors = self.palette;
}

/** Fetches the playing track's cover once per track: Spotify gives a URL, Apple Music hands over the image itself. */
- (void)fetchArtwork {
    NSDictionary *song = self.player;
    NSString *key = [NSString stringWithFormat:@"%@\t%@", song[@"title"], song[@"artist"]];
    if (!song || [key isEqual:self.artworkFor]) return;
    self.artworkFor = key;
    self.artwork = nil;
    if ([song[@"app"] isEqual:@"Spotify"]) {
        NSURL *url = [NSURL URLWithString:[self tellPlayer:@"Spotify" command:@"artwork url of current track"] ?: @""];
        if (!url.scheme) return;
        [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSImage *cover = data ? [[NSImage alloc] initWithData:data] : nil;
            if (!cover) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([key isEqual:self.artworkFor]) self.artwork = thumbnail(cover);
            });
        }] resume];
    } else if (playerRunning(@"Music")) {
        NSDictionary *err = nil;
        NSAppleEventDescriptor *result = [[[NSAppleScript alloc] initWithSource:@"tell application \"Music\" to get data of artwork 1 of current track"]
                                          executeAndReturnError:&err];
        NSImage *cover = result.data.length ? [[NSImage alloc] initWithData:result.data] : nil;
        if (cover) self.artwork = thumbnail(cover);
    }
}

/** Shows the chip, Touch Bar strip and menu music card, re-reading the player every few seconds while controls are visible. */
- (void)showMedia {
    NSDictionary *song = self.player;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (self.mediaOpen && now - self.mediaTouchedAt > 20) self.mediaOpen = NO;
    BOOL visible = song && (self.mediaOpen || self.popover.shown);
    if (visible && now - self.playerPolledAt > 5) {
        self.playerPolledAt = now;
        [self askPlayer:song[@"app"]];
        song = self.player;
    }
    if (song) [self fetchArtwork];
    double duration = [song[@"duration"] doubleValue], position = [self songPosition];
    BOOL playing = [song[@"playing"] boolValue];
    NSString *playIcon = playing ? @"pause" : @"play";
    NSString *times = duration ? [NSString stringWithFormat:@"%@ / %@", clockTime(position), clockTime(duration)] : clockTime(position);
    CGFloat fraction = duration ? position / duration : 0;

    Panel *p = self.bar;
    CGFloat glowTarget = playing ? 1 : 0;
    if (p.glow.alphaValue != glowTarget && !p.glow.fading) {
        p.glow.fading = YES;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = reduceMotion() ? 0 : 1.2;
            p.glow.animator.alphaValue = glowTarget;
        } completionHandler:^{ p.glow.fading = NO; }];
    }
    p.musicChip.art.image = self.artwork;
    p.musicChip.art.needsDisplay = YES;
    p.musicChip.playing = playing;
    if (!p.mediaStrip.hidden) {
        p.song.attributedStringValue = songTitle(song, p.song.font, NSColor.whiteColor, rgb(0xF0A58A, 1));
        p.art.image = self.artwork;
        p.art.needsDisplay = YES;
        p.playPause.icon = playIcon;
        if (!p.seek.dragging) p.seek.fraction = fraction;
        p.seek.needsDisplay = YES;
        p.songTime.stringValue = times;
    }

    MusicCard *card = self.musicCard;
    card.hidden = !song;
    if (!song || !self.popover.shown) return;
    card.song.attributedStringValue = songTitle(song, card.song.font, popInk(), popCoralInk());
    card.art.image = self.artwork;
    card.art.needsDisplay = YES;
    card.playPause.icon = playIcon;
    if (!card.seek.dragging) card.seek.fraction = fraction;
    card.seek.needsDisplay = YES;
    card.time.stringValue = times;
}

/** "♪ Title · Artist" for whatever is playing, or nil. */
- (NSString *)songLine {
    NSDictionary *song = self.nowPlaying;
    if (!song) return nil;
    return [song[@"artist"] length] ? [NSString stringWithFormat:@"♪ %@ · %@", song[@"title"], song[@"artist"]]
                                    : [@"♪ " stringByAppendingString:song[@"title"]];
}

/** Rare touches by calendar and clock: a Santa hat all December, a nightcap and a gentle nudge between 1 and 5am. */
- (void)applySeason {
    NSDateComponents *now = [NSCalendar.currentCalendar components:NSCalendarUnitMonth | NSCalendarUnitHour fromDate:NSDate.date];
    BOOL late = now.hour >= 1 && now.hour < 5;
    NSString *hat = late ? @"night" : now.month == 12 ? @"santa" : nil;
    for (Critter *c in self.critters) c.hat = hat;
}

- (void)allowAsk { [self answerAsk:@"allow"]; }
- (void)denyAsk { [self answerAsk:@"deny"]; }

- (void)skipAsk {
    [self answerAsk:@"skip"];
    [self jumpToTerminal];
}

- (void)answerAsk:(NSString *)decision { [self answer:decision forSession:self.chosen]; }

/** Hands the decision to the session's waiting PermissionRequest hook; "skip" makes it step aside for the terminal prompt. */
- (void)answer:(NSString *)decision forSession:(NSDictionary *)s {
    NSDictionary *ask = s[@"ask"];
    if (!ask[@"id"] || !s[@"sid"]) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"id": ask[@"id"], @"decision": decision} options:0 error:nil];
    [json writeToFile:[sessionDir() stringByAppendingFormat:@"/%@.answer.json", s[@"sid"]] atomically:YES];
    [self.handledEvents addObject:[@"answered:" stringByAppendingString:ask[@"id"]]];
    [self refresh];
}

/** Three short trackpad taps; macOS only plays them while a finger rests on the trackpad. */
- (void)buzz {
    for (int i = 0; i < 3; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, i * 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternGeneric
                                                            performanceTime:NSHapticFeedbackPerformanceTimeNow];
        });
}

- (void)cycleSession { [self stepSession:1]; }

/** A horizontal swipe over the status steps sessions: swipe left for the next, right for the previous. */
- (void)swiped:(NSPanGestureRecognizer *)pan {
    if (pan.state != NSGestureRecognizerStateEnded) return;
    CGFloat dx = [pan translationInView:pan.view].x;
    if (fabs(dx) > 24) [self stepSession:dx < 0 ? 1 : -1];
}

/** Steps through open sessions, newest first; stepping past either end goes back to following the most recent one. */
- (void)stepSession:(NSInteger)step {
    NSArray *sids = [self.sessions valueForKey:@"sid"];
    if (sids.count < 2) return;
    NSInteger at = self.manualSid ? (NSInteger)[sids indexOfObject:self.manualSid] : -1;
    NSInteger next = at + step;
    if (!self.manualSid && step < 0) next = sids.count - 1;
    self.manualSid = next >= 0 && next < (NSInteger)sids.count ? sids[next] : nil;
    self.swipeDirection = step > 0 ? 1 : -1;
    [self refresh];
}

/**
 * Brings the shown session's terminal forward: the exact tab in Apple Terminal (matched by tty),
 * or the project's window in Zed, which exposes no way to pick a terminal tab from outside.
 */
- (void)jumpToTerminal { [self jumpToSession:self.chosen stats:self.chosenStats]; }

- (void)jumpToSession:(NSDictionary *)s stats:(NSDictionary *)j {
    NSString *term = s[@"term"], *tty = s[@"tty"];
    NSString *dir = [j valueForKeyPath:@"workspace.project_dir"] ?: s[@"cwd"];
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

/** Keeps the full critter bar up, bringing it back after wake, until you tap the Control Strip critter or its ✕. */
- (void)pin {
    if (!self.stripCritter.window && !self.pinned) return;
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"fullWidth"])
        [NSTouchBar presentSystemModalTouchBar:self.modal placement:1 systemTrayItemIdentifier:kItemID];
    else
        [NSTouchBar presentSystemModalTouchBar:self.modal systemTrayItemIdentifier:kItemID];
    self.pinned = YES;
    [self showVolume];
}

/** Runs a StandardAdditions volume command in-process; no other app is involved, so no permission is needed. */
static NSString *volumeScript(NSString *command) {
    NSDictionary *err = nil;
    NSAppleEventDescriptor *result = [[[NSAppleScript alloc] initWithSource:command] executeAndReturnError:&err];
    return err ? nil : result.stringValue ?: @"";
}

/** Reads the current brightness, volume and mute state into the open brightness-and-volume strip. */
- (void)showVolume {
    if (!self.systemOpen) return;
    [self showBrightness];
    if (self.bar.volume.dragging) return;
    NSArray<NSString *> *state = [volumeScript(@"set s to get volume settings\nreturn ((output volume of s) as string) & \",\" & ((output muted of s) as string)")
                                  componentsSeparatedByString:@","];
    if (state.count < 2) return;
    BOOL muted = [state[1] isEqual:@"true"];
    self.bar.volume.fraction = muted ? 0 : state[0].doubleValue / 100;
    self.bar.volume.needsDisplay = YES;
    self.bar.mute.icon = muted ? @"muted" : @"speaker";
}

/** DFRFoundation's Control Strip presence call, looked up once. */
static void (*controlStripPresence(void))(NSString *, BOOL) {
    static void (*setPresence)(NSString *, BOOL);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *dfr = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY);
        setPresence = dfr ? dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") : NULL;
    });
    return setPresence;
}

/** The built-in display, whose brightness the slider controls. */
static CGDirectDisplayID builtInDisplay(void) {
    CGDirectDisplayID ids[8];
    uint32_t count = 0;
    CGGetActiveDisplayList(8, ids, &count);
    for (uint32_t i = 0; i < count; i++) if (CGDisplayIsBuiltin(ids[i])) return ids[i];
    return CGMainDisplayID();
}

/** A private DisplayServices brightness call, which needs no permission; NULL where the framework lacks it. */
static void *displayServices(const char *symbol) {
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY); });
    return framework ? dlsym(framework, symbol) : NULL;
}

- (void)showBrightness {
    int (*get)(CGDirectDisplayID, float *) = displayServices("DisplayServicesGetBrightness");
    float level = 0;
    self.bar.brightness.hidden = !get || get(builtInDisplay(), &level) != 0;
    if (self.bar.brightness.hidden || self.bar.brightness.dragging) return;
    self.bar.brightness.fraction = level;
    self.bar.brightness.needsDisplay = YES;
}

- (void)setBrightnessFraction:(NSNumber *)fraction {
    self.systemTouchedAt = NSProcessInfo.processInfo.systemUptime;
    int (*set)(CGDirectDisplayID, float) = displayServices("DisplayServicesSetBrightness");
    if (set) set(builtInDisplay(), MAX(0.02, fraction.floatValue));
    [self showBrightness];
}

- (void)setVolumeFraction:(NSNumber *)fraction {
    self.systemTouchedAt = NSProcessInfo.processInfo.systemUptime;
    volumeScript([NSString stringWithFormat:@"set volume output volume %.0f without output muted", fraction.doubleValue * 100]);
    [self showVolume];
}

- (void)toggleBrightness { [self openSystemControl:@"brightness"]; }
- (void)toggleVolume { [self openSystemControl:@"volume"]; }

- (void)closeSystemControls {
    self.systemOpen = nil;
    [self refresh];
}

/** Opens just the control that was tapped, brightness or volume; tapping the same one again closes it. */
- (void)openSystemControl:(NSString *)which {
    self.systemOpen = [self.systemOpen isEqual:which] ? nil : which;
    self.systemTouchedAt = NSProcessInfo.processInfo.systemUptime;
    if (self.systemOpen) {
        self.mediaOpen = NO;
        [self showVolume];
        slideIn(self.bar.systemStrip, 24, 0);
    }
    [self refresh];
}

- (void)toggleMute {
    self.systemTouchedAt = NSProcessInfo.processInfo.systemUptime;
    volumeScript(@"set volume output muted (not (output muted of (get volume settings)))");
    [self showVolume];
}

/** Turns full-width mode on or off from the menu and re-presents the bar in the new layout. */
- (void)toggleFullWidth:(PixelToggle *)sender {
    [NSUserDefaults.standardUserDefaults setBool:sender.on forKey:@"fullWidth"];
    if (self.pinned) [NSTouchBar minimizeSystemModalTouchBar:self.modal];
    [self pin];
}

/** The Control Strip critter swaps between the critter bar and the current app's own Touch Bar. */
- (void)toggleBar {
    if (!self.pinned) { [self pin]; return; }
    [NSTouchBar minimizeSystemModalTouchBar:self.modal];
    self.pinned = NO;
    [self showInControlStrip];
}

/**
 * Puts the critter back in the Control Strip. Tucking a full-width bar away can leave its slot empty, which would leave
 * no way to bring the bar back, so this runs after every tuck.
 */
- (void)showInControlStrip {
    void (*setPresence)(NSString *, BOOL) = controlStripPresence();
    if (setPresence) setPresence(kItemID, YES);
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
