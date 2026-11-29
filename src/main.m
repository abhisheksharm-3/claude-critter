/**
 * Puts an animated pixel critter in the Touch Bar Control Strip, in every app, showing what Claude Code is doing.
 * State comes from hooks (~/.claude/critter/<session>.state.json), stats from the statusline (<session>.status.json).
 * Tapping the critter pins a full-width view; a permission prompt or a long run finishing pins it on its own.
 */
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <dlfcn.h>

static NSString *const kItemID = @"com.github.claude-critter";

/** Seconds "Done!" stays up before falling back to "Ready". */
static const NSTimeInterval kDoneHold = 12;

/** A finished turn at least this long earns confetti. */
static const NSTimeInterval kPartyAfter = 300;

@interface NSTouchBarItem (Private)
+ (void)addSystemTrayItem:(NSTouchBarItem *)item;
@end
@interface NSTouchBar (Private)
+ (void)presentSystemModalTouchBar:(NSTouchBar *)bar systemTrayItemIdentifier:(NSString *)identifier;
+ (void)minimizeSystemModalTouchBar:(NSTouchBar *)bar;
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
@property BOOL grooving;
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
                : self.sleepy           ? (sin(t * 1.2) + 1) * 0.25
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
    if (self.grooving) [self drawHeadphones];
    if (self.hat) [self drawHat];
    if (idle == IdleWave) [self drawWaveAt:t];
    if (self.sweaty) [self drawSweatAt:t];
    [NSGraphicsContext restoreGraphicsState];

    [self drawMarkAt:t];
    if (mood == MoodThinking && self.prop) [self drawPropAt:t];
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

/** A thin rounded track around the critter, filled clockwise from the top by context use. */
- (void)drawRing {
    NSRect r = NSInsetRect(self.bounds, 1, 1);
    CGFloat radius = 7;
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:NSMakePoint(NSMidX(r), NSMaxY(r))];
    [path appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(r), NSMaxY(r)) toPoint:NSMakePoint(NSMaxX(r), NSMinY(r)) radius:radius];
    [path appendBezierPathWithArcFromPoint:NSMakePoint(NSMaxX(r), NSMinY(r)) toPoint:NSMakePoint(NSMinX(r), NSMinY(r)) radius:radius];
    [path appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(r), NSMinY(r)) toPoint:NSMakePoint(NSMinX(r), NSMaxY(r)) radius:radius];
    [path appendBezierPathWithArcFromPoint:NSMakePoint(NSMinX(r), NSMaxY(r)) toPoint:NSMakePoint(NSMidX(r), NSMaxY(r)) radius:radius];
    [path lineToPoint:NSMakePoint(NSMidX(r), NSMaxY(r))];
    path.lineWidth = 1.5;
    path.lineCapStyle = NSLineCapStyleRound;
    [[NSColor colorWithWhite:1 alpha:0.12] setStroke];
    [path stroke];
    if (self.ring <= 0) return;
    CGFloat length = 2 * (r.size.width + r.size.height) - (8 - 2 * M_PI) * radius;
    CGFloat dash[2] = {length * MIN(1, self.ring), length};
    [path setLineDash:dash count:2 phase:0];
    [(self.ringColor ?: NSColor.whiteColor) setStroke];
    [path stroke];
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
    BOOL calm = self.mood != MoodNeedsYou && self.mood != MoodDone && !self.panicked;
    BOOL blink = calm && (self.sleepy || idle == IdleYawn || fmod(t, 3.7) < 0.14);
    CGFloat eyeRow = 5 - _eyeLift;
    for (CGFloat eye = 4; eye <= 10; eye += 6) {
        CGFloat x = eye + look;
        [ink setFill];
        if (self.mood == MoodDone) {
            [self pixelAt:x - 0.5 row:5]; [self pixelAt:x + 0.5 row:4]; [self pixelAt:x + 1.5 row:5];
        } else if (blink) {
            [self pixelAt:x row:eyeRow]; [self pixelAt:x + 1 row:eyeRow];
        } else {
            [self pixelAt:x + 1 row:eyeRow - 1]; [self pixelAt:x row:eyeRow]; [self pixelAt:x + 1 row:eyeRow];
            [NSColor.whiteColor setFill];
            [self pixelAt:x row:eyeRow - 1];
        }
    }
    [ink setFill];
    if (self.mood == MoodDone) {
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

/** Five pixel bars beside the song that bounce while it plays and rest low when paused. */
@interface Equalizer : NSView
@property BOOL playing;
@property NSTimeInterval t;
@end

@implementation Equalizer
- (NSSize)intrinsicContentSize { return NSMakeSize(17, 14); }
- (void)drawRect:(NSRect)dirty {
    for (int i = 0; i < 5; i++) {
        CGFloat level = self.playing ? 0.35 + 0.65 * fabs(sin(self.t * (3.1 + i * 0.9) + i * 1.7)) : 0.2;
        CGFloat h = MAX(2, round(level * 6) * 2);
        [(i % 2 ? cream(0.9) : coral(1)) setFill];
        NSRectFill(NSMakeRect(i * 3.5, 1, 2, h));
    }
}
@end

/** The Touch Bar's now-playing chip: the bouncing equalizer and the song title on a coral pill. Tap to open the controls. */
@interface MusicChip : NSView
@property Equalizer *equalizer;
@property NSTextField *title;
@end

@implementation MusicChip

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 8;
    self.layer.backgroundColor = coral(0.16).CGColor;
    self.equalizer = [Equalizer new];
    self.title = [NSTextField labelWithString:@""];
    self.title.font = systemFont(11, NSFontWeightSemibold);
    self.title.textColor = cream(1);
    self.title.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.title.widthAnchor constraintLessThanOrEqualToConstant:96].active = YES;
    NSStackView *row = [NSStackView stackViewWithViews:@[self.equalizer, self.title]];
    row.spacing = 7;
    row.edgeInsets = NSEdgeInsetsMake(0, 10, 0, 10);
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [row.centerYAnchor constraintEqualToAnchor:self.centerYAnchor], [self.heightAnchor constraintEqualToConstant:30]]];
    return self;
}

