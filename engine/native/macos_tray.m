#include "macos_scan.h"

#ifdef __APPLE__

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <time.h>

#define DT_MAX_CHART_POINTS 512
#define DT_MAX_CHANGES 4
#define DT_POP_WIDTH 360.0
#define DT_POP_PAD 16.0
#define DT_INNER_W (DT_POP_WIDTH - DT_POP_PAD * 2.0)
#define DT_ROW_H 38.0
#define DT_ROW_GAP 4.0

typedef struct {
    char name[128];
    char subtitle[160];
    char delta_text[48];
    char full_path[1024];
    int32_t is_growth;
} DTChangeRow;

typedef struct {
    char short_title[64];
    char header_text[128];
    char delta_text[128];
    char pace_text[160];
    char since_title[96];
    int32_t warn_level; // 0 = ok, 1 = amber, 2 = red
    int32_t range_idx;  // 0 = Day, 1 = Week, 2 = Month
    int32_t is_zh;      // 1 = Simplified Chinese, 0 = English
    int64_t chart_ts[DT_MAX_CHART_POINTS];
    double chart_free_gb[DT_MAX_CHART_POINTS];
    size_t chart_count;
    double total_gb;
    DTChangeRow changes[DT_MAX_CHANGES];
    int32_t change_count;
} DTTrayState;

static DTTrayState g_state;
static pthread_mutex_t g_act_mu = PTHREAD_MUTEX_INITIALIZER;
static int32_t g_pending_action = 0;
static int32_t g_pending_range = 0;
static char g_pending_path[1024];
static NSStatusItem *g_status_item = nil;
static NSPopover *g_popover = nil;
static id g_target = nil;
static NSViewController *g_pop_vc = nil;

static void copy_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void push_action(int32_t act, int32_t range, const char *path) {
    pthread_mutex_lock(&g_act_mu);
    g_pending_action = act;
    g_pending_range = range;
    if (path) {
        copy_cstr(g_pending_path, sizeof(g_pending_path), path);
    } else {
        g_pending_path[0] = '\0';
    }
    pthread_mutex_unlock(&g_act_mu);
}

static NSColor *dt_accent_for_warn(int32_t warn) {
    if (warn >= 2) return [NSColor colorWithSRGBRed:1.0 green:0.27 blue:0.23 alpha:1.0];
    if (warn == 1) return [NSColor colorWithSRGBRed:1.0 green:0.84 blue:0.04 alpha:1.0];
    return [NSColor colorWithSRGBRed:0.19 green:0.82 blue:0.35 alpha:1.0];
}

// ---- CoreGraphics Trend Chart View ----
@interface DTChartView : NSView
@end