@end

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

- (NSSize)intrinsicContentSize { return NSMakeSize(150, 16); }

- (void)drawRect:(NSRect)dirty {
    const CGFloat block = 3, gap = 1.5, height = 5;
    CGFloat y = (self.bounds.size.height - height) / 2, width = self.bounds.size.width - 6;
    NSInteger count = (NSInteger)(width / (block + gap));
    NSInteger filled = (NSInteger)round(MAX(0, MIN(1, self.fraction)) * count);
    for (NSInteger i = 0; i < count; i++) {
        CGFloat shade = count > 1 ? (CGFloat)i / (count - 1) : 0;
        [(i < filled ? [coral(1) blendedColorWithFraction:shade * 0.35 ofColor:cream(1)] : [NSColor colorWithWhite:1 alpha:0.14]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(3 + i * (block + gap), y, block, height) xRadius:1 yRadius:1] fill];
    }
    CGFloat headX = 3 + MIN(filled, count - 1) * (block + gap) - 1.5;
    NSRect head = NSMakeRect(headX, y - 2.5, block + 3, height + 5);
    [cream(1) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:head xRadius:2 yRadius:2] fill];
    [coral(1) setStroke];
    NSBezierPath *ring = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(head, 0.5, 0.5) xRadius:2 yRadius:2];
    ring.lineWidth = 1;
    [ring stroke];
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

static NSDictionary *readJSON(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [obj isKindOfClass:NSDictionary.class] ? obj : @{};
}




/** A stat tile in the menu bar card: a small caption over a big value on a faint rounded plate, with an optional bar. */
@interface Tile : NSView
@property NSTextField *caption, *value;
@property Bar *bar;
@end

@implementation Tile

- (instancetype)initWithBar:(BOOL)withBar {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 10;
    self.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.06].CGColor;
    self.caption = label(systemFont(9, NSFontWeightSemibold), dimText());
    self.value = label(numberFont(15, NSFontWeightBold), NSColor.whiteColor);
    NSMutableArray *views = [NSMutableArray arrayWithObjects:self.caption, self.value, nil];
    if (withBar) {
        self.bar = [Bar new];
        [views addObject:self.bar];
    }
    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 3;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
        [stack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.widthAnchor constraintEqualToConstant:136], [self.heightAnchor constraintEqualToConstant:62]]];
    if (withBar) [self.bar.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return self;
}

@end

/**
 * One rendering of the focused session, wired to the app's actions: the Touch Bar's full-width row, or the hero card
 * at the top of the menu bar popover. The app owns the state and pushes the same values into both.
 */
@interface Panel : NSObject
@property BOOL card;
@property Tile *tileModel, *tileContext, *tileCost, *tileLines, *tileCache, *tileLimit;
@property NSButton *playPause;
@property MusicChip *musicChip;
@property NSStackView *mediaStrip;
@property NSTextField *song, *songTime;
@property PixelSeek *seek;
@property Equalizer *equalizer;
@property Critter *critter;
@property Confetti *confetti;
@property NSTextField *thread, *title, *subtitle, *modelCaption, *model, *context, *rollCaption, *rollValue;
@property Bar *bar;
@property NSStackView *info, *stats, *askControls;
@property HoldButton *allow;
@property NSView *root;
- (instancetype)initAsCard:(BOOL)card target:(id)target;
@end

@implementation Panel

- (void)onTap:(NSView *)view target:(id)target action:(SEL)action {
    NSClickGestureRecognizer *tap = [[NSClickGestureRecognizer alloc] initWithTarget:target action:action];
    tap.allowedTouchTypes = NSTouchTypeMaskDirect;
    [view addGestureRecognizer:tap];
}

- (instancetype)initAsCard:(BOOL)card target:(id)target {
    if (!(self = [super init])) return nil;
    self.card = card;
    const CGFloat k = 1;
    self.critter = [Critter new];
    self.critter.scale = card ? 2.4 : 1;
    self.confetti = [Confetti new];
    self.thread = label(systemFont(card ? 10 : 8, NSFontWeightSemibold), rgb(0xF6B094, 0.9));
    self.title = label(systemFont(card ? 22 : 14, NSFontWeightBold), NSColor.whiteColor);
    self.subtitle = label(numberFont(card ? 13 : 12, NSFontWeightMedium), dimText());
    self.subtitle.usesSingleLineMode = NO;
    self.subtitle.lineBreakMode = NSLineBreakByWordWrapping;
    self.subtitle.cell.truncatesLastVisibleLine = YES;
    self.modelCaption = label(systemFont(8 * k, NSFontWeightSemibold), dimText());
    self.model = label(systemFont(12 * k, NSFontWeightBold), rgb(0x87BFFF, 1));
    self.context = label(numberFont(12 * k, NSFontWeightBold), NSColor.whiteColor);
    self.rollCaption = label(systemFont(8 * k, NSFontWeightSemibold), dimText());
    self.rollValue = label(numberFont(12 * k, NSFontWeightBold), NSColor.whiteColor);
    [self.rollValue.widthAnchor constraintGreaterThanOrEqualToConstant:64].active = YES;
    [self.thread.widthAnchor constraintLessThanOrEqualToConstant:card ? 280 : 200].active = YES;
    self.bar = [Bar new];

    [self onTap:self.thread target:target action:@selector(cycleSession)];
    [self onTap:self.critter target:target action:@selector(cycleSession)];
    [self onTap:self.title target:target action:@selector(jumpToTerminal)];
    [self onTap:self.subtitle target:target action:@selector(subtitleTapped)];

    NSStackView *ctxRow = [NSStackView stackViewWithViews:@[self.bar, self.context]];
    ctxRow.spacing = 6;
    NSTextField *ctxCaption = label(systemFont(8 * k, NSFontWeightSemibold), dimText());
    ctxCaption.stringValue = @"CONTEXT";
    self.stats = [NSStackView stackViewWithViews:@[column(self.modelCaption, self.model), column(ctxCaption, ctxRow), column(self.rollCaption, self.rollValue)]];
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

    NSPanGestureRecognizer *swipe = [[NSPanGestureRecognizer alloc] initWithTarget:target action:@selector(swiped:)];
    swipe.allowedTouchTypes = NSTouchTypeMaskDirect;
    [self.title setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.subtitle setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 1 forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSView *content = card ? [self cardLayout] : [self rowLayout];
    [self.info addGestureRecognizer:swipe];
    self.root = [NSView new];
    for (NSView *v in @[content, self.confetti]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.root addSubview:v];
        [NSLayoutConstraint activateConstraints:@[
            [v.leadingAnchor constraintEqualToAnchor:self.root.leadingAnchor], [v.trailingAnchor constraintEqualToAnchor:self.root.trailingAnchor],
            [v.topAnchor constraintEqualToAnchor:self.root.topAnchor], [v.bottomAnchor constraintEqualToAnchor:self.root.bottomAnchor]]];
    }
    return self;
}

static NSButton *symbolButton(NSString *symbol, NSString *label, id target, SEL action) {
    NSButton *b = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:label] target:target action:action];
    b.toolTip = label;
    return b;
}

/**
 * Music controls: a ♪ button that opens a strip with the song, previous / play-pause / next, and a seek slider with
 * elapsed and total time. On the Touch Bar the strip replaces the stats while open; in the card it is always shown.
 */
- (void)buildMediaWithTarget:(id)target {
    self.musicChip = [MusicChip new];
    self.musicChip.hidden = YES;
    [self onTap:self.musicChip target:target action:@selector(toggleMedia)];

    self.equalizer = [Equalizer new];
    self.song = label(systemFont(self.card ? 12 : 11, NSFontWeightSemibold), NSColor.whiteColor);
    [self.song.widthAnchor constraintLessThanOrEqualToConstant:self.card ? 300 : 190].active = YES;
    if (!self.card) [self.song.widthAnchor constraintGreaterThanOrEqualToConstant:110].active = YES;
    NSStackView *nowPlaying = [NSStackView stackViewWithViews:@[self.equalizer, self.song]];
    nowPlaying.spacing = 7;

    NSButton *previous = symbolButton(@"backward.fill", @"Previous track", target, @selector(mediaPrevious));
    NSButton *next = symbolButton(@"forward.fill", @"Next track", target, @selector(mediaNext));
    for (NSButton *b in @[previous, next]) {
        b.bordered = NO;
        b.contentTintColor = cream(0.9);
    }
    self.playPause = symbolButton(@"play.fill", @"Play or pause", target, @selector(mediaPlayPause));
    self.playPause.bezelColor = coral(1);
    self.playPause.contentTintColor = NSColor.whiteColor;
    if (self.card) self.playPause.bezelStyle = NSBezelStyleCircular;

    self.seek = [PixelSeek new];
    __weak id weakTarget = target;
    self.seek.onSeek = ^(CGFloat fraction) { [weakTarget performSelector:@selector(seekToFraction:) withObject:@(fraction)]; };
    self.songTime = label(numberFont(10, NSFontWeightMedium), cream(0.6));
    [self.songTime setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *controls = [NSStackView stackViewWithViews:@[previous, self.playPause, next]];
    controls.spacing = self.card ? 4 : 2;
    for (NSButton *b in controls.arrangedSubviews) [b.widthAnchor constraintEqualToConstant:self.card ? 30 : 42].active = YES;
    NSStackView *timeline = [NSStackView stackViewWithViews:@[self.seek, self.songTime]];
    timeline.spacing = 8;

    if (self.card) {
        NSStackView *row = [NSStackView stackViewWithViews:@[controls, timeline]];
        row.spacing = 10;
        self.mediaStrip = [NSStackView stackViewWithViews:@[nowPlaying, row]];
        self.mediaStrip.orientation = NSUserInterfaceLayoutOrientationVertical;
        self.mediaStrip.alignment = NSLayoutAttributeLeading;
        self.mediaStrip.spacing = 6;
        self.mediaStrip.edgeInsets = NSEdgeInsetsMake(10, 12, 10, 12);
    } else {
        NSButton *close = symbolButton(@"xmark", @"Close music controls", target, @selector(toggleMedia));
        close.bordered = NO;
        close.contentTintColor = cream(0.45);
        [close.widthAnchor constraintEqualToConstant:30].active = YES;
        self.mediaStrip = [NSStackView stackViewWithViews:@[nowPlaying, controls, timeline, close]];
        self.mediaStrip.spacing = 10;
        self.mediaStrip.edgeInsets = NSEdgeInsetsMake(0, 10, 0, 4);
    }
    self.mediaStrip.wantsLayer = YES;
    self.mediaStrip.layer.cornerRadius = self.card ? 12 : 8;
    self.mediaStrip.layer.backgroundColor = coral(self.card ? 0.10 : 0.12).CGColor;
    self.mediaStrip.hidden = YES;
}

/** The Touch Bar: critter, status, then stats or the controls that replace them, in one 30-point row. */
- (NSView *)rowLayout {
    self.info = [NSStackView stackViewWithViews:@[column(self.thread, self.title), self.subtitle]];
    self.info.spacing = 12;
    NSStackView *row = [NSStackView stackViewWithViews:@[self.critter, self.info, [NSView new], self.stats, self.musicChip, self.mediaStrip, self.askControls]];
    row.spacing = 12;
    [row setCustomSpacing:18 afterView:self.info];
    return row;
}

/** The menu bar hero: a big critter beside the status, permission buttons when waiting, then a grid of stat tiles. */
- (NSView *)cardLayout {
    NSStackView *text = [NSStackView stackViewWithViews:@[self.thread, self.title, self.subtitle]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 3;
    [self.subtitle.widthAnchor constraintEqualToConstant:270].active = YES;
    [self.title.widthAnchor constraintLessThanOrEqualToConstant:270].active = YES;
    self.info = [NSStackView stackViewWithViews:@[self.critter, text]];
    self.info.spacing = 16;
    self.info.alignment = NSLayoutAttributeCenterY;
    self.tileModel = [[Tile alloc] initWithBar:NO];
    self.tileContext = [[Tile alloc] initWithBar:YES];
    self.tileCost = [[Tile alloc] initWithBar:NO];
    self.tileLines = [[Tile alloc] initWithBar:NO];
    self.tileCache = [[Tile alloc] initWithBar:NO];
    self.tileLimit = [[Tile alloc] initWithBar:NO];
    self.tileContext.caption.stringValue = @"CONTEXT";
    self.tileCost.caption.stringValue = @"COST";
    self.tileLines.caption.stringValue = @"LINES";
    self.tileCache.caption.stringValue = @"CACHE";
    self.tileLimit.caption.stringValue = @"SESSION";
    NSGridView *grid = [NSGridView gridViewWithViews:@[@[self.tileModel, self.tileContext, self.tileCost],
                                                       @[self.tileLines, self.tileCache, self.tileLimit]]];
    grid.rowSpacing = 8;
    grid.columnSpacing = 8;
    grid.rowAlignment = NSGridRowAlignmentNone;
    for (NSInteger i = 0; i < 2; i++) [grid rowAtIndex:i].yPlacement = NSGridCellPlacementCenter;
    self.stats = [NSStackView stackViewWithViews:@[grid]];
    NSStackView *card = [NSStackView stackViewWithViews:@[self.info, self.askControls, self.mediaStrip, self.stats]];
    card.orientation = NSUserInterfaceLayoutOrientationVertical;
    card.alignment = NSLayoutAttributeLeading;
    card.spacing = 14;
    [self.mediaStrip.widthAnchor constraintEqualToConstant:424].active = YES;
    return card;
}

- (CGFloat)subtitleWidth:(BOOL)expanded { return self.card ? 270 : expanded ? 720 : 250; }

@end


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
    self.resets.stringValue = left <= 0 ? @"" : left < 86400 ? [@"resets in " stringByAppendingString:countdown(resets)]
                                                             : [NSString stringWithFormat:@"resets in %.0fd %.0fh", floor(left / 86400), fmod(floor(left / 3600), 24)];
}

@end

/**
 * A row of dots, one per session, in each session's colour: pulsing while it works, blinking red when it needs you,
 * gold when it just finished, hollow when idle. The focused session's dot sits on a small underline.
 */
@interface SessionDots : NSView
@property NSArray<NSDictionary *> *dots;
@property CGFloat size;
@property NSTimeInterval t;
@end

@implementation SessionDots

- (NSSize)intrinsicContentSize {
    CGFloat d = self.size ?: 6;
    return NSMakeSize(MAX(1, self.dots.count) * d * 1.7 - d * 0.7, d + 5);
}

- (NSView *)hitTest:(NSPoint)point { return nil; }

- (void)drawRect:(NSRect)dirty {
    CGFloat d = self.size ?: 6, y = self.bounds.size.height - d - 1;
    [self.dots enumerateObjectsUsingBlock:^(NSDictionary *dot, NSUInteger i, BOOL *stop) {
        NSRect box = NSMakeRect(i * d * 1.7, y, d, d);
        NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(box, 0.6, 0.6)];
        NSColor *hue = dot[@"hue"];
        switch ([dot[@"mood"] integerValue]) {
            case MoodNeedsYou: [rgb(0xFF5F5F, fmod(self.t, 1) < 0.6 ? 1 : 0.35) setFill]; [circle fill]; break;
            case MoodThinking: [[hue colorWithAlphaComponent:0.55 + 0.45 * sin(self.t * 4 + i)] setFill]; [circle fill]; break;
            case MoodDone: [rgb(0xFFD75F, 1) setFill]; [circle fill]; break;
            default:
                [[hue colorWithAlphaComponent:0.85] setStroke];
                circle.lineWidth = 1.2;
                [circle stroke];
        }
        if (![dot[@"focused"] boolValue]) return;
        [[NSColor colorWithWhite:1 alpha:0.7] setFill];
        NSRectFill(NSMakeRect(NSMinX(box) + d * 0.15, 0, d * 0.7, 1.2));
    }];
}