@implementation DTChartView
- (BOOL)isFlipped { return NO; }

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    if (!ctx) return;

    CGFloat padL = 0.0, padR = 52.0, padT = 8.0, padB = 18.0;
    CGFloat cw = bounds.size.width - padL - padR;
    CGFloat ch = bounds.size.height - padT - padB;
    if (cw < 40.0 || ch < 30.0) return;
    NSRect plot = NSMakeRect(padL, padB, cw, ch);

    // Subtle rounded plot surface
    [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.035] setFill];
    NSBezierPath *bgPath = [NSBezierPath bezierPathWithRoundedRect:plot xRadius:6.0 yRadius:6.0];
    [bgPath fill];
    [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.06] setStroke];
    [bgPath setLineWidth:1.0];
    [bgPath stroke];

    // Gridlines (2 inner horizontal, 3 inner vertical)
    [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.065] setStroke];
    CGContextSetLineWidth(ctx, 1.0);
    for (int i = 1; i < 3; i++) {
        CGFloat y = floor(plot.origin.y + plot.size.height * ((CGFloat)i / 3.0)) + 0.5;
        CGContextMoveToPoint(ctx, plot.origin.x, y);
        CGContextAddLineToPoint(ctx, plot.origin.x + plot.size.width, y);
    }
    for (int i = 1; i < 4; i++) {
        CGFloat x = floor(plot.origin.x + plot.size.width * ((CGFloat)i / 4.0)) + 0.5;
        CGContextMoveToPoint(ctx, x, plot.origin.y);
        CGContextAddLineToPoint(ctx, x, plot.origin.y + plot.size.height);
    }
    CGContextStrokePath(ctx);

    size_t cnt = g_state.chart_count;
    NSDictionary *axisAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:0.62 green:0.62 blue:0.68 alpha:0.95],
    };

    if (cnt == 0) {
        NSString *msg = g_state.is_zh ? @"正在采集磁盘历史…" : @"Collecting disk history…";
        NSSize sz = [msg sizeWithAttributes:axisAttrs];
        [msg drawAtPoint:NSMakePoint(plot.origin.x + (plot.size.width - sz.width) * 0.5,
                                     plot.origin.y + (plot.size.height - sz.height) * 0.5)
          withAttributes:axisAttrs];
        return;
    }

    double minFree = g_state.chart_free_gb[0];
    double maxFree = g_state.chart_free_gb[0];
    int64_t dataStartTs = g_state.chart_ts[0];
    int64_t dataEndTs = g_state.chart_ts[cnt - 1];
    for (size_t i = 1; i < cnt; i++) {
        if (g_state.chart_free_gb[i] < minFree) minFree = g_state.chart_free_gb[i];
        if (g_state.chart_free_gb[i] > maxFree) maxFree = g_state.chart_free_gb[i];
    }
    double span = maxFree - minFree;
    if (span < 1.0) span = 4.0;
    double low = fmax(0.0, minFree - span * 0.25);
    double high = maxFree + span * 0.25;
    if (high - low < 2.0) high = low + 2.0;

    // Fixed X-axis window matching selected Day (24h) / Week (7d) / Month (30d)!
    int64_t winDur = (g_state.range_idx == 1) ? (7LL * 86400LL)
                   : (g_state.range_idx == 2) ? (30LL * 86400LL)
                                              : 86400LL;
    int64_t nowTs = (int64_t)time(NULL);
    int64_t winEnd = (dataEndTs > nowTs) ? dataEndTs : nowTs;
    int64_t winStart = winEnd - winDur;

    // Right-side axis labels (inverted: less free is HIGHER = closer to full!)
    NSMutableParagraphStyle *rStyle = [[NSMutableParagraphStyle alloc] init];
    rStyle.alignment = NSTextAlignmentRight;
    NSDictionary *rAxisAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:0.62 green:0.62 blue:0.68 alpha:0.95],
        NSParagraphStyleAttributeName: rStyle,
    };
    for (int i = 0; i < 3; i++) {
        double frac = (double)i / 2.0; // 0 = bottom (most free), 1 = top (least free)
        double val = high - frac * (high - low);
        NSString *lbl = val >= 100.0
            ? [NSString stringWithFormat:@"%.0f GB", val]
            : [NSString stringWithFormat:@"%.1f GB", val];
        CGFloat ly = plot.origin.y + plot.size.height * (0.10 + frac * 0.80) - 6.0;
        [lbl drawInRect:NSMakeRect(plot.origin.x + plot.size.width + 6.0, ly, padR - 6.0, 14.0) withAttributes:rAxisAttrs];
    }

    // Bottom time labels strictly reflecting the selected 24h / 7d / 30d window
    for (int i = 0; i < 4; i++) {
        int64_t ts = winStart + (int64_t)((double)winDur * ((double)i / 4.0));
        time_t t = (time_t)ts;
        struct tm lt;
        localtime_r(&t, &lt);
        NSString *tl = (g_state.range_idx == 0)
            ? [NSString stringWithFormat:@"%02d:%02d", lt.tm_hour, lt.tm_min]
            : [NSString stringWithFormat:@"%d/%d", lt.tm_mon + 1, lt.tm_mday];
        CGFloat lx = plot.origin.x + plot.size.width * ((CGFloat)i / 4.0);
        [tl drawAtPoint:NSMakePoint(lx, 2.0) withAttributes:axisAttrs];
    }

    // Build curve path mapped onto the true [winStart, winEnd] window
    CGFloat *px = (CGFloat *)calloc(cnt, sizeof(CGFloat));
    CGFloat *py = (CGFloat *)calloc(cnt, sizeof(CGFloat));
    if (!px || !py) { free(px); free(py); return; }

    double tsSpan = (double)winDur;
    for (size_t i = 0; i < cnt; i++) {
        double fx = (double)(g_state.chart_ts[i] - winStart) / tsSpan;
        if (fx < 0.0) fx = 0.0;
        if (fx > 1.0) fx = 1.0;
        double fy = (high - g_state.chart_free_gb[i]) / (high - low); // less free -> higher y
        if (fy < 0.04) fy = 0.04;
        if (fy > 0.96) fy = 0.96;
        px[i] = plot.origin.x + (CGFloat)fx * plot.size.width;
        py[i] = plot.origin.y + (CGFloat)fy * plot.size.height;
    }

    // Subtle hint when recorded history covers only a short portion of the selected window
    if (dataStartTs > winStart + (winDur / 10)) {
        time_t st = (time_t)dataStartTs;
        struct tm slt;
        localtime_r(&st, &slt);
        NSString *hint = (g_state.range_idx == 0)
            ? (g_state.is_zh
                ? [NSString stringWithFormat:@"开始记录 %02d:%02d", slt.tm_hour, slt.tm_min]
                : [NSString stringWithFormat:@"Started %02d:%02d", slt.tm_hour, slt.tm_min])
            : (g_state.is_zh
                ? [NSString stringWithFormat:@"开始记录 %d/%d %02d:%02d", slt.tm_mon + 1, slt.tm_mday, slt.tm_hour, slt.tm_min]
                : [NSString stringWithFormat:@"Started %d/%d %02d:%02d", slt.tm_mon + 1, slt.tm_mday, slt.tm_hour, slt.tm_min]);
        NSDictionary *hintAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:10.0 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: [NSColor colorWithSRGBRed:0.55 green:0.55 blue:0.62 alpha:0.75],
        };
        [hint drawAtPoint:NSMakePoint(plot.origin.x + 8.0, plot.origin.y + 6.0) withAttributes:hintAttrs];
    }

    // Soft vertical gradient fill under line
    CGContextSaveGState(ctx);
    CGMutablePathRef fillPath = CGPathCreateMutable();
    if (cnt == 1) {
        CGPathMoveToPoint(fillPath, NULL, plot.origin.x, plot.origin.y);
        CGPathAddLineToPoint(fillPath, NULL, plot.origin.x, py[0]);
        CGPathAddLineToPoint(fillPath, NULL, px[0], py[0]);
        CGPathAddLineToPoint(fillPath, NULL, px[0], plot.origin.y);
    } else {
        CGPathMoveToPoint(fillPath, NULL, px[0], plot.origin.y);
        for (size_t i = 0; i < cnt; i++) CGPathAddLineToPoint(fillPath, NULL, px[i], py[i]);
        CGPathAddLineToPoint(fillPath, NULL, px[cnt - 1], plot.origin.y);
    }
    CGPathCloseSubpath(fillPath);
    CGContextAddPath(ctx, fillPath);
    CGContextClip(ctx);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[8] = {
        0.92, 0.92, 0.95, 0.28,
        0.92, 0.92, 0.95, 0.02,
    };
    CGGradientRef grad = CGGradientCreateWithColorComponents(cs, comps, NULL, 2);
    CGContextDrawLinearGradient(ctx, grad,
        CGPointMake(0, plot.origin.y + plot.size.height),
        CGPointMake(0, plot.origin.y), 0);
    CGGradientRelease(grad);
    CGColorSpaceRelease(cs);
    CGPathRelease(fillPath);
    CGContextRestoreGState(ctx);

    // Crisp white polyline
    CGContextSetRGBStrokeColor(ctx, 0.96, 0.97, 0.99, 0.95);
    CGContextSetLineWidth(ctx, 1.8);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    if (cnt == 1) {
        CGContextMoveToPoint(ctx, plot.origin.x, py[0]);
        CGContextAddLineToPoint(ctx, px[0], py[0]);
    } else {
        CGContextMoveToPoint(ctx, px[0], py[0]);
        for (size_t i = 1; i < cnt; i++) CGContextAddLineToPoint(ctx, px[i], py[i]);
    }
    CGContextStrokePath(ctx);

    // Live endpoint dot with soft halo
    CGFloat ex = px[cnt - 1], ey = py[cnt - 1];
    NSColor *dotCol = dt_accent_for_warn(g_state.warn_level);
    [[dotCol colorWithAlphaComponent:0.28] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(ex - 7.0, ey - 7.0, 14.0, 14.0)] fill];
    [dotCol setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(ex - 3.5, ey - 3.5, 7.0, 7.0)] fill];
    free(px);
    free(py);
}
@end