@end

/**
 * What sits in the menu bar: the critter with its context ring, the state in words with elapsed time ("Noodling… 1:45"),
 * a pulsing red pill for Needs you or a gold one for Done!, and a dot per open session.
 */
@interface MenuBarView : NSView
@property Critter *critter;
@property NSTextField *title, *time;
@property NSStackView *text;
@property SessionDots *dots;
@property NSColor *pill;
@property NSTimeInterval t;
@end

@implementation MenuBarView

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.critter = [Critter new];
    self.critter.scale = 0.7;
    self.critter.showsRing = YES;
    self.critter.clickThrough = YES;
    self.title = label(systemFont(12, NSFontWeightSemibold), NSColor.labelColor);
    self.time = label(numberFont(11, NSFontWeightMedium), NSColor.secondaryLabelColor);
    self.text = [NSStackView stackViewWithViews:@[self.title, self.time]];
    self.text.spacing = 5;
    self.text.edgeInsets = NSEdgeInsetsMake(0, 6, 0, 6);
    self.dots = [SessionDots new];
    self.dots.size = 6;
    NSStackView *row = [NSStackView stackViewWithViews:@[self.critter, self.text, self.dots]];
    row.spacing = 3;
    row.edgeInsets = NSEdgeInsetsMake(0, 1, 0, 5);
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

@end

/** One unfocused session in the menu bar list: its critter, name, what it is doing, context and cost. Click to focus it, ↗ to jump to it. */
@interface SessionRow : NSView
@property NSString *sid;
@property Critter *critter;
@property NSTextField *name, *doing, *percent, *cost;
@property Bar *bar;
@property (copy) void (^onClick)(void);
- (instancetype)initWithSid:(NSString *)sid target:(id)target;
- (void)showSession:(NSDictionary *)s stats:(NSDictionary *)j;
@end