// ---- Hoverable Change Row View ----
@interface DTChangeRowView : NSView
@property (nonatomic, strong) NSTrackingArea *trackArea;
@property (nonatomic, assign) BOOL hovered;
@end

@implementation DTChangeRowView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 7.0;
        self.layer.backgroundColor = [[NSColor clearColor] CGColor];
    }
    return self;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackArea) [self removeTrackingArea:_trackArea];
    _trackArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                              options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect)
                                                owner:self
                                             userInfo:nil];
    [self addTrackingArea:_trackArea];
}
- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    _hovered = YES;
    self.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.075] CGColor];
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    _hovered = NO;
    self.layer.backgroundColor = [[NSColor clearColor] CGColor];
}
@end

// ---- Helper for styled dark pill buttons ----
static NSButton *dt_make_pill_button(NSString *title, NSInteger tag, id target, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action];
    b.tag = tag;
    b.bordered = NO;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 6.0;
    b.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

static NSButton *dt_make_footer_button(NSString *title, BOOL primary, id target, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action];
    b.bordered = NO;
    b.wantsLayer = YES;
    b.layer.cornerRadius = 7.0;
    b.layer.borderWidth = 1.0;
    if (primary) {
        b.layer.backgroundColor = [[NSColor colorWithSRGBRed:0.04 green:0.52 blue:1.0 alpha:0.92] CGColor];
        b.layer.borderColor = [[NSColor colorWithSRGBRed:0.30 green:0.66 blue:1.0 alpha:0.45] CGColor];
        b.contentTintColor = [NSColor whiteColor];
    } else {
        b.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.08] CGColor];
        b.layer.borderColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.12] CGColor];
        b.contentTintColor = [NSColor colorWithSRGBRed:0.92 green:0.92 blue:0.96 alpha:1.0];
    }
    b.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

// ---- Popover View Controller ----
@interface DTTrayController : NSViewController
@property (nonatomic, strong) NSTextField *headerLabel;
@property (nonatomic, strong) NSTextField *deltaLabel;
@property (nonatomic, strong) NSTextField *paceLabel;
@property (nonatomic, strong) NSTextField *sinceLabel;
@property (nonatomic, strong) NSArray<NSButton *> *rangeButtons;
@property (nonatomic, strong) NSButton *openBtn;
@property (nonatomic, strong) NSButton *scanBtn;
@property (nonatomic, strong) NSButton *quitBtn;
@property (nonatomic, strong) DTChartView *chartView;
@property (nonatomic, strong) NSStackView *changesStack;
- (void)reloadData;
@end

@implementation DTTrayController
- (void)updateLocalizedChrome {
    NSArray<NSString *> *lbls = g_state.is_zh ? @[@"日", @"周", @"月"] : @[@"Day", @"Week", @"Month"];
    for (NSUInteger i = 0; i < _rangeButtons.count && i < lbls.count; i++) {
        _rangeButtons[i].title = lbls[i];
    }
    _openBtn.title = g_state.is_zh ? @"打开 DiskTree" : @"Open DiskTree";
    _scanBtn.title = g_state.is_zh ? @"立即扫描" : @"Scan Now";
    _quitBtn.title = g_state.is_zh ? @"退出" : @"Quit";
}

- (void)updateRangeButtons {
    for (NSButton *b in _rangeButtons) {
        BOOL active = (b.tag == g_state.range_idx);
        if (active) {
            b.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.18] CGColor];
            b.contentTintColor = [NSColor whiteColor];
            b.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
        } else {
            b.layer.backgroundColor = [[NSColor clearColor] CGColor];
            b.contentTintColor = [NSColor colorWithSRGBRed:0.68 green:0.68 blue:0.74 alpha:1.0];
            b.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        }
    }
}

- (CGFloat)preferredHeightForCount:(int32_t)cnt {
    // Fixed: top 14 + hdr 22 + 12 + chart 114 + 8 + delta 17 + 2 + pace 16 + 10 + sep 1 + 10 + since 16 + 6 + gap 10 + fsep 1 + 10 + foot 28 + 14 = 311pt (+5pt breathing room)
    CGFloat fixedH = 316.0;
    if (cnt <= 0) return fixedH + 26.0;
    return fixedH + (CGFloat)cnt * DT_ROW_H + (CGFloat)(cnt - 1) * DT_ROW_GAP;
}