@implementation SessionRow

- (instancetype)initWithSid:(NSString *)sid target:(id)target {
    if (!(self = [super initWithFrame:NSZeroRect])) return nil;
    self.sid = sid;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 9;
    self.critter = [Critter new];
    self.critter.scale = 0.75;
    self.critter.clickThrough = YES;
    self.critter.hue = sessionHue(sid);
    self.name = label(systemFont(12, NSFontWeightSemibold), NSColor.whiteColor);
    self.doing = label(numberFont(11, NSFontWeightRegular), dimText());
    self.percent = label(numberFont(11, NSFontWeightSemibold), NSColor.whiteColor);
    self.cost = label(numberFont(11, NSFontWeightRegular), rgb(0xF6C177, 1));
    self.bar = [Bar new];
    for (NSTextField *f in @[self.name, self.doing])
        [f setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *text = [NSStackView stackViewWithViews:@[self.name, self.doing]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 0;
    NSStackView *meter = [NSStackView stackViewWithViews:@[self.bar, self.percent]];
    meter.spacing = 5;
    NSStackView *numbers = [NSStackView stackViewWithViews:@[meter, self.cost]];
    numbers.orientation = NSUserInterfaceLayoutOrientationVertical;
    numbers.alignment = NSLayoutAttributeTrailing;
    numbers.spacing = 1;
    [numbers setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSButton *jump = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"arrow.up.forward.square" accessibilityDescription:@"Open terminal"]
                                        target:target action:@selector(jumpFromRow:)];
    jump.identifier = sid;
    jump.bordered = NO;
    jump.contentTintColor = dimText();
    jump.toolTip = @"Open this session's terminal";
    NSStackView *line = [NSStackView stackViewWithViews:@[self.critter, text, [NSView new], numbers, jump]];
    line.spacing = 9;
    line.edgeInsets = NSEdgeInsetsMake(4, 6, 4, 8);
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:line];
    [NSLayoutConstraint activateConstraints:@[
        [line.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [line.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [line.topAnchor constraintEqualToAnchor:self.topAnchor], [line.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]]];
    return self;
}

- (void)showSession:(NSDictionary *)s stats:(NSDictionary *)j {
    double now = NSDate.date.timeIntervalSince1970, t = [s[@"t"] doubleValue];
    NSDictionary *d = describeSession(s, [s[@"e"] isEqual:@"Stop"] ? [@"Finished " stringByAppendingFormat:@"%@ ago", ago(now - t)]
                                                                   : [@"Idle " stringByAppendingString:ago(now - t)]);
    Mood mood = [d[@"mood"] integerValue];
    self.critter.mood = mood;
    self.critter.prop = d[@"prop"];
    self.name.stringValue = j[@"session_name"] ?: [s[@"cwd"] lastPathComponent] ?: @"Claude";
    NSString *doing = d[@"sub"];
    NSDate *turn = turnStartOf(s);
    if (mood == MoodThinking && turn) doing = [doing stringByAppendingFormat:@" · %@", ago(-turn.timeIntervalSinceNow)];
    self.doing.stringValue = doing;
    self.doing.textColor = mood == MoodNeedsYou ? rgb(0xFF8A80, 1) : dimText();
    double context = [[j valueForKeyPath:@"context_window.used_percentage"] doubleValue];
    BOOL hasStats = j[@"context_window"] != nil;
    self.bar.fraction = context / 100;
    self.bar.color = self.percent.textColor = ramp(context);
    self.bar.needsDisplay = YES;
    self.bar.hidden = !hasStats;
    self.percent.stringValue = hasStats ? [NSString stringWithFormat:@"%.0f%%", context] : @"";
    NSNumber *cost = [j valueForKeyPath:@"cost.total_cost_usd"];
    self.cost.stringValue = cost ? [NSString stringWithFormat:@"$%.2f", cost.doubleValue] : @"";
    self.layer.backgroundColor = (mood == MoodNeedsYou ? rgb(0xFF5F5F, 0.12) : [NSColor colorWithWhite:1 alpha:0.035]).CGColor;
}

- (void)mouseDown:(NSEvent *)event {}
- (void)mouseUp:(NSEvent *)event { if (self.onClick) self.onClick(); }

@end

@interface App : NSObject <NSApplicationDelegate, NSTouchBarDelegate>
@property Critter *stripCritter;
@property Panel *bar, *card;
@property NSStackView *list, *rowsStack, *others;
@property NSTextField *summary, *footnote;
@property LimitMeter *fiveHour, *sevenDay;
@property NSStackView *meters;
@property MenuBarView *menuView;
@property SessionDots *pageDots;
@property NSStackView *pager;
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
@property BOOL pinned;
@property NSDictionary *nowPlaying, *player;
@property BOOL mediaOpen;
@property NSTimeInterval mediaTouchedAt, playerPolledAt;
@end

@implementation App

- (NSArray<Panel *> *)panels { return @[self.bar, self.card]; }

- (NSArray<Critter *> *)critters {
    NSMutableArray *all = [NSMutableArray arrayWithObjects:self.stripCritter, self.bar.critter, self.card.critter, nil];
    if (self.menuView) [all addObject:self.menuView.critter];
    return all;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    self.handledEvents = [NSMutableSet new];
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"keepAwake": @YES}];
    [self listenForMusic];
    self.bar = [[Panel alloc] initAsCard:NO target:self];
    self.card = [[Panel alloc] initAsCard:YES target:self];
    [self setUpTouchBar];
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

    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"pinBar": @YES}];
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"pinBar"]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self pin]; });
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    for (NSNotificationName name in @[NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification])
        [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (self.pinned) [self pin];
        }];
}