- (void)loadView {
    CGFloat initH = [self preferredHeightForCount:g_state.change_count];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, DT_POP_WIDTH, initH)];
    root.wantsLayer = YES;
    root.layer.backgroundColor = [[NSColor colorWithSRGBRed:0.12 green:0.12 blue:0.14 alpha:0.96] CGColor];
    root.layer.masksToBounds = YES;

    // Header row: free headline + sleek pill switcher (Day | Week | Month)
    _headerLabel = [NSTextField labelWithString:@"Loading…"];
    _headerLabel.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightSemibold];
    _headerLabel.textColor = [NSColor whiteColor];
    _headerLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _headerLabel.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *segWrap = [[NSView alloc] init];
    segWrap.wantsLayer = YES;
    segWrap.layer.cornerRadius = 8.0;
    segWrap.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.07] CGColor];
    segWrap.layer.borderWidth = 1.0;
    segWrap.layer.borderColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.08] CGColor];
    segWrap.translatesAutoresizingMaskIntoConstraints = NO;

    NSButton *bDay = dt_make_pill_button(@"Day", 0, g_target, @selector(onRangeBtn:));
    NSButton *bWeek = dt_make_pill_button(@"Week", 1, g_target, @selector(onRangeBtn:));
    NSButton *bMonth = dt_make_pill_button(@"Month", 2, g_target, @selector(onRangeBtn:));
    _rangeButtons = @[bDay, bWeek, bMonth];
    [self updateRangeButtons];

    [segWrap addSubview:bDay];
    [segWrap addSubview:bWeek];
    [segWrap addSubview:bMonth];
    [NSLayoutConstraint activateConstraints:@[
        [segWrap.heightAnchor constraintEqualToConstant:24],
        [bDay.leadingAnchor constraintEqualToAnchor:segWrap.leadingAnchor constant:2],
        [bDay.topAnchor constraintEqualToAnchor:segWrap.topAnchor constant:2],
        [bDay.bottomAnchor constraintEqualToAnchor:segWrap.bottomAnchor constant:-2],
        [bDay.widthAnchor constraintEqualToConstant:40],
        [bWeek.leadingAnchor constraintEqualToAnchor:bDay.trailingAnchor constant:2],
        [bWeek.topAnchor constraintEqualToAnchor:segWrap.topAnchor constant:2],
        [bWeek.bottomAnchor constraintEqualToAnchor:segWrap.bottomAnchor constant:-2],
        [bWeek.widthAnchor constraintEqualToConstant:44],
        [bMonth.leadingAnchor constraintEqualToAnchor:bWeek.trailingAnchor constant:2],
        [bMonth.topAnchor constraintEqualToAnchor:segWrap.topAnchor constant:2],
        [bMonth.bottomAnchor constraintEqualToAnchor:segWrap.bottomAnchor constant:-2],
        [bMonth.widthAnchor constraintEqualToConstant:48],
        [bMonth.trailingAnchor constraintEqualToAnchor:segWrap.trailingAnchor constant:-2],
    ]];

    _chartView = [[DTChartView alloc] initWithFrame:NSMakeRect(0, 0, DT_INNER_W, 114)];
    _chartView.translatesAutoresizingMaskIntoConstraints = NO;

    _deltaLabel = [NSTextField labelWithString:@""];
    _deltaLabel.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    _deltaLabel.textColor = [NSColor colorWithSRGBRed:0.94 green:0.94 blue:0.97 alpha:1.0];
    _deltaLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _paceLabel = [NSTextField labelWithString:@""];
    _paceLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    _paceLabel.textColor = [NSColor colorWithSRGBRed:0.65 green:0.65 blue:0.71 alpha:1.0];
    _paceLabel.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *sep = [[NSView alloc] init];
    sep.wantsLayer = YES;
    sep.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.09] CGColor];
    sep.translatesAutoresizingMaskIntoConstraints = NO;

    _sinceLabel = [NSTextField labelWithString:@"Changed most recently"];
    _sinceLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    _sinceLabel.textColor = [NSColor colorWithSRGBRed:0.68 green:0.68 blue:0.74 alpha:1.0];
    _sinceLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _changesStack = [[NSStackView alloc] init];
    _changesStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _changesStack.alignment = NSLayoutAttributeLeading;
    _changesStack.spacing = DT_ROW_GAP;
    _changesStack.wantsLayer = YES;
    _changesStack.layer.masksToBounds = YES;
    _changesStack.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *fsep = [[NSView alloc] init];
    fsep.wantsLayer = YES;
    fsep.layer.backgroundColor = [[NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.09] CGColor];
    fsep.translatesAutoresizingMaskIntoConstraints = NO;

    _openBtn = dt_make_footer_button(g_state.is_zh ? @"打开 DiskTree" : @"Open DiskTree", YES, g_target, @selector(onOpenMain:));
    _scanBtn = dt_make_footer_button(g_state.is_zh ? @"立即扫描" : @"Scan Now", NO, g_target, @selector(onScanNow:));
    _quitBtn = dt_make_footer_button(g_state.is_zh ? @"退出" : @"Quit", NO, g_target, @selector(onQuit:));
    NSButton *openBtn = _openBtn;
    NSButton *scanBtn = _scanBtn;
    NSButton *quitBtn = _quitBtn;

    [root addSubview:_headerLabel];
    [root addSubview:segWrap];
    [root addSubview:_chartView];
    [root addSubview:_deltaLabel];
    [root addSubview:_paceLabel];
    [root addSubview:sep];
    [root addSubview:_sinceLabel];
    [root addSubview:_changesStack];
    [root addSubview:fsep];
    [root addSubview:openBtn];
    [root addSubview:scanBtn];
    [root addSubview:quitBtn];

    [NSLayoutConstraint activateConstraints:@[
        [_headerLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [_headerLabel.topAnchor constraintEqualToAnchor:root.topAnchor constant:14],
        [segWrap.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [segWrap.centerYAnchor constraintEqualToAnchor:_headerLabel.centerYAnchor],
        [_headerLabel.trailingAnchor constraintLessThanOrEqualToAnchor:segWrap.leadingAnchor constant:-8],

        [_chartView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [_chartView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [_chartView.topAnchor constraintEqualToAnchor:_headerLabel.bottomAnchor constant:12],
        [_chartView.heightAnchor constraintEqualToConstant:114],

        [_deltaLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [_deltaLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [_deltaLabel.topAnchor constraintEqualToAnchor:_chartView.bottomAnchor constant:8],

        [_paceLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [_paceLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [_paceLabel.topAnchor constraintEqualToAnchor:_deltaLabel.bottomAnchor constant:2],

        [sep.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [sep.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [sep.topAnchor constraintEqualToAnchor:_paceLabel.bottomAnchor constant:10],
        [sep.heightAnchor constraintEqualToConstant:1],

        [_sinceLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [_sinceLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [_sinceLabel.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:10],

        [_changesStack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [_changesStack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [_changesStack.topAnchor constraintEqualToAnchor:_sinceLabel.bottomAnchor constant:6],
        [_changesStack.bottomAnchor constraintLessThanOrEqualToAnchor:fsep.topAnchor constant:-10],

        [fsep.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [fsep.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [fsep.bottomAnchor constraintEqualToAnchor:openBtn.topAnchor constant:-10],
        [fsep.heightAnchor constraintEqualToConstant:1],

        [openBtn.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:DT_POP_PAD],
        [openBtn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-14],
        [openBtn.heightAnchor constraintEqualToConstant:28],
        [openBtn.widthAnchor constraintEqualToConstant:110],

        [scanBtn.leadingAnchor constraintEqualToAnchor:openBtn.trailingAnchor constant:8],
        [scanBtn.bottomAnchor constraintEqualToAnchor:openBtn.bottomAnchor],
        [scanBtn.heightAnchor constraintEqualToConstant:28],
        [scanBtn.widthAnchor constraintEqualToConstant:80],

        [quitBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-DT_POP_PAD],
        [quitBtn.bottomAnchor constraintEqualToAnchor:openBtn.bottomAnchor],
        [quitBtn.heightAnchor constraintEqualToConstant:28],
        [quitBtn.widthAnchor constraintEqualToConstant:56],
    ]];

    self.view = root;
    [self reloadData];
}

- (void)reloadData {
    _headerLabel.stringValue = [NSString stringWithUTF8String:g_state.header_text];
    _headerLabel.textColor = (g_state.warn_level >= 1) ? dt_accent_for_warn(g_state.warn_level) : [NSColor whiteColor];
    _deltaLabel.stringValue = [NSString stringWithUTF8String:g_state.delta_text];
    _paceLabel.stringValue = [NSString stringWithUTF8String:g_state.pace_text];
    _paceLabel.textColor = (g_state.warn_level >= 2)
        ? [NSColor colorWithSRGBRed:1.0 green:0.35 blue:0.30 alpha:1.0]
        : (g_state.warn_level == 1
            ? [NSColor colorWithSRGBRed:1.0 green:0.84 blue:0.25 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.65 green:0.65 blue:0.71 alpha:1.0]);
    _sinceLabel.stringValue = [NSString stringWithUTF8String:g_state.since_title];
    [self updateLocalizedChrome];
    [self updateRangeButtons];
    [_chartView setNeedsDisplay:YES];

    for (NSView *sub in [_changesStack.arrangedSubviews copy]) {
        [_changesStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }

    int32_t showCount = g_state.change_count;
    if (showCount > DT_MAX_CHANGES) showCount = DT_MAX_CHANGES;

    if (showCount == 0) {
        NSString *emptyTxt = g_state.is_zh
            ? @"暂无显著目录变化，点击“立即扫描”检测。"
            : @"No large folder changes yet — click Scan Now to check.";
        NSTextField *empty = [NSTextField labelWithString:emptyTxt];
        empty.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
        empty.textColor = [NSColor colorWithSRGBRed:0.55 green:0.55 blue:0.62 alpha:1.0];
        [_changesStack addArrangedSubview:empty];
    } else {
        for (int i = 0; i < showCount; i++) {
            DTChangeRow *c = &g_state.changes[i];
            DTChangeRowView *row = [[DTChangeRowView alloc] initWithFrame:NSMakeRect(0, 0, DT_INNER_W, DT_ROW_H)];
            row.translatesAutoresizingMaskIntoConstraints = NO;

            NSButton *hit = [NSButton buttonWithTitle:@"" target:g_target action:@selector(onChangeRowClick:)];
            hit.bordered = NO;
            hit.tag = i;
            hit.translatesAutoresizingMaskIntoConstraints = NO;

            NSView *dot = [[NSView alloc] init];
            dot.wantsLayer = YES;
            dot.layer.cornerRadius = 3.0;
            dot.layer.backgroundColor = (c->is_growth
                ? [NSColor colorWithSRGBRed:0.95 green:0.95 blue:0.98 alpha:0.9]
                : [NSColor colorWithSRGBRed:0.19 green:0.82 blue:0.35 alpha:1.0]).CGColor;
            dot.translatesAutoresizingMaskIntoConstraints = NO;

            NSTextField *name = [NSTextField labelWithString:[NSString stringWithUTF8String:c->name]];
            name.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
            name.textColor = [NSColor whiteColor];
            name.lineBreakMode = NSLineBreakByTruncatingTail;
            name.translatesAutoresizingMaskIntoConstraints = NO;

            NSTextField *delta = [NSTextField labelWithString:[NSString stringWithUTF8String:c->delta_text]];
            delta.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightMedium];
            delta.textColor = c->is_growth
                ? [NSColor colorWithSRGBRed:0.84 green:0.84 blue:0.89 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.19 green:0.82 blue:0.35 alpha:1.0];
            delta.translatesAutoresizingMaskIntoConstraints = NO;

            NSTextField *sub = [NSTextField labelWithString:[NSString stringWithUTF8String:c->subtitle]];
            sub.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
            sub.textColor = [NSColor colorWithSRGBRed:0.58 green:0.58 blue:0.64 alpha:1.0];
            sub.lineBreakMode = NSLineBreakByTruncatingMiddle;
            sub.translatesAutoresizingMaskIntoConstraints = NO;

            [row addSubview:dot];
            [row addSubview:name];
            [row addSubview:delta];
            [row addSubview:sub];
            [row addSubview:hit];

            [NSLayoutConstraint activateConstraints:@[
                [row.widthAnchor constraintEqualToConstant:DT_INNER_W],
                [row.heightAnchor constraintEqualToConstant:DT_ROW_H],
                [dot.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:6],
                [dot.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
                [dot.widthAnchor constraintEqualToConstant:6],
                [dot.heightAnchor constraintEqualToConstant:6],
                [name.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:8],
                [name.topAnchor constraintEqualToAnchor:row.topAnchor constant:4],
                [delta.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-6],
                [delta.centerYAnchor constraintEqualToAnchor:name.centerYAnchor],
                [name.trailingAnchor constraintLessThanOrEqualToAnchor:delta.leadingAnchor constant:-8],
                [sub.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
                [sub.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-6],
                [sub.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:1],
                [hit.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
                [hit.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
                [hit.topAnchor constraintEqualToAnchor:row.topAnchor],
                [hit.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
            ]];
            [_changesStack addArrangedSubview:row];
        }
    }

    CGFloat targetH = [self preferredHeightForCount:showCount];
    if (g_popover && fabs(g_popover.contentSize.height - targetH) > 1.0) {
        g_popover.contentSize = NSMakeSize(DT_POP_WIDTH, targetH);
    }
    self.preferredContentSize = NSMakeSize(DT_POP_WIDTH, targetH);
}
@end

// ---- Menu Bar Action Target ----
@interface DTTrayTarget : NSObject
- (void)onStatusClick:(id)sender;
- (void)onRangeBtn:(id)sender;
- (void)onOpenMain:(id)sender;
- (void)onScanNow:(id)sender;
- (void)onQuit:(id)sender;
- (void)onChangeRowClick:(id)sender;
@end

@implementation DTTrayTarget
- (void)onStatusClick:(id)sender {
    (void)sender;
    if (!g_popover || !g_status_item || !g_status_item.button) return;
    if (g_popover.shown) {
        [g_popover performClose:nil];
    } else {
        if ([g_pop_vc isKindOfClass:[DTTrayController class]]) {
            [(DTTrayController *)g_pop_vc reloadData];
        }
        [g_popover showRelativeToRect:g_status_item.button.bounds
                               ofView:g_status_item.button
                        preferredEdge:NSRectEdgeMinY];
        [NSApp activateIgnoringOtherApps:YES];
    }
}
- (void)onRangeBtn:(id)sender {
    NSButton *btn = (NSButton *)sender;
    int32_t r = (int32_t)btn.tag;
    g_state.range_idx = r;
    if ([g_pop_vc isKindOfClass:[DTTrayController class]]) {
        DTTrayController *vc = (DTTrayController *)g_pop_vc;
        [vc updateRangeButtons];
        [vc.chartView setNeedsDisplay:YES];
    }
    push_action(5, r, NULL);
}
- (void)onOpenMain:(id)sender {
    (void)sender;
    if (g_popover && g_popover.shown) [g_popover performClose:nil];
    dt_mac_show_main_window();
    push_action(1, 0, NULL);
}
- (void)onScanNow:(id)sender {
    (void)sender;
    push_action(2, 0, NULL);
}
- (void)onQuit:(id)sender {
    (void)sender;
    if (g_popover && g_popover.shown) [g_popover performClose:nil];
    push_action(3, 0, NULL);
}
- (void)onChangeRowClick:(id)sender {
    NSButton *btn = (NSButton *)sender;
    NSInteger ix = btn.tag;
    if (ix >= 0 && ix < g_state.change_count) {
        if (g_popover && g_popover.shown) [g_popover performClose:nil];
        dt_mac_show_main_window();
        push_action(4, 0, g_state.changes[ix].full_path);
    }
}
@end

int32_t dt_mac_tray_install(void) {
    if (g_status_item != nil) return 0;
    dispatch_block_t blk = ^{
        if (g_status_item != nil) return;
        g_target = [[DTTrayTarget alloc] init];
        g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
        NSStatusBarButton *btn = g_status_item.button;
        if (btn) {
            if (@available(macOS 11.0, *)) {
                NSImage *img = [NSImage imageWithSystemSymbolName:@"internaldrive.fill" accessibilityDescription:@"DiskTree"];
                img.template = YES;
                btn.image = img;
                btn.imagePosition = NSImageLeading;
            }
            btn.title = @" DiskTree";
            btn.target = g_target;
            btn.action = @selector(onStatusClick:);
            [btn sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
        }
        g_pop_vc = [[DTTrayController alloc] init];
        g_popover = [[NSPopover alloc] init];
        g_popover.behavior = NSPopoverBehaviorTransient;
        g_popover.contentViewController = g_pop_vc;
        g_popover.contentSize = NSMakeSize(DT_POP_WIDTH, 320.0);
        g_popover.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_sync(dispatch_get_main_queue(), blk);
    return 0;
}

void dt_mac_tray_remove(void) {
    dispatch_block_t blk = ^{
        if (g_popover && g_popover.shown) [g_popover performClose:nil];
        if (g_status_item) {
            [[NSStatusBar systemStatusBar] removeStatusItem:g_status_item];
            g_status_item = nil;
        }
        g_popover = nil;
        g_pop_vc = nil;
        g_target = nil;
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

void dt_mac_tray_set_status(const char *short_title, int32_t warn_level) {
    copy_cstr(g_state.short_title, sizeof(g_state.short_title), short_title);
    g_state.warn_level = warn_level;
}

void dt_mac_tray_set_lang(int32_t is_zh) {
    g_state.is_zh = is_zh ? 1 : 0;
}

void dt_mac_tray_set_header(
    const char *header_text,
    const char *delta_text,
    const char *pace_text,
    const char *since_title,
    int32_t warn_level,
    int32_t range_idx
) {
    copy_cstr(g_state.header_text, sizeof(g_state.header_text), header_text);
    copy_cstr(g_state.delta_text, sizeof(g_state.delta_text), delta_text);
    copy_cstr(g_state.pace_text, sizeof(g_state.pace_text), pace_text);
    copy_cstr(g_state.since_title, sizeof(g_state.since_title), since_title);
    g_state.warn_level = warn_level;
    g_state.range_idx = range_idx;
}

void dt_mac_tray_set_chart(
    const int64_t *ts_secs,
    size_t ts_count,
    const double *free_gbs,
    size_t gb_count,
    double total_gb,
    int32_t range_idx
) {
    size_t count = ts_count < gb_count ? ts_count : gb_count;
    size_t n = count > DT_MAX_CHART_POINTS ? DT_MAX_CHART_POINTS : count;
    for (size_t i = 0; i < n; i++) {
        g_state.chart_ts[i] = ts_secs[i];
        g_state.chart_free_gb[i] = free_gbs[i];
    }
    g_state.chart_count = n;
    g_state.total_gb = total_gb;
    g_state.range_idx = range_idx;
}

void dt_mac_tray_clear_changes(void) {
    g_state.change_count = 0;
}

void dt_mac_tray_add_change(
    const char *name,
    const char *subtitle,
    const char *delta_text,
    const char *full_path,
    int32_t is_growth
) {
    if (g_state.change_count >= DT_MAX_CHANGES) return;
    DTChangeRow *r = &g_state.changes[g_state.change_count++];
    copy_cstr(r->name, sizeof(r->name), name);
    copy_cstr(r->subtitle, sizeof(r->subtitle), subtitle);
    copy_cstr(r->delta_text, sizeof(r->delta_text), delta_text);
    copy_cstr(r->full_path, sizeof(r->full_path), full_path);
    r->is_growth = is_growth;
}

void dt_mac_tray_refresh_ui(void) {
    dispatch_block_t blk = ^{
        if (g_status_item && g_status_item.button) {
            NSString *t = [NSString stringWithUTF8String:g_state.short_title];
            g_status_item.button.title = t.length > 0 ? [NSString stringWithFormat:@" %@", t] : @"";
        }
        if ([g_pop_vc isKindOfClass:[DTTrayController class]]) {
            [(DTTrayController *)g_pop_vc reloadData];
        }
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

int32_t dt_mac_tray_has_action(void) {
    return __atomic_load_n(&g_pending_action, __ATOMIC_RELAXED) != 0 ? 1 : 0;
}

int32_t dt_mac_tray_poll_action(uint8_t *out_path, size_t out_cap, uint64_t *out_path_len, int32_t *out_range) {
    if (out_path_len) *out_path_len = 0;
    if (out_range) *out_range = 0;
    pthread_mutex_lock(&g_act_mu);
    int32_t act = g_pending_action;
    int32_t rng = g_pending_range;
    g_pending_action = 0;
    g_pending_range = 0;
    if (act == 4 && out_path && out_cap > 0) {
        size_t len = strlen(g_pending_path);
        if (len > out_cap) len = out_cap;
        memcpy(out_path, g_pending_path, len);
        if (out_path_len) *out_path_len = (uint64_t)len;
    }
    if (out_range) *out_range = rng;
    pthread_mutex_unlock(&g_act_mu);
    return act;
}

void dt_mac_hide_main_window(void) {
    dispatch_block_t blk = ^{
        for (NSWindow *w in NSApp.windows) {
            NSString *cls = NSStringFromClass([w class]);
            if ([cls containsString:@"StatusBar"] || [cls containsString:@"Popover"]) continue;
            if ([w.title isEqualToString:@"DiskTree"] || w.canBecomeMainWindow) {
                [w orderOut:nil];
            }
        }
        // Hide Dock icon while running resident in the menu bar.
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

void dt_mac_show_main_window(void) {
    dispatch_block_t blk = ^{
        // Restore Dock icon before bringing the main window to the front.
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        for (NSWindow *w in NSApp.windows) {
            NSString *cls = NSStringFromClass([w class]);
            if ([cls containsString:@"StatusBar"] || [cls containsString:@"Popover"]) continue;
            if ([w.title isEqualToString:@"DiskTree"] || w.canBecomeMainWindow) {
                if (w.isMiniaturized) [w deminiaturize:nil];
                [w makeKeyAndOrderFront:nil];
                break;
            }
        }
        [NSApp activateIgnoringOtherApps:YES];
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

int32_t dt_mac_local_hhmm(int64_t unix_s, uint8_t *out, size_t cap) {
    if (!out || cap < 6) return 0;
    time_t t = (time_t)unix_s;
    struct tm lt;
    if (!localtime_r(&t, &lt)) return 0;
    int n = snprintf((char *)out, cap, "%02d:%02d", lt.tm_hour, lt.tm_min);
    return n > 0 ? (int32_t)n : 0;
}

#else

int32_t dt_mac_tray_install(void) { return 0; }
void dt_mac_tray_remove(void) {}
void dt_mac_tray_set_status(const char *short_title, int32_t warn_level) { (void)short_title; (void)warn_level; }
void dt_mac_tray_set_lang(int32_t is_zh) { (void)is_zh; }
void dt_mac_tray_set_header(const char *h, const char *d, const char *p, const char *s, int32_t w, int32_t r) { (void)h; (void)d; (void)p; (void)s; (void)w; (void)r; }
void dt_mac_tray_set_chart(const int64_t *ts, size_t tn, const double *gb, size_t gn, double tot, int32_t r) { (void)ts; (void)tn; (void)gb; (void)gn; (void)tot; (void)r; }
void dt_mac_tray_clear_changes(void) {}
void dt_mac_tray_add_change(const char *n, const char *s, const char *d, const char *p, int32_t g) { (void)n; (void)s; (void)d; (void)p; (void)g; }
void dt_mac_tray_refresh_ui(void) {}
int32_t dt_mac_tray_has_action(void) { return 0; }
int32_t dt_mac_tray_poll_action(uint8_t *out_path, size_t out_cap, uint64_t *out_path_len, int32_t *out_range) {
    (void)out_path; (void)out_cap;
    if (out_path_len) *out_path_len = 0;
    if (out_range) *out_range = 0;
    return 0;
}
void dt_mac_hide_main_window(void) {}
void dt_mac_show_main_window(void) {}
int32_t dt_mac_local_hhmm(int64_t unix_s, uint8_t *out, size_t cap) {
    (void)unix_s; (void)out; (void)cap;
    return 0;
}

#endif