/** The menu bar item and its popover: the focused session as a hero card, stat tiles, then every other session. */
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

    NSButton *(^arrow)(NSString *, SEL) = ^(NSString *symbol, SEL action) {
        NSButton *b = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] target:self action:action];
        b.bordered = NO;
        b.contentTintColor = dimText();
        return b;
    };
    self.pageDots = [SessionDots new];
    self.pageDots.size = 7;
    self.summary = label(systemFont(11, NSFontWeightMedium), dimText());
    self.pager = [NSStackView stackViewWithViews:@[arrow(@"chevron.left", @selector(previousSession)), self.pageDots,
                                                  arrow(@"chevron.right", @selector(cycleSession))]];
    self.pager.spacing = 8;
    NSStackView *header = [NSStackView stackViewWithViews:@[self.pager, [NSView new], self.summary]];
    header.spacing = 8;
    NSBox *rule = [NSBox new];
    rule.boxType = NSBoxSeparator;
    NSTextField *othersCaption = label(systemFont(9, NSFontWeightSemibold), dimText());
    othersCaption.stringValue = @"OTHER SESSIONS";
    self.rowsStack = [NSStackView stackViewWithViews:@[]];
    self.rowsStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.rowsStack.spacing = 4;
    self.others = [NSStackView stackViewWithViews:@[rule, othersCaption, self.rowsStack]];
    self.others.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.others.alignment = NSLayoutAttributeLeading;
    self.others.spacing = 8;
    self.fiveHour = [[LimitMeter alloc] initWithCaption:@"5H"];
    self.sevenDay = [[LimitMeter alloc] initWithCaption:@"7D"];
    self.meters = [NSStackView stackViewWithViews:@[self.fiveHour, self.sevenDay]];
    self.meters.distribution = NSStackViewDistributionFillEqually;
    self.meters.spacing = 16;
    self.footnote = label(systemFont(11, NSFontWeightRegular), dimText());
    NSBox *footRule = [NSBox new];
    footRule.boxType = NSBoxSeparator;
    NSStackView *footer = [NSStackView stackViewWithViews:@[footRule, self.meters, self.footnote]];
    footer.orientation = NSUserInterfaceLayoutOrientationVertical;
    footer.alignment = NSLayoutAttributeLeading;
    footer.spacing = 10;
    self.list = [NSStackView stackViewWithViews:@[header, self.card.root, self.others, footer]];
    self.list.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.list.alignment = NSLayoutAttributeLeading;
    self.list.spacing = 14;
    self.list.edgeInsets = NSEdgeInsetsMake(14, 16, 14, 16);
    [self.list.widthAnchor constraintEqualToConstant:456].active = YES;
    for (NSView *v in @[header, self.others, footer]) [v.widthAnchor constraintEqualToAnchor:self.list.widthAnchor constant:-32].active = YES;
    for (NSView *v in @[footRule, self.meters]) [v.widthAnchor constraintEqualToAnchor:footer.widthAnchor].active = YES;
    for (NSView *v in @[rule, self.rowsStack]) [v.widthAnchor constraintEqualToAnchor:self.others.widthAnchor].active = YES;

    NSViewController *controller = [NSViewController new];
    controller.view = self.list;
    self.popover = [NSPopover new];
    self.popover.contentViewController = controller;
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
}

- (void)togglePopover {
    if (self.popover.shown) { [self.popover performClose:nil]; return; }
    [NSApp activateIgnoringOtherApps:YES];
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
    if (!busy || now - lastNudge < 20 || ![NSUserDefaults.standardUserDefaults boolForKey:@"keepAwake"]) return;
    lastNudge = now;
    IOPMAssertionID assertion;
    IOPMAssertionDeclareUserActivity(CFSTR("Claude Code is working"), kIOPMUserActiveLocal, &assertion);
}

/** One dot per session, in a stable order so they don't shuffle as sessions take turns being busy. */
- (NSArray<NSDictionary *> *)sessionDots {
    NSArray *bySid = [self.sessions sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"sid"] compare:b[@"sid"]]; }];
    NSMutableArray *dots = [NSMutableArray new];
    for (NSDictionary *s in bySid)
        [dots addObject:@{@"hue": sessionHue(s[@"sid"]), @"mood": describeSession(s, @"")[@"mood"], @"focused": @([s[@"sid"] isEqual:self.chosen[@"sid"]])}];
    return dots;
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
    NSDate *turn = self.turnStart;
    NSString *title = @"", *time = @"";
    NSColor *pill = nil, *ink = NSColor.labelColor;
    if (waiting) {
        title = waiting > 1 ? [NSString stringWithFormat:@"%lu need you", waiting] : @"Needs you";
        pill = rgb(0xE5484D, 1);
        ink = NSColor.whiteColor;
    } else if (self.mood == MoodThinking) {
        title = self.bar.title.stringValue;
        if (turn) time = clockTime(-turn.timeIntervalSinceNow);
    } else if (self.mood == MoodDone) {
        title = @"Done!";
        pill = rgb(0xFFD75F, 0.28);
    } else if (self.nowPlaying) {
        NSString *song = self.nowPlaying[@"title"];
        title = [@"♪ " stringByAppendingString:song.length > 24 ? [[song substringToIndex:23] stringByAppendingString:@"…"] : song];
        ink = NSColor.secondaryLabelColor;
    }
    if (![m.title.stringValue isEqualToString:title] && title.length) slideIn(m.text, 0, -6);
    m.title.stringValue = title;
    m.title.textColor = ink;
    m.time.stringValue = time;
    m.time.textColor = pill && waiting ? [NSColor colorWithWhite:1 alpha:0.8] : NSColor.secondaryLabelColor;
    m.time.hidden = !time.length;
    m.text.hidden = !title.length;
    m.pill = pill;
    m.dots.dots = self.sessions.count > 1 ? [self sessionDots] : @[];
    m.dots.hidden = self.sessions.count < 2;
    [m.dots invalidateIntrinsicContentSize];
    [m layoutSubtreeIfNeeded];
    CGFloat width = ceil(m.fittingSize.width);
    if (fabs(self.statusItem.length - width) > 0.5) self.statusItem.length = width;
    if (!self.popover.shown) return;

    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    if (waiting) [parts addObject:[NSString stringWithFormat:@"%lu need%@ you", waiting, waiting == 1 ? @"s" : @""]];
    if (working) [parts addObject:[NSString stringWithFormat:@"%lu working", working]];
    [parts addObject:[NSString stringWithFormat:@"%lu open", self.sessions.count]];
    self.summary.stringValue = [parts componentsJoinedByString:@" · "];
    self.pageDots.dots = [self sessionDots];
    self.pager.hidden = self.sessions.count < 2;
    [self.pageDots invalidateIntrinsicContentSize];

    NSArray<NSDictionary *> *ordered = [self.sessions sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ua = urgency(a), ub = urgency(b);
        return ua != ub ? (ua < ub ? NSOrderedAscending : NSOrderedDescending) : [b[@"t"] compare:a[@"t"]];
    }];
    NSMutableArray<NSView *> *views = [NSMutableArray new];
    NSDictionary *anyStats = self.chosenStats[@"rate_limits"] ? self.chosenStats : nil;
    for (NSDictionary *s in ordered) {
        if ([s[@"sid"] isEqual:self.chosen[@"sid"]]) continue;
        SessionRow *row = self.rows[s[@"sid"]];
        if (!row) {
            row = [[SessionRow alloc] initWithSid:s[@"sid"] target:self];
            __weak App *weakSelf = self;
            NSString *sid = s[@"sid"];
            row.onClick = ^{ [weakSelf focusSid:sid]; };
            self.rows[s[@"sid"]] = row;
        }
        NSDictionary *stats = readJSON([sessionDir() stringByAppendingFormat:@"/%@.status.json", s[@"sid"]]);
        if (!anyStats && stats[@"rate_limits"]) anyStats = stats;
        [row showSession:s stats:stats];
        [views addObject:row];
    }
    for (NSString *sid in self.rows.allKeys)
        if (![[ordered valueForKey:@"sid"] containsObject:sid]) [self.rows removeObjectForKey:sid];
    [self.rowsStack setViews:views inGravity:NSStackViewGravityTop];
    for (NSView *v in views) [v.widthAnchor constraintEqualToAnchor:self.rowsStack.widthAnchor].active = YES;
    self.others.hidden = !views.count;
    [self.fiveHour showLimit:[anyStats valueForKeyPath:@"rate_limits.five_hour"]];
    [self.sevenDay showLimit:[anyStats valueForKeyPath:@"rate_limits.seven_day"]];
    BOOL hasLimits = !self.fiveHour.hidden || !self.sevenDay.hidden;
    self.meters.hidden = !hasLimits;
    self.footnote.stringValue = !self.sessions.count ? @"No Claude sessions yet. Start one in a terminal and it appears here."
                                                     : @"Usage limits appear after the next reply.";
    self.footnote.hidden = hasLimits && self.sessions.count;
    [self fitPopover];
}

- (NSDictionary *)sessionWithSid:(NSString *)sid {
    for (NSDictionary *s in self.sessions) if ([s[@"sid"] isEqual:sid]) return s;
    return nil;
}

/** Brings a session into the hero card, sliding it in from the right. */
- (void)focusSid:(NSString *)sid {
    self.manualSid = sid;
    self.swipeDirection = 1;
    [self refresh];
}

- (void)previousSession { [self stepSession:-1]; }

- (void)jumpFromRow:(NSButton *)sender {
    NSDictionary *s = [self sessionWithSid:sender.identifier];
    if (!s) return;
    [self.popover performClose:nil];
    [self jumpToSession:s stats:readJSON([sessionDir() stringByAppendingFormat:@"/%@.status.json", sender.identifier])];
}

- (NSTouchBarItem *)touchBar:(NSTouchBar *)bar makeItemForIdentifier:(NSTouchBarItemIdentifier)identifier {
    NSCustomTouchBarItem *full = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
    full.view = self.bar.root;
    return full;
}

- (void)frame {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (Critter *c in self.critters) {
        c.t = now;
        c.needsDisplay = YES;
    }
    for (Panel *p in self.panels) {
        [p.confetti stepTo:now];
        [p.allow stepTo:now];
        if (!p.mediaStrip.hidden) {
            p.equalizer.t = now;
            p.equalizer.needsDisplay = YES;
        }
        if (!p.musicChip.hidden) {
            p.musicChip.equalizer.t = now;
            p.musicChip.equalizer.needsDisplay = YES;
        }
    }
    if (self.menuView) {
        self.menuView.dots.t = now;
        self.menuView.dots.needsDisplay = YES;
        if (self.menuView.pill) self.menuView.needsDisplay = YES;
    }
    if (self.popover.shown) {
        self.pageDots.t = now;
        self.pageDots.needsDisplay = YES;
        for (SessionRow *row in self.rows.allValues) {
            row.critter.t = now;
            row.critter.needsDisplay = YES;
        }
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
    BOOL pickedInPopover = manual != NSNotFound && self.popover.shown;
    NSUInteger pick = pickedInPopover ? manual : waiting != NSNotFound ? waiting : manual != NSNotFound ? manual : 0;
    NSDictionary *chosen = live.count ? live[pick] : @{};
    NSDictionary *stats = chosen[@"sid"] ? readJSON([sessionDir() stringByAppendingFormat:@"/%@.status.json", chosen[@"sid"]]) : @{};
    self.chosen = chosen;
    self.chosenStats = stats;

    NSColor *hue = sessionHue(chosen[@"sid"] ?: @"");
    for (Critter *c in self.critters) c.hue = hue;
    NSString *name = stats[@"session_name"] ?: [chosen[@"cwd"] lastPathComponent] ?: @"Claude";
    name = name.uppercaseString;
    if (self.manualSid) name = [name stringByAppendingFormat:@"  %lu/%lu", pick + 1, live.count];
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
    BOOL mediaShowing = self.mediaOpen && self.player && !ask;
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
        if (!p.card) {
            p.stats.hidden = ask || self.expandedLine || mediaShowing;
            p.info.hidden = mediaShowing;
            p.mediaStrip.hidden = !mediaShowing;
            p.musicChip.hidden = !self.player || mediaShowing || ask;
        }
    }
    self.activityText = sub;
    self.ask = ask;
    [self reactOnceTo:s mood:mood];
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

    NSNumber *fiveH = [j valueForKeyPath:@"rate_limits.five_hour.used_percentage"];
    NSAttributedString *limit = fiveH ? tinted([NSString stringWithFormat:@"%@%%", fiveH], ramp(fiveH.doubleValue)) : nil;
    NSString *reset = countdown([[j valueForKeyPath:@"rate_limits.five_hour.resets_at"] doubleValue]);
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
    BOOL limitMatters = fiveH.doubleValue >= 50;
    if (limit && limitMatters) [roll addObject:@[@"5H LIMIT", limit]];
    if (reset && limitMatters) [roll addObject:@[@"5H RESETS IN", tinted(reset, rgb(0xC8C8C8, 1))]];
    if (cache && left < 900) [roll addObject:@[@"CACHE", cache]];
    if (lines) [roll addObject:@[@"LINES", lines]];
    if ([j valueForKeyPath:@"cost.total_cost_usd"]) [roll addObject:@[@"COST", NSNull.null]];
    self.rollItems = roll;

    NSAttributedString *dash = tinted(@"–", dimText());
    Panel *c = self.card;
    c.tileModel.caption.stringValue = effort ? [@"MODEL · " stringByAppendingString:effort.uppercaseString] : @"MODEL";
    c.tileModel.value.attributedStringValue = tinted([j valueForKeyPath:@"model.display_name"] ?: @"–", rgb(0x87BFFF, 1));
    c.tileContext.bar.fraction = contextPct / 100;
    c.tileContext.bar.color = ramp(contextPct);
    c.tileContext.bar.needsDisplay = YES;
    c.tileLines.value.attributedStringValue = lines ?: dash;
    c.tileCache.value.attributedStringValue = cache ?: dash;
    double minutes = [[j valueForKeyPath:@"cost.total_duration_ms"] doubleValue] / 60000;
    c.tileLimit.value.attributedStringValue = minutes > 0 ? tinted(ago(minutes * 60), cream(1)) : dash;
    [self showRollItem];
}

- (void)showContext {
    NSString *text = self.windowTokens ? [NSString stringWithFormat:@"%@/%@", tokens(self.shownTokens), tokens(self.windowTokens)] : @"–";
    for (Panel *p in self.panels) p.context.stringValue = text;
    self.card.tileContext.value.attributedStringValue = tinted(text, self.card.tileContext.bar.color ?: NSColor.whiteColor);
}

- (void)showRollItem {
    NSArray *item = self.rollItems.count ? self.rollItems[self.rollIndex % self.rollItems.count] : @[@"", tinted(@"–", dimText())];
    NSAttributedString *value = item[1] == NSNull.null
        ? tinted([NSString stringWithFormat:@"$%.2f", self.shownCost], rgb(0xF6C177, 1)) : item[1];
    for (Panel *p in self.panels) {
        p.rollCaption.stringValue = item[0];
        p.rollValue.attributedStringValue = value;
    }
    self.card.tileCost.value.attributedStringValue = [self.chosenStats valueForKeyPath:@"cost.total_cost_usd"]
        ? tinted([NSString stringWithFormat:@"$%.2f", self.shownCost], rgb(0xF6C177, 1)) : tinted(@"–", dimText());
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
    for (Critter *c in self.critters) {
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
        p.subtitle.font = numberFont(p.card ? 13 : wraps ? 10 : 12, NSFontWeightMedium);
        p.subtitle.maximumNumberOfLines = p.card ? 3 : wraps ? 2 : 1;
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

/** Shows the ♪ button and media strip on each panel, re-reading the player every few seconds while controls are visible. */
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
    double duration = [song[@"duration"] doubleValue], position = [self songPosition];
    NSImage *playIcon = [NSImage imageWithSystemSymbolName:[song[@"playing"] boolValue] ? @"pause.fill" : @"play.fill" accessibilityDescription:@"Play or pause"];
    self.bar.musicChip.title.stringValue = song[@"title"] ?: @"";
    self.bar.musicChip.equalizer.playing = [song[@"playing"] boolValue];
    self.card.mediaStrip.hidden = !song;
    for (Panel *p in self.panels) {
        if (p.mediaStrip.hidden) continue;
        NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:song[@"title"] ?: @""
            attributes:@{NSFontAttributeName: p.song.font, NSForegroundColorAttributeName: NSColor.whiteColor}];
        if ([song[@"artist"] length])
            [line appendAttributedString:[[NSAttributedString alloc] initWithString:[@"  " stringByAppendingString:song[@"artist"]]
                attributes:@{NSFontAttributeName: systemFont(p.song.font.pointSize, NSFontWeightMedium), NSForegroundColorAttributeName: rgb(0xF0A58A, 1)}]];
        p.song.attributedStringValue = line;
        p.playPause.image = playIcon;
        p.equalizer.playing = [song[@"playing"] boolValue];
        if (!p.seek.dragging) p.seek.fraction = duration ? position / duration : 0;
        p.seek.needsDisplay = YES;
        p.songTime.stringValue = duration ? [NSString stringWithFormat:@"%@ / %@", clockTime(position), clockTime(duration)] : clockTime(position);
    }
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
    [NSTouchBar presentSystemModalTouchBar:self.modal systemTrayItemIdentifier:kItemID];
    self.pinned = YES;
}

/** The Control Strip critter swaps between the critter bar and the current app's own Touch Bar. */
- (void)toggleBar {
    if (!self.pinned) { [self pin]; return; }
    [NSTouchBar minimizeSystemModalTouchBar:self.modal];
    self.pinned = NO;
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
