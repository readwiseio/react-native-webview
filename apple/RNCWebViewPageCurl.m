#import "RNCWebViewPageCurl.h"
#import "RNCPageCurlRenderer.h"
#import "RNCPageCurlStateMachine.h"
#import <UIKit/UIGestureRecognizerSubclass.h>

BOOL RNCPageCurlLoggingEnabled = NO;
// holds at least this long carry an intent of their own (select, lift a link); shorter ones are tap decoration
static const NSTimeInterval RNCPageCurlIntentHoldSeconds = 0.3;
// the content frame's own tap rule: shorter than this and still
static const NSTimeInterval RNCPageCurlTapSeconds = 0.3;
// fallback when UIKit swallows a quick tap (e.g. on selected text or a handle) and never delivers DOM touchend
static const NSTimeInterval RNCPageCurlTapTimeoutSeconds = 0.35;
static const NSUInteger RNCPageCurlMaxQueuedTapTurns = 16;
// sheets curling at once after their turns landed; each holds its page bitmaps
static const NSUInteger RNCPageCurlMaxFlights = 6;

static NSString *const RNCPageCurlSlotCurrent = @"current";
static NSString *const RNCPageCurlSlotPrevious = @"previous";
static NSString *const RNCPageCurlSlotNext = @"next";

// defaults for the tuning JSON; the Bookwise side documents each knob
static NSDictionary<NSString *, NSNumber *> *RNCPageCurlTuningDefaults(void)
{
  return @{
    @"radiusFraction": @0.12,
    @"radiusMax": @90,
    @"bendInDistance": @30,
    @"grabFloor": @0.3,
    @"sweepGain": @2,
    @"settleGain": @2,
    @"tiltSoftness": @120,
    @"castWidthFloor": @0.5,
    @"castWidthPerRadius": @0.9,
    @"castStrengthFloor": @0.6,
    @"castSoftness": @0.35,
    @"aheadNear": @0.8,
    @"aheadFar": @2.4,
    @"bendDarken": @0.55,
    @"bendDarkenIn": @80,
    @"crestPosition": @0.62,
    @"crestWidth": @0.13,
    @"riseScale": @0.35,
    @"aheadStrength": @1.0,
    @"tightFade": @0.7,
    @"backShowThrough": @0.15,
    @"completeDistance": @40,
    @"flickVelocity": @400,
    @"tapTurnDuration": @0.42,
    @"tapBendInDistance": @300,
    @"queuedTapTurnDuration": @0.26,
    @"durationBase": @0.18,
    @"durationPerRemaining": @0.32,
    @"speedMin": @0.45,
    @"speedMax": @1.3,
  };
}

typedef void (^RNCPageCurlStep)(void (^done)(BOOL ok));

// the paper faded toward the opposite extreme so it reads as the reverse side in both themes
static UIColor *RNCPageCurlFadedPaper(UIColor *paper)
{
  CGFloat r = 1, g = 1, b = 1, a = 1;
  [paper getRed:&r green:&g blue:&b alpha:&a];
  CGFloat luma = 0.299 * r + 0.587 * g + 0.114 * b;
  CGFloat toward = luma < 0.5 ? 1.0 : 0.0;
  CGFloat amount = 0.12;
  return [UIColor colorWithRed:r + (toward - r) * amount green:g + (toward - g) * amount blue:b + (toward - b) * amount alpha:1];
}

static CGFloat RNCPageCurlEaseOut(CGFloat t)
{
  CGFloat inv = 1 - t;
  return 1 - inv * inv * inv;
}

// a turn that starts from rest (a tap) eases in as well as out, instead of leaving at full speed
static CGFloat RNCPageCurlEaseInOut(CGFloat t)
{
  if (t < 0.5) {
    return 4 * t * t * t;
  }
  CGFloat inv = -2 * t + 2;
  return 1 - inv * inv * inv / 2;
}

// Never recognizes; only reports raw touch begin/end so a tap can be told apart from a drag.
@interface RNCPageCurlTouchObserver : UIGestureRecognizer
@property (nonatomic, copy) void (^onTouchesBegan)(void);
@property (nonatomic, copy) void (^onTouchesEnded)(BOOL cancelled);
@property (nonatomic, assign) CGPoint startPoint;
@property (nonatomic, assign) CFTimeInterval startTime;
@property (nonatomic, assign) CFTimeInterval firstMoveTime;
@property (nonatomic, assign) BOOL moved;
// the first finger down; later fingers are ignored until it lifts
@property (nonatomic, weak) UITouch *touch;
@end

@implementation RNCPageCurlTouchObserver

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
  [super touchesBegan:touches withEvent:event];
  if (self.touch != nil) {
    return;
  }
  self.touch = touches.anyObject;
  self.startPoint = [self.touch locationInView:self.view];
  self.startTime = CACurrentMediaTime();
  self.firstMoveTime = 0;
  self.moved = NO;
  if (self.onTouchesBegan) {
    self.onTouchesBegan();
  }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
  [super touchesMoved:touches withEvent:event];
  UITouch *touch = self.touch;
  if (touch == nil || ![touches containsObject:touch]) {
    return;
  }
  CGPoint point = [touch locationInView:self.view];
  if (!self.moved && (fabs(point.x - self.startPoint.x) > 8 || fabs(point.y - self.startPoint.y) > 8)) {
    self.moved = YES;
    self.firstMoveTime = CACurrentMediaTime();
    RNCPageCurlLog(@"[page-curl] touch moved past 8pt after %.0fms", (self.firstMoveTime - self.startTime) * 1000);
  }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
  [super touchesEnded:touches withEvent:event];
  [self finishTouches:touches cancelled:NO];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
  [super touchesCancelled:touches withEvent:event];
  [self finishTouches:touches cancelled:YES];
}

- (void)finishTouches:(NSSet<UITouch *> *)touches cancelled:(BOOL)cancelled
{
  UITouch *touch = self.touch;
  if (touch == nil || ![touches containsObject:touch]) {
    return;
  }
  self.touch = nil;
  if (self.onTouchesEnded) {
    self.onTouchesEnded(cancelled);
  }
  self.state = UIGestureRecognizerStateFailed;
}

- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)preventedGestureRecognizer
{
  return NO;
}

- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)preventingGestureRecognizer
{
  return NO;
}

@end

@interface RNCPageCurlSlot : NSObject
@property (nonatomic, strong, nullable) id<MTLTexture> texture;
// NO at the start or end of the book; a slot with a page but no texture curls onto blank paper
@property (nonatomic, assign) BOOL hasPage;
@end

@implementation RNCPageCurlSlot
@end

// what a turn's curl depends on besides the finger, in sheet-local coordinates
typedef struct {
  CGPoint start;
  CGSize sheetSize;
  CGFloat radiusMax;
  CGFloat bendIn;
} RNCPageCurlTurnGeometry;

// the curl a finger position gives
typedef struct {
  // the grabbed point's folded-over image, before the settle speed-up
  CGPoint trackedFinger;
  CGPoint finger;
  CGPoint curlStart;
  CGPoint curlFinger;
  CGFloat radius;
  CGFloat bendStrength;
  CGFloat distance;
  CGFloat room;
  CGFloat foldOffset;
  CGFloat foldX;
  // 0 flat, 1 fully folded over
  CGFloat fold;
} RNCPageCurlPose;

// a turn that has landed while its sheet still curls; the sheet finishes the animation on its own
@interface RNCPageCurlFlight : NSObject
@property (nonatomic, strong) RNCPageCurlSheet *sheet;
@property (nonatomic, copy) NSString *direction;
@property (nonatomic, assign) BOOL reversed;
// the flat pages of the turn's own scene
@property (nonatomic, copy) NSArray<RNCPageCurlPage *> *underPages;
@property (nonatomic, assign) RNCPageCurlTurnGeometry geometry;
@property (nonatomic, assign) CGPoint from;
@property (nonatomic, assign) CGPoint to;
@property (nonatomic, assign) CFTimeInterval startTime;
@property (nonatomic, assign) CFTimeInterval duration;
@property (nonatomic, assign) BOOL fromRest;
@end

@implementation RNCPageCurlFlight
@end

@interface RNCWebViewPageCurl () <UIGestureRecognizerDelegate>
@end

@implementation RNCWebViewPageCurl {
  __weak UIView *_hostView;
  __weak WKWebView *_webView;
  RNCPageCurlRenderer *_renderer;
  // sits above the renderer and swallows every touch while the controller is not idle; the curl pan
  // and touch observer live on the host, so they still see the finger through it
  UIView *_inputBlocker;
  NSMutableDictionary<NSString *, RNCPageCurlSlot *> *_slots;
  UIPanGestureRecognizer *_pan;
  RNCPageCurlTouchObserver *_touchObserver;
  UIColor *_adoptedPaper;
  NSDictionary<NSString *, NSNumber *> *_tuningValues;
  BOOL _enabled;
  BOOL _spread;
  BOOL _edgeEmitted;
  // the bake loop; the controller reports what happened and carries out the effects it returns
  RNCPageCurlStateMachine *_machine;
  // a margin tap the manager handed over, curled once that tap's own touchEnd has come in
  NSString *_pendingTapTurn;
  // margin taps that came in while busy, turned one after another once idle
  NSMutableArray<NSString *> *_queuedTapTurns;
  // the manager's margin tap zones in webview points; a busy controller reads taps on its blocker with them
  BOOL _hasTapZones;
  CGFloat _tapZoneLeft;
  CGFloat _tapZoneRight;
  BOOL _touchHitBlocker;
  NSHashTable<UIGestureRecognizer *> *_knownHolds;
  // UIKit hit-tests once, at touch-down; only a touch it delivered inside the webview is one the
  // manager saw and will answer
  BOOL _touchReachedWebView;
  // a bake step still in flight from a torn-down controller stops; setSpine tears down and re-enables,
  // which _enabled alone cannot tell apart
  NSUInteger _teardownCount;
  // incremented on every touch-down so an in-place current-page refresh drops snapshots taken mid-touch
  NSUInteger _touchGeneration;
  // incremented whenever a full bake, turn, or settle wait supersedes an in-place current refresh
  NSUInteger _fullBakeSerial;
  BOOL _currentRefreshInFlight;
  BOOL _currentRefreshPending;
  // the page the webview rests on; pages count from 0 inside the chunk
  NSInteger _page;
  NSInteger _lastPage;
  NSInteger _chunkIndex;
  BOOL _isLastChunk;
  CGSize _lastSize;
  // the turn in flight, in sheet-local coordinates where the sheet curls from its right edge
  NSString *_turnDirection;
  CGRect _turnSheetRect;
  BOOL _turnMirrored;
  // the grabbed point on the outer edge, the folded-over point that tracks the finger, and where it sits at rest
  CGPoint _turnStart;
  CGPoint _turnFinger;
  CGPoint _turnRest;
  // the touch-down; the finger is tracked relative to it, since the grab point is not under it
  CGPoint _turnTouchDown;
  // how far the finger has moved in the turn's direction since touch-down
  CGFloat _turnDrag;
  CGFloat _turnRadiusMax;
  // 0 flat, 1 fully folded over
  CGFloat _turnFold;
  // a single-sheet turn back starts folded over and flattens out
  BOOL _turnReversed;
  // this pan asked for a direction with no page; stop asking until it ends
  BOOL _turnDeclined;
  // the flat pages of the turn's own scene, before the flying sheets are stacked on it
  NSArray<RNCPageCurlPage *> *_turnUnderPages;
  // landed turns whose sheets still curl, oldest first; all turn the same way
  NSMutableArray<RNCPageCurlFlight *> *_flights;
  CADisplayLink *_flightLink;
  CADisplayLink *_animation;
  CFTimeInterval _animationStart;
  CFTimeInterval _animationDuration;
  CGPoint _animationFrom;
  CGPoint _animationTo;
  BOOL _animationCompletes;
  BOOL _animationFromRest;
}

- (instancetype)initWithHostView:(UIView *)hostView webView:(WKWebView *)webView
{
  if ((self = [super init])) {
    _hostView = hostView;
    _webView = webView;
    _machine = [RNCPageCurlStateMachine new];
    _queuedTapTurns = [NSMutableArray array];
    _flights = [NSMutableArray array];
    _slots = [NSMutableDictionary dictionary];
    for (NSString *slot in @[RNCPageCurlSlotPrevious, RNCPageCurlSlotCurrent, RNCPageCurlSlotNext]) {
      _slots[slot] = [RNCPageCurlSlot new];
      _slots[slot].hasPage = YES;
    }
  }
  return self;
}

- (void)dealloc
{
  [self teardown];
}

#pragma mark - colors

- (void)setPaperColor:(UIColor *)paperColor
{
  _paperColor = paperColor;
  [self applyColors];
}

- (void)setBackColor:(UIColor *)backColor
{
  _backColor = backColor;
  [self applyColors];
}

- (void)setShadowColor:(UIColor *)shadowColor
{
  _shadowColor = shadowColor;
  [self applyColors];
}

- (void)setShadowOpacity:(NSNumber *)shadowOpacity
{
  _shadowOpacity = shadowOpacity;
  [self applyColors];
}

- (void)setHighlightColor:(UIColor *)highlightColor
{
  _highlightColor = highlightColor;
  [self applyColors];
}

- (void)setHighlightOpacity:(NSNumber *)highlightOpacity
{
  _highlightOpacity = highlightOpacity;
  [self applyColors];
}

- (void)setTuning:(NSString *)tuning
{
  _tuning = [tuning copy];
  NSDictionary *parsed = nil;
  if (tuning.length > 0) {
    NSError *error = nil;
    id object = [NSJSONSerialization JSONObjectWithData:[tuning dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&error];
    if ([object isKindOfClass:[NSDictionary class]]) {
      parsed = object;
    } else {
      RNCPageCurlLog(@"[page-curl] tuning ignored: not a JSON object (%@)", error);
    }
  }
  _tuningValues = parsed;
  [self applyTuning];
}

- (double)tune:(NSString *)key
{
  NSNumber *value = _tuningValues[key];
  if (![value isKindOfClass:[NSNumber class]]) {
    value = RNCPageCurlTuningDefaults()[key];
  }
  return value.doubleValue;
}

- (void)applyTuning
{
  if (_renderer == nil) {
    return;
  }
  RNCPageCurlShading shading;
  shading.castWidthFloor = (float)[self tune:@"castWidthFloor"];
  shading.castWidthPerRadius = (float)[self tune:@"castWidthPerRadius"];
  shading.castStrengthFloor = (float)[self tune:@"castStrengthFloor"];
  shading.castSoftness = (float)[self tune:@"castSoftness"];
  shading.aheadNear = (float)[self tune:@"aheadNear"];
  shading.aheadFar = (float)[self tune:@"aheadFar"];
  shading.aheadStrength = (float)[self tune:@"aheadStrength"];
  shading.bendDarken = (float)[self tune:@"bendDarken"];
  shading.crestPosition = (float)[self tune:@"crestPosition"];
  shading.crestWidth = (float)[self tune:@"crestWidth"];
  shading.riseScale = (float)[self tune:@"riseScale"];
  shading.tightFade = (float)[self tune:@"tightFade"];
  shading.backShowThrough = (float)[self tune:@"backShowThrough"];
  _renderer.shading = shading;
  NSMutableString *summary = [NSMutableString string];
  for (NSString *key in [RNCPageCurlTuningDefaults().allKeys sortedArrayUsingSelector:@selector(compare:)]) {
    [summary appendFormat:@" %@=%g", key, [self tune:key]];
  }
  for (NSString *key in _tuningValues) {
    if (RNCPageCurlTuningDefaults()[key] == nil) {
      [summary appendFormat:@" (unknown %@)", key];
    }
  }
  RNCPageCurlLog(@"[page-curl] tuning:%@", summary);
  if (!_renderer.hidden) {
    [_renderer setNeedsDisplay];
  }
}

- (void)applyColors
{
  if (_renderer == nil) {
    return;
  }
  UIColor *paper = _paperColor ?: _adoptedPaper ?: [UIColor whiteColor];
  _renderer.paperColor = paper;
  _renderer.backColor = _backColor ?: RNCPageCurlFadedPaper(paper);
  _renderer.shadowColor = _shadowColor ?: [UIColor blackColor];
  _renderer.shadowOpacity = _shadowOpacity != nil ? _shadowOpacity.doubleValue : 0.35;
  _renderer.highlightColor = _highlightColor ?: [UIColor whiteColor];
  _renderer.highlightOpacity = _highlightOpacity != nil ? _highlightOpacity.doubleValue : 0.2;
  RNCPageCurlLog(@"[page-curl] colors paper=%@ back=%@ shadow=%@@%.2f highlight=%@@%.2f", _renderer.paperColor, _renderer.backColor,
        _renderer.shadowColor, _renderer.shadowOpacity, _renderer.highlightColor, _renderer.highlightOpacity);
  if (!_renderer.hidden) {
    [_renderer setNeedsDisplay];
  }
}

- (void)adoptPaperColorFrom:(UIImage *)image
{
  CGImageRef cg = image.CGImage;
  if (cg == nil) {
    return;
  }
  unsigned char pixel[4] = {255, 255, 255, 255};
  CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
  CGContextRef context = CGBitmapContextCreate(pixel, 1, 1, 8, 4, colorSpace, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  if (context != nil) {
    // top-left corner is page margin in every layout we ship
    CGImageRef corner = CGImageCreateWithImageInRect(cg, CGRectMake(2, 2, 1, 1));
    CGContextDrawImage(context, CGRectMake(0, 0, 1, 1), corner);
    CGImageRelease(corner);
    CGContextRelease(context);
  }
  CGColorSpaceRelease(colorSpace);
  _adoptedPaper = [UIColor colorWithRed:pixel[0] / 255.0 green:pixel[1] / 255.0 blue:pixel[2] / 255.0 alpha:1];
  [self applyColors];
}

#pragma mark - lifecycle

- (void)emit:(NSString *)type direction:(NSString *)direction detail:(NSString *)detail
{
  RNCPageCurlLog(@"[page-curl] emit type=%@ direction=%@ detail=%@", type, direction, detail);
  if (self.onEvent) {
    self.onEvent(@{
      @"type": type,
      @"direction": direction ?: @"",
      @"detail": detail ?: @"",
    });
  }
}

- (void)setEnabled:(BOOL)enabled
{
  RNCPageCurlLog(@"[page-curl] setEnabled %d (was %d) host=%@ web=%@", enabled, _enabled, _hostView, _webView);
  if (enabled == _enabled) {
    return;
  }
  if (!enabled) {
    [self teardown];
    return;
  }
  UIView *host = _hostView;
  if (host == nil || _webView == nil) {
    RNCPageCurlLog(@"[page-curl] cannot enable: host or webview missing");
    return;
  }
  _enabled = YES;
  _spread = [self.spine isEqualToString:@"middle"];
  RNCPageCurlLog(@"[page-curl] spine prop=%@ -> spread=%d", self.spine, _spread);

  _renderer = [[RNCPageCurlRenderer alloc] initWithFrame:host.bounds];
  _renderer.hidden = YES;
  [host addSubview:_renderer];
  _inputBlocker = [[UIView alloc] initWithFrame:host.bounds];
  _inputBlocker.backgroundColor = [UIColor clearColor];
  _inputBlocker.hidden = YES;
  [host addSubview:_inputBlocker];
  [self applyColors];
  [self applyTuning];
  [self showCover];
  [self apply:[_machine enable]];
  // the manager hands margin taps over only once it knows this controller curls them
  [self callBridge:@"nativePageCurlAnimateTaps" argument:nil completion:^(BOOL ok, id result) {}];

  __weak __typeof(self) weakSelf = self;
  _touchObserver = [RNCPageCurlTouchObserver new];
  _touchObserver.cancelsTouchesInView = NO;
  _touchObserver.delaysTouchesBegan = NO;
  _touchObserver.delaysTouchesEnded = NO;
  _touchObserver.onTouchesBegan = ^{
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    UIView *hit = strongSelf->_touchObserver.touch.view;
    strongSelf->_touchGeneration += 1;
    strongSelf->_touchReachedWebView = hit != nil && strongSelf->_webView != nil && [hit isDescendantOfView:strongSelf->_webView];
    strongSelf->_touchHitBlocker = hit != nil && hit == strongSelf->_inputBlocker;
    RNCPageCurlLog(@"[page-curl] touches began; state=%@ reachedWebView=%d", RNCPageCurlStateName(strongSelf->_machine.state), strongSelf->_touchReachedWebView);
    [strongSelf makeWebPansYieldToCurl];
    [strongSelf emit:@"touch" direction:nil detail:nil];
  };
  _touchObserver.onTouchesEnded = ^(BOOL cancelled) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    BOOL moved = strongSelf->_touchObserver.moved;
    BOOL quick = CACurrentMediaTime() - strongSelf->_touchObserver.startTime < RNCPageCurlTapSeconds;
    RNCPageCurlLog(@"[page-curl] touches ended; moved=%d quick=%d cancelled=%d state=%@ reachedWebView=%d", moved, quick, cancelled,
                   RNCPageCurlStateName(strongSelf->_machine.state), strongSelf->_touchReachedWebView);
    if (!cancelled && !moved && quick && strongSelf->_touchReachedWebView && strongSelf->_machine.state == RNCPageCurlStateIdle) {
      [strongSelf apply:[strongSelf->_machine tapped]];
      [strongSelf emit:@"tap" direction:nil detail:nil];
      return;
    }
    if (!cancelled && !moved && quick && strongSelf->_touchHitBlocker) {
      [strongSelf queueTapTurnAt:strongSelf->_touchObserver.startPoint];
    }
    if (strongSelf->_currentRefreshPending && strongSelf->_machine.state == RNCPageCurlStateIdle) {
      [strongSelf refreshCurrentSlotInPlace];
    }
  };
  [host addGestureRecognizer:_touchObserver];

  _knownHolds = [NSHashTable weakObjectsHashTable];
  _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
  _pan.maximumNumberOfTouches = 1;
  _pan.delegate = self;
  [host addGestureRecognizer:_pan];
  RNCPageCurlLog(@"[page-curl] attached pan %@ to host", _pan);
  [self makeWebPansYieldToCurl];
}

// touch scrolling off in every scroll view inside the webview (rescanned at each touch-down: WebKit
// adds more as chunks load) and its pans wait for the curl pan; not undone, the caller remounts.
// The curl pan itself waits for WebKit's long holds (the selection loupe at 0.5s, link lift at
// 0.65s) and UIKit's text-selection handle/refinement recognizers: a hold fails as soon as the
// finger moves, and handle drags fail when no handle is touched, so a normal swipe still curls at
// once while selection gestures win. The short holds (tap highlight at 0.12s) and generic web pans
// keep waiting on the curl pan.
RNCPageCurlWebGestureDisposition RNCPageCurlClassifyWebGesture(UIGestureRecognizer *recognizer)
{
  NSString *className = NSStringFromClass([recognizer class]);
  if ([className containsString:@"Loupe"] ||
      [className containsString:@"TextRangeAdjustment"] ||
      [className containsString:@"TextRefinement"]) {
    return RNCPageCurlWebGesturePrecedeCurl;
  }
  if ([recognizer isKindOfClass:[UILongPressGestureRecognizer class]]) {
    UILongPressGestureRecognizer *hold = (UILongPressGestureRecognizer *)recognizer;
    return hold.minimumPressDuration >= RNCPageCurlIntentHoldSeconds
        ? RNCPageCurlWebGesturePrecedeCurl
        : RNCPageCurlWebGestureYieldToCurl;
  }
  if ([recognizer isKindOfClass:[UIPanGestureRecognizer class]]) {
    return RNCPageCurlWebGestureYieldToCurl;
  }
  return RNCPageCurlWebGestureIgnore;
}

BOOL RNCPageCurlShouldRefusePanForHold(
    BOOL hasActiveTouch, BOOL moved, CFTimeInterval startTime, CFTimeInterval firstMoveTime, CFTimeInterval now)
{
  if (!hasActiveTouch || startTime <= 0) {
    return YES;
  }
  CFTimeInterval heldUntil = moved ? firstMoveTime : now;
  return heldUntil - startTime >= RNCPageCurlIntentHoldSeconds;
}

- (void)makeWebPansYieldToCurl
{
  if (_webView == nil || _pan == nil) {
    return;
  }
  NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:_webView];
  NSUInteger recognizers = 0;
  NSUInteger holds = 0;
  NSUInteger scrollViews = 0;
  while (stack.count > 0) {
    UIView *view = stack.lastObject;
    [stack removeLastObject];
    if ([view isKindOfClass:[UIScrollView class]]) {
      UIScrollView *scrollView = (UIScrollView *)view;
      if (scrollView.scrollEnabled) {
        scrollView.scrollEnabled = NO;
        scrollViews += 1;
      }
    }
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
      if (recognizer == _pan) {
        continue;
      }
      RNCPageCurlWebGestureDisposition disposition = RNCPageCurlClassifyWebGesture(recognizer);
      if (disposition == RNCPageCurlWebGesturePrecedeCurl) {
        if (![_knownHolds containsObject:recognizer]) {
          [_knownHolds addObject:recognizer];
          UILongPressGestureRecognizer *hold = [recognizer isKindOfClass:[UILongPressGestureRecognizer class]]
              ? (UILongPressGestureRecognizer *)recognizer : nil;
          RNCPageCurlLog(@"[page-curl] curl pan waits on %@ (%.2fs, %.0fpt)", NSStringFromClass([recognizer class]),
                hold != nil ? hold.minimumPressDuration : 0.0, hold != nil ? hold.allowableMovement : 0.0);
        }
        [_pan requireGestureRecognizerToFail:recognizer];
        holds += 1;
      } else if (disposition == RNCPageCurlWebGestureYieldToCurl) {
        [recognizer requireGestureRecognizerToFail:_pan];
        recognizers += 1;
      }
    }
    [stack addObjectsFromArray:view.subviews];
  }
  RNCPageCurlLog(@"[page-curl] web scrolling off: %lu scroll views changed, %lu recognizers yield to the curl pan, which waits on %lu holds",
        (unsigned long)scrollViews, (unsigned long)recognizers, (unsigned long)holds);
}

- (void)setSpine:(NSString *)spine
{
  if ([_spine isEqualToString:spine] || (_spine == nil && spine == nil)) {
    return;
  }
  _spine = [spine copy];
  RNCPageCurlLog(@"[page-curl] spine changed to %@ (enabled=%d)", spine, _enabled);
  if (_enabled) {
    [self teardown];
    [self setEnabled:YES];
    [self requestRebake:@"spine change"];
  }
}

// bakes no longer match the page; the manager settles again once the page has painted
- (void)requestRebake:(NSString *)reason
{
  RNCPageCurlLog(@"[page-curl] rebake requested (%@) state=%@", reason, RNCPageCurlStateName(_machine.state));
  [self dropFlights];
  [self apply:[_machine rebakeRequested:reason]];
}

- (void)teardown
{
  RNCPageCurlLog(@"[page-curl] teardown");
  _enabled = NO;
  _teardownCount += 1;
  [_machine teardown];
  [self stopAnimation];
  [self dropFlights];
  if (_pan != nil) {
    [_pan.view removeGestureRecognizer:_pan];
    _pan = nil;
    _knownHolds = nil;
  }
  if (_touchObserver != nil) {
    [_touchObserver.view removeGestureRecognizer:_touchObserver];
    _touchObserver = nil;
  }
  [_renderer removeFromSuperview];
  _renderer = nil;
  [_inputBlocker removeFromSuperview];
  _inputBlocker = nil;
  _turnDirection = nil;
  _pendingTapTurn = nil;
  [_queuedTapTurns removeAllObjects];
  _hasTapZones = NO;
  _edgeEmitted = NO;
  _currentRefreshInFlight = NO;
  _currentRefreshPending = NO;
}

- (void)layoutWithBounds:(CGRect)bounds
{
  if (_renderer == nil) {
    return;
  }
  _renderer.frame = bounds;
  _inputBlocker.frame = bounds;
  BOOL resized = !CGSizeEqualToSize(_lastSize, CGSizeZero) && !CGSizeEqualToSize(_lastSize, bounds.size);
  _lastSize = bounds.size;
  if (resized) {
    [self requestRebake:@"resize"];
  }
}

#pragma mark - slots

- (RNCPageCurlSlot *)slot:(NSString *)name
{
  return _slots[name] ?: _slots[RNCPageCurlSlotCurrent];
}

// after a turn the displayed slot becomes "current" and the two others rotate with it;
// the slot that fell off the far side is the only one that needs a new bake
- (void)rotateSlotsToward:(NSString *)direction
{
  RNCPageCurlSlot *previous = _slots[RNCPageCurlSlotPrevious];
  RNCPageCurlSlot *current = _slots[RNCPageCurlSlotCurrent];
  RNCPageCurlSlot *next = _slots[RNCPageCurlSlotNext];
  if ([direction isEqualToString:RNCPageCurlSlotNext]) {
    _slots[RNCPageCurlSlotPrevious] = current;
    _slots[RNCPageCurlSlotCurrent] = next;
    _slots[RNCPageCurlSlotNext] = previous;
    [self blankSlot:RNCPageCurlSlotNext];
  } else {
    _slots[RNCPageCurlSlotNext] = current;
    _slots[RNCPageCurlSlotCurrent] = previous;
    _slots[RNCPageCurlSlotPrevious] = next;
    [self blankSlot:RNCPageCurlSlotPrevious];
  }
  RNCPageCurlLog(@"[page-curl] rotated slots toward %@", direction);
}

- (void)bakeImage:(UIImage *)image intoSlot:(NSString *)name
{
  RNCPageCurlSlot *slot = [self slot:name];
  slot.texture = image != nil ? [_renderer textureFromImage:image] : nil;
  slot.hasPage = YES;
}

- (void)clearSlot:(NSString *)name
{
  RNCPageCurlLog(@"[page-curl] clear slot=%@ (no page)", name);
  [self slot:name].texture = nil;
  [self slot:name].hasPage = NO;
}

- (void)blankSlot:(NSString *)name
{
  RNCPageCurlLog(@"[page-curl] blank slot=%@ (page exists, not baked)", name);
  [self slot:name].texture = nil;
  [self slot:name].hasPage = YES;
}

- (void)blankAllSlots
{
  for (NSString *slot in @[RNCPageCurlSlotPrevious, RNCPageCurlSlotCurrent, RNCPageCurlSlotNext]) {
    [self blankSlot:slot];
  }
}

#pragma mark - scenes

- (CGRect)fullTexRect
{
  return CGRectMake(0, 0, 1, 1);
}

- (CGRect)leftTexRect
{
  return CGRectMake(0, 0, 0.5, 1);
}

- (CGRect)rightTexRect
{
  return CGRectMake(0.5, 0, 0.5, 1);
}

- (CGRect)leftHalf
{
  CGRect bounds = _renderer.bounds;
  return CGRectMake(0, 0, bounds.size.width / 2, bounds.size.height);
}

- (CGRect)rightHalf
{
  CGRect bounds = _renderer.bounds;
  return CGRectMake(bounds.size.width / 2, 0, bounds.size.width / 2, bounds.size.height);
}

- (NSArray<RNCPageCurlPage *> *)coverPages
{
  RNCPageCurlSlot *current = [self slot:RNCPageCurlSlotCurrent];
  return @[[RNCPageCurlPage pageWithTexture:current.texture rect:_renderer.bounds texRect:[self fullTexRect]]];
}

// the current bake, flat, covering the whole view, under any sheets still curling
- (void)showCover
{
  _renderer.sheet = nil;
  _renderer.sheetBackTexture = nil;
  _renderer.curling = NO;
  [self composeScene];
  [_renderer draw];
}

// stacks the sheets the way paper lies: on their own side of the spine the older is on top, past it the newer
// lands on top, and a single sheet turning back lays each newer page over the last
- (void)composeScene
{
  if (_renderer == nil) {
    return;
  }
  BOOL hasTurn = _turnDirection != nil;
  if (_flights.count == 0) {
    _renderer.flyingSheets = nil;
    _renderer.sheetLayer = 0;
    _renderer.sheetLayerPastSpine = 0;
    _renderer.underPages = hasTurn ? _turnUnderPages : [self coverPages];
    return;
  }
  RNCPageCurlFlight *oldest = _flights.firstObject;
  BOOL reversed = oldest.reversed;
  NSUInteger count = _flights.count + (hasTurn ? 1 : 0);
  NSMutableArray<RNCPageCurlSheet *> *sheets = [NSMutableArray array];
  [_flights enumerateObjectsUsingBlock:^(RNCPageCurlFlight *flight, NSUInteger index, BOOL *stop) {
    flight.sheet.layer = reversed ? index : count - 1 - index;
    flight.sheet.layerPastSpine = index;
    [sheets addObject:flight.sheet];
  }];
  _renderer.flyingSheets = sheets;
  _renderer.sheetLayer = reversed ? count - 1 : 0;
  _renderer.sheetLayerPastSpine = count - 1;
  // the flat pages come from the turns that still uncover them
  NSArray<RNCPageCurlPage *> *oldestUnder = oldest.underPages;
  NSArray<RNCPageCurlPage *> *newestUnder = hasTurn ? _turnUnderPages : _flights.lastObject.underPages;
  if (!_spread || oldestUnder.count < 2 || newestUnder.count < 2) {
    _renderer.underPages = reversed ? oldestUnder : newestUnder;
  } else if ([oldest.direction isEqualToString:RNCPageCurlSlotNext]) {
    _renderer.underPages = @[oldestUnder[0], newestUnder[1]];
  } else {
    _renderer.underPages = @[newestUnder[0], oldestUnder[1]];
  }
}

// pages of the turn toward `direction`: what lies underneath, the sheet and what is on its back
- (void)showTurnScene:(NSString *)direction
{
  BOOL next = [direction isEqualToString:RNCPageCurlSlotNext];
  RNCPageCurlSlot *current = [self slot:RNCPageCurlSlotCurrent];
  RNCPageCurlSlot *target = [self slot:direction];
  // one sheet hinged at the left edge turns back by unfolding, so only the spread's turn back is mirrored
  _turnMirrored = _spread && !next;
  _renderer.mirrored = _turnMirrored;
  if (!_spread) {
    if (next) {
      _turnUnderPages = @[[RNCPageCurlPage pageWithTexture:target.texture rect:_renderer.bounds texRect:[self fullTexRect]]];
      _renderer.sheet = [RNCPageCurlPage pageWithTexture:current.texture rect:_renderer.bounds texRect:[self fullTexRect]];
    } else {
      _turnUnderPages = @[[RNCPageCurlPage pageWithTexture:current.texture rect:_renderer.bounds texRect:[self fullTexRect]]];
      _renderer.sheet = [RNCPageCurlPage pageWithTexture:target.texture rect:_renderer.bounds texRect:[self fullTexRect]];
    }
    _renderer.sheetBackTexture = nil;
  } else if (next) {
    _turnUnderPages = @[
      [RNCPageCurlPage pageWithTexture:current.texture rect:[self leftHalf] texRect:[self leftTexRect]],
      [RNCPageCurlPage pageWithTexture:target.texture rect:[self rightHalf] texRect:[self rightTexRect]],
    ];
    _renderer.sheet = [RNCPageCurlPage pageWithTexture:current.texture rect:[self rightHalf] texRect:[self rightTexRect]];
    _renderer.sheetBackTexture = target.texture;
    _renderer.sheetBackTexRect = [self leftTexRect];
  } else {
    _turnUnderPages = @[
      [RNCPageCurlPage pageWithTexture:target.texture rect:[self leftHalf] texRect:[self leftTexRect]],
      [RNCPageCurlPage pageWithTexture:current.texture rect:[self rightHalf] texRect:[self rightTexRect]],
    ];
    _renderer.sheet = [RNCPageCurlPage pageWithTexture:current.texture rect:[self leftHalf] texRect:[self leftTexRect]];
    _renderer.sheetBackTexture = target.texture;
    _renderer.sheetBackTexRect = [self rightTexRect];
  }
  _renderer.curling = YES;
  _turnSheetRect = _renderer.sheet.rect;
  [self composeScene];
  NSMutableString *scene = [NSMutableString string];
  for (RNCPageCurlPage *page in _turnUnderPages) {
    [scene appendFormat:@" under rect=%@ tex=%@ %@;", NSStringFromCGRect(page.rect), NSStringFromCGRect(page.texRect), page.texture ? @"image" : @"paper"];
  }
  [scene appendFormat:@" sheet rect=%@ tex=%@ %@ back=%@ %@", NSStringFromCGRect(_turnSheetRect), NSStringFromCGRect(_renderer.sheet.texRect),
   _renderer.sheet.texture ? @"image" : @"paper", NSStringFromCGRect(_renderer.sheetBackTexRect), _renderer.sheetBackTexture ? @"image" : @"color"];
  RNCPageCurlLog(@"[page-curl] scene %@ mirrored=%d:%@", direction, _turnMirrored, scene);
}

#pragma mark - webview bridge

- (void)snapshotIntoSlot:(NSString *)slot completion:(void (^)(BOOL ok))completion
{
  WKWebView *webView = _webView;
  if (webView == nil) {
    RNCPageCurlLog(@"[page-curl] snapshot slot=%@ failed: webview missing", slot);
    completion(NO);
    return;
  }
  WKSnapshotConfiguration *config = [WKSnapshotConfiguration new];
  config.afterScreenUpdates = YES;
  CFTimeInterval start = CACurrentMediaTime();
  NSUInteger teardownCount = _teardownCount;
  __weak __typeof(self) weakSelf = self;
  [webView takeSnapshotWithConfiguration:config completionHandler:^(UIImage *image, NSError *error) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    double ms = (CACurrentMediaTime() - start) * 1000.0;
    RNCPageCurlLog(@"[page-curl] snapshot slot=%@ took %.1fms image=%@ error=%@", slot, ms, NSStringFromCGSize(image.size), error);
    if (teardownCount != strongSelf->_teardownCount) {
      RNCPageCurlLog(@"[page-curl] snapshot slot=%@ dropped: the controller was torn down", slot);
      completion(NO);
      return;
    }
    if (error != nil || image == nil) {
      completion(NO);
      return;
    }
    [strongSelf bakeImage:image intoSlot:slot];
    if ([slot isEqualToString:RNCPageCurlSlotCurrent] && strongSelf->_paperColor == nil) {
      [strongSelf adoptPaperColorFrom:image];
    }
    completion(YES);
  }];
}

// window.s.<fn>(argument) in the content frame: the manager's own methods, awaited when they return a promise
- (void)callBridge:(NSString *)fn argument:(id)argument completion:(void (^)(BOOL ok, id result))completion
{
  WKWebView *webView = _webView;
  if (webView == nil) {
    RNCPageCurlLog(@"[page-curl] bridge %@(%@) failed: webview missing", fn, argument);
    completion(NO, nil);
    return;
  }
  NSString *body = [NSString stringWithFormat:
      @"if (!window.s || !window.s.%@) { throw new Error('scrolling manager has no %@'); }"
       "return await window.s.%@(argument);", fn, fn, fn];
  CFTimeInterval start = CACurrentMediaTime();
  [webView callAsyncJavaScript:body
                     arguments:@{@"argument": argument ?: [NSNull null]}
                       inFrame:nil
                inContentWorld:WKContentWorld.pageWorld
             completionHandler:^(id result, NSError *error) {
    double ms = (CACurrentMediaTime() - start) * 1000.0;
    RNCPageCurlLog(@"[page-curl] bridge %@(%@) took %.1fms result=%@ error=%@", fn, argument, ms, result, error);
    completion(error == nil, result);
  }];
}

#pragma mark - bakes

- (RNCPageCurlStep)stepSnapshot:(NSString *)slot
{
  __weak __typeof(self) weakSelf = self;
  return ^(void (^done)(BOOL)) {
    [weakSelf snapshotIntoSlot:slot completion:^(BOOL ok) {
      __strong __typeof(weakSelf) strongSelf = weakSelf;
      if (strongSelf == nil) {
        done(NO);
        return;
      }
      // a neighbor that failed to bake stays blank and is not curled onto; a failed current bake has no cover to show
      if (!ok && ![slot isEqualToString:RNCPageCurlSlotCurrent]) {
        [strongSelf blankSlot:slot];
        done(YES);
        return;
      }
      done(ok);
    }];
  };
}

// parks the webview on a page of the current chunk; done once that page has painted
- (RNCPageCurlStep)stepJumpToPage:(NSInteger)page
{
  __weak __typeof(self) weakSelf = self;
  return ^(void (^done)(BOOL)) {
    [weakSelf callBridge:@"nativePageCurlJump" argument:@(page) completion:^(BOOL ok, id result) {
      done(ok);
    }];
  };
}

- (RNCPageCurlStep)stepBlock:(void (^)(void))block
{
  return ^(void (^done)(BOOL)) {
    block();
    done(YES);
  };
}

// a bake runs every step to the end; only a teardown stops it, and then it stops without reporting
- (void)runSteps:(NSArray<RNCPageCurlStep> *)steps index:(NSUInteger)index teardownCount:(NSUInteger)teardownCount completion:(void (^)(BOOL ok))completion
{
  if (teardownCount != _teardownCount) {
    RNCPageCurlLog(@"[page-curl] bake stopped at step %lu: controller torn down", (unsigned long)index);
    return;
  }
  if (index >= steps.count) {
    completion(YES);
    return;
  }
  __weak __typeof(self) weakSelf = self;
  steps[index](^(BOOL ok) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    if (teardownCount != strongSelf->_teardownCount) {
      RNCPageCurlLog(@"[page-curl] bake stopped after step %lu: controller torn down", (unsigned long)index);
      return;
    }
    if (!ok) {
      completion(NO);
      return;
    }
    [strongSelf runSteps:steps index:index + 1 teardownCount:teardownCount completion:completion];
  });
}

// the slot beyond the target page: baked from this chunk, from the neighbouring chunk's edge page
// through the manager's own chunk switch (blank paper if refused), or cleared at the ends of the book
- (void)addNeighborStepsForPage:(NSInteger)page direction:(NSString *)direction to:(NSMutableArray<RNCPageCurlStep> *)steps
{
  BOOL next = [direction isEqualToString:RNCPageCurlSlotNext];
  NSInteger neighbor = next ? page + 1 : page - 1;
  BOOL exists = next ? page < _lastPage : page > 0;
  BOOL beyondChunk = next ? !_isLastChunk : _chunkIndex > 0;
  if (exists) {
    [steps addObject:[self stepJumpToPage:neighbor]];
    [steps addObject:[self stepSnapshot:direction]];
    return;
  }
  __weak __typeof(self) weakSelf = self;
  if (!beyondChunk) {
    [steps addObject:[self stepBlock:^{
      [weakSelf clearSlot:direction];
    }]];
    return;
  }
  // peek, snapshot and unpeek are one step, so the manager is never left peeked between steps
  [steps addObject:^(void (^done)(BOOL)) {
    [weakSelf callBridge:@"nativePageCurlPeek" argument:direction completion:^(BOOL ok, id result) {
      __strong __typeof(weakSelf) strongSelf = weakSelf;
      if (strongSelf == nil) {
        return;
      }
      if (!ok || ![result isKindOfClass:[NSNumber class]] || ![result boolValue]) {
        RNCPageCurlLog(@"[page-curl] peek %@ refused; that side stays blank", direction);
        [strongSelf blankSlot:direction];
        done(YES);
        return;
      }
      [strongSelf snapshotIntoSlot:direction completion:^(BOOL snapped) {
        __strong __typeof(weakSelf) innerSelf = weakSelf;
        if (!snapped && innerSelf != nil) {
          [innerSelf blankSlot:direction];
        }
        [weakSelf callBridge:@"nativePageCurlUnpeek" argument:nil completion:^(BOOL unpeeked, id unpeekResult) {
          done(unpeeked);
        }];
      }];
    }];
  }];
}

// every slot from scratch, or with `onlyToward` just the one beyond the page that a turn there exposed;
// the settle says which page the webview rests on
- (void)runBakeWithSettle:(NSDictionary *)settle onlyToward:(NSString *)onlyToward
{
  _edgeEmitted = NO;
  _page = [settle[@"page"] integerValue];
  _lastPage = [settle[@"totalPages"] integerValue];
  _chunkIndex = [settle[@"chunkIndex"] integerValue];
  _isLastChunk = [settle[@"isLastChunk"] boolValue];
  NSUInteger teardownCount = _teardownCount;
  CFTimeInterval start = CACurrentMediaTime();
  RNCPageCurlLog(@"[page-curl] bake start page=%ld/%ld chunk=%ld last=%d only=%@", (long)_page, (long)_lastPage, (long)_chunkIndex, _isLastChunk,
                 onlyToward ?: @"-");

  __weak __typeof(self) weakSelf = self;
  NSMutableArray<RNCPageCurlStep> *steps = [NSMutableArray array];
  if (onlyToward != nil) {
    [self addNeighborStepsForPage:_page direction:onlyToward to:steps];
    // also when nothing moved: the baked labels in the page still name the page the last bake ended on
    [steps addObject:[self stepJumpToPage:_page]];
    [self runSteps:steps index:0 teardownCount:teardownCount completion:^(BOOL ok) {
      __strong __typeof(weakSelf) strongSelf = weakSelf;
      if (strongSelf == nil) {
        return;
      }
      RNCPageCurlLog(@"[page-curl] bake of the %@ slot %@ in %.1fms", onlyToward, ok ? @"done" : @"FAILED", (CACurrentMediaTime() - start) * 1000.0);
      [strongSelf apply:[strongSelf->_machine bakeFinished:ok]];
    }];
    return;
  }
  // a relayout may have left the webview on another page
  [steps addObject:[self stepJumpToPage:_page]];
  [steps addObject:[self stepSnapshot:RNCPageCurlSlotCurrent]];
  [steps addObject:[self stepBlock:^{
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    [strongSelf showCover];
    strongSelf->_renderer.hidden = NO;
  }]];
  BOOL moved = _page < _lastPage || _page > 0;
  [self addNeighborStepsForPage:_page direction:RNCPageCurlSlotNext to:steps];
  [self addNeighborStepsForPage:_page direction:RNCPageCurlSlotPrevious to:steps];
  if (moved) {
    [steps addObject:[self stepJumpToPage:_page]];
  }
  [self runSteps:steps index:0 teardownCount:teardownCount completion:^(BOOL ok) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    RNCPageCurlLog(@"[page-curl] bake %@ in %.1fms", ok ? @"done" : @"FAILED", (CACurrentMediaTime() - start) * 1000.0);
    [strongSelf apply:[strongSelf->_machine bakeFinished:ok]];
  }];
}

// Re-snapshots only the current slot while the webview stays stationary and interactive;
// never raises the input blocker, and defers/retries if a finger touches down mid-snapshot.
- (void)refreshCurrentSlotInPlace
{
  WKWebView *webView = _webView;
  if (webView == nil || _renderer == nil || _machine.state != RNCPageCurlStateIdle) {
    return;
  }
  if (_touchObserver.touch != nil || [self panActive] || _turnDirection != nil) {
    _currentRefreshPending = YES;
    RNCPageCurlLog(@"[page-curl] current-only refresh deferred: touch active");
    return;
  }
  if (_currentRefreshInFlight) {
    _currentRefreshPending = YES;
    return;
  }
  _currentRefreshInFlight = YES;
  _currentRefreshPending = NO;
  WKSnapshotConfiguration *config = [WKSnapshotConfiguration new];
  config.afterScreenUpdates = YES;
  CFTimeInterval start = CACurrentMediaTime();
  NSUInteger teardownCount = _teardownCount;
  NSUInteger fullBakeSerial = _fullBakeSerial;
  NSUInteger touchGeneration = _touchGeneration;
  __weak __typeof(self) weakSelf = self;
  [webView takeSnapshotWithConfiguration:config completionHandler:^(UIImage *image, NSError *error) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil) {
      return;
    }
    strongSelf->_currentRefreshInFlight = NO;
    double ms = (CACurrentMediaTime() - start) * 1000.0;
    if (teardownCount != strongSelf->_teardownCount) {
      return;
    }
    if (strongSelf->_fullBakeSerial != fullBakeSerial) {
      RNCPageCurlLog(@"[page-curl] current-only snapshot dropped (%.1fms): superseded", ms);
      return;
    }
    if (strongSelf->_machine.state != RNCPageCurlStateIdle ||
        strongSelf->_touchGeneration != touchGeneration ||
        strongSelf->_touchObserver.touch != nil) {
      RNCPageCurlLog(@"[page-curl] current-only snapshot dropped (%.1fms): touch interrupted", ms);
      strongSelf->_currentRefreshPending = YES;
      if (strongSelf->_machine.state == RNCPageCurlStateIdle && strongSelf->_touchObserver.touch == nil) {
        [strongSelf refreshCurrentSlotInPlace];
      }
      return;
    }
    if (error == nil && image != nil) {
      [strongSelf bakeImage:image intoSlot:RNCPageCurlSlotCurrent];
      if (strongSelf->_paperColor == nil) {
        [strongSelf adoptPaperColorFrom:image];
      }
      RNCPageCurlLog(@"[page-curl] current-only snapshot done in %.1fms", ms);
    } else {
      RNCPageCurlLog(@"[page-curl] current-only snapshot failed in %.1fms error=%@", ms, error);
    }
    if (strongSelf->_currentRefreshPending) {
      [strongSelf refreshCurrentSlotInPlace];
    }
  }];
}

#pragma mark - messages from the content frame

- (void)handleMessage:(NSDictionary *)message
{
  NSString *type = message[@"type"];
  RNCPageCurlLog(@"[page-curl] message %@ (%@)", message, _machine.summary);
  if (_renderer == nil) {
    return;
  }
  if ([type isEqualToString:@"settled"]) {
    [self emit:@"settled" direction:nil detail:[NSString stringWithFormat:@"page %@/%@ chunk %@", message[@"page"], message[@"totalPages"], message[@"chunkIndex"]]];
    [self apply:[_machine settled:message]];
    return;
  }
  if ([type isEqualToString:@"unsettled"]) {
    [self apply:[_machine unsettled]];
    return;
  }
  if ([type isEqualToString:@"tapTurn"]) {
    _pendingTapTurn = [message[@"direction"] isEqualToString:@"previous"] ? RNCPageCurlSlotPrevious : RNCPageCurlSlotNext;
    return;
  }
  if ([type isEqualToString:@"touchEnd"]) {
    [self apply:[_machine touchEnded]];
    [self runPendingTapTurn];
    return;
  }
  if ([type isEqualToString:@"tapZones"]) {
    _hasTapZones = [message[@"left"] isKindOfClass:[NSNumber class]] && [message[@"right"] isKindOfClass:[NSNumber class]];
    _tapZoneLeft = [message[@"left"] doubleValue];
    _tapZoneRight = [message[@"right"] doubleValue];
    return;
  }
  RNCPageCurlLog(@"[page-curl] unknown message type %@", type);
}

- (BOOL)busy
{
  return !_machine.canBeginTurn || _turnDirection != nil || [self panActive];
}

// a margin tap curls like a released flick; while busy it waits its turn, and with nothing baked to curl
// onto it turns the page instantly the way a tap always did
- (void)runPendingTapTurn
{
  NSString *direction = _pendingTapTurn;
  if (direction == nil) {
    return;
  }
  _pendingTapTurn = nil;
  if ([self busy] || [self flightsTurnAwayFrom:direction]) {
    [self queueTapTurn:direction];
    return;
  }
  [self curlTapTurn:direction duration:[self tune:@"tapTurnDuration"]];
}

- (BOOL)flightsTurnAwayFrom:(NSString *)direction
{
  return _flights.count > 0 && ![_flights.firstObject.direction isEqualToString:direction];
}

- (void)curlTapTurn:(NSString *)direction duration:(CFTimeInterval)duration
{
  [self beginTurn:direction from:_touchObserver.startPoint];
  if (_turnDirection != nil) {
    RNCPageCurlLog(@"[page-curl] tap turn toward %@ in %.0fms", direction, duration * 1000);
    [self animateFingerTo:_turnReversed ? _turnStart : [self turnedFinger] duration:duration completes:YES];
    _animationFromRest = YES;
    [self letTurnFlyIfTapsWait];
    return;
  }
  if (![self slot:direction].hasPage) {
    [_queuedTapTurns removeAllObjects];
    return;
  }
  NSString *fn = [direction isEqualToString:RNCPageCurlSlotNext] ? @"instantlyScrollPageDown" : @"instantlyScrollPageUp";
  RNCPageCurlLog(@"[page-curl] tap turn toward %@ not curled (state=%@); %@", direction, RNCPageCurlStateName(_machine.state), fn);
  [self callBridge:fn argument:nil completion:^(BOOL ok, id result) {}];
}

// a tap on the blocker while busy: a margin tap queues its turn, any other tap is dropped
- (void)queueTapTurnAt:(CGPoint)point
{
  if (!_hasTapZones || _webView == nil || _hostView == nil) {
    return;
  }
  CGFloat x = [_hostView convertPoint:point toView:_webView].x;
  NSString *direction = x <= _tapZoneLeft ? RNCPageCurlSlotPrevious : x >= _tapZoneRight ? RNCPageCurlSlotNext : nil;
  if (direction == nil) {
    return;
  }
  [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
  [self queueTapTurn:direction];
}

// a tap the other way takes back the last one still waiting
- (void)queueTapTurn:(NSString *)direction
{
  NSString *last = _queuedTapTurns.lastObject;
  if (last != nil && ![last isEqualToString:direction]) {
    [_queuedTapTurns removeLastObject];
  } else if (_queuedTapTurns.count < RNCPageCurlMaxQueuedTapTurns) {
    [_queuedTapTurns addObject:direction];
  }
  RNCPageCurlLog(@"[page-curl] tap turn toward %@ queued while %@; queue=%@", direction, RNCPageCurlStateName(_machine.state),
                 [_queuedTapTurns componentsJoinedByString:@","]);
  [self letTurnFlyIfTapsWait];
}

- (void)runQueuedTapTurn
{
  if (_queuedTapTurns.count == 0 || [self busy]) {
    return;
  }
  NSString *direction = _queuedTapTurns.firstObject;
  if ([self flightsTurnAwayFrom:direction]) {
    return;
  }
  [_queuedTapTurns removeObjectAtIndex:0];
  // the turns before it keep curling on their own, so a queued tap curls at a tap's full length
  [self curlTapTurn:direction duration:[self tune:@"tapTurnDuration"]];
}

#pragma mark - sheets in flight

// a tap is waiting to turn the same way as the turn now completing: that turn lands at once and its sheet
// finishes curling on its own, so the next page can start curling under it
- (void)letTurnFlyIfTapsWait
{
  NSString *direction = _turnDirection;
  if (direction == nil || _animation == nil || !_animationCompletes || ![_queuedTapTurns.firstObject isEqualToString:direction]) {
    return;
  }
  RNCPageCurlFlight *flight = [RNCPageCurlFlight new];
  RNCPageCurlSheet *sheet = [RNCPageCurlSheet new];
  sheet.page = _renderer.sheet;
  sheet.backTexture = _renderer.sheetBackTexture;
  sheet.backTexRect = _renderer.sheetBackTexRect;
  sheet.mirrored = _turnMirrored;
  sheet.curlStart = _renderer.curlStart;
  sheet.curlFinger = _renderer.curlFinger;
  sheet.curlRadius = _renderer.curlRadius;
  sheet.curlBendStrength = _renderer.curlBendStrength;
  flight.sheet = sheet;
  flight.direction = direction;
  flight.reversed = _turnReversed;
  flight.underPages = _turnUnderPages ?: @[];
  // read before the animation stops: a tap's bend forms over its own longer run
  flight.geometry = [self turnGeometry];
  flight.from = _animationFrom;
  flight.to = _animationTo;
  flight.startTime = _animationStart;
  flight.duration = _animationDuration;
  flight.fromRest = _animationFromRest;
  if (_flights.count >= RNCPageCurlMaxFlights) {
    // the oldest is the furthest along; it drops out a little early
    [_flights removeObjectAtIndex:0];
  }
  [_flights addObject:flight];
  [self stopAnimation];
  RNCPageCurlLog(@"[page-curl] turn %@ lands now and its sheet curls on (%lu curling); queue=%@", direction, (unsigned long)_flights.count,
                 [_queuedTapTurns componentsJoinedByString:@","]);
  if (_flightLink == nil) {
    _flightLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onFlightTick:)];
    [_flightLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
  }
  [self finishTurnCompleted:YES];
}

- (void)onFlightTick:(CADisplayLink *)link
{
  CFTimeInterval now = CACurrentMediaTime();
  NSMutableArray<RNCPageCurlFlight *> *landed = [NSMutableArray array];
  for (RNCPageCurlFlight *flight in _flights) {
    CGFloat t = MIN(1, (now - flight.startTime) / MAX(flight.duration, 0.01));
    CGFloat eased = flight.fromRest ? RNCPageCurlEaseInOut(t) : RNCPageCurlEaseOut(t);
    CGPoint finger = CGPointMake(flight.from.x + (flight.to.x - flight.from.x) * eased, flight.from.y + (flight.to.y - flight.from.y) * eased);
    RNCPageCurlPose pose = [self poseForFinger:finger geometry:flight.geometry];
    flight.sheet.curlStart = pose.curlStart;
    flight.sheet.curlFinger = pose.curlFinger;
    flight.sheet.curlRadius = pose.radius;
    flight.sheet.curlBendStrength = pose.bendStrength;
    if (t >= 1) {
      [landed addObject:flight];
    }
  }
  if (landed.count > 0) {
    [_flights removeObjectsInArray:landed];
    RNCPageCurlLog(@"[page-curl] %lu curling sheet(s) done; %lu still curling", (unsigned long)landed.count, (unsigned long)_flights.count);
    [self composeScene];
    [self flightsChanged];
  }
  [_renderer setNeedsDisplay];
}

// the last sheet done: at rest the webview shows again; a tap the other way may have been waiting for it
- (void)flightsChanged
{
  if (_flights.count > 0) {
    return;
  }
  [_flightLink invalidate];
  _flightLink = nil;
  if (_machine.state == RNCPageCurlStateIdle && _turnDirection == nil) {
    _renderer.hidden = YES;
  }
  [self runQueuedTapTurn];
}

- (void)dropFlights
{
  if (_flights.count == 0 && _flightLink == nil) {
    return;
  }
  RNCPageCurlLog(@"[page-curl] %lu curling sheet(s) dropped", (unsigned long)_flights.count);
  [_flights removeAllObjects];
  [_flightLink invalidate];
  _flightLink = nil;
  [self composeScene];
  if (_machine.state == RNCPageCurlStateIdle && _turnDirection == nil) {
    _renderer.hidden = YES;
  }
}

#pragma mark - effects

// carries out what the machine asked for, in order
- (void)apply:(NSArray<RNCPageCurlEffect *> *)effects
{
  for (RNCPageCurlEffect *effect in effects) {
    switch (effect.kind) {
      case RNCPageCurlEffectEnterState:
        [self enterState:effect.state reason:effect.reason];
        break;
      case RNCPageCurlEffectBake:
        [self runBakeWithSettle:effect.settle onlyToward:effect.direction];
        break;
      case RNCPageCurlEffectRefreshCurrent:
        [self refreshCurrentSlotInPlace];
        break;
      case RNCPageCurlEffectBlankSlots:
        [self blankAllSlots];
        break;
      case RNCPageCurlEffectShowLandedPage:
        [self rotateSlotsToward:effect.direction];
        [self showCover];
        break;
      case RNCPageCurlEffectShowCurrentPage:
        [self showCover];
        break;
      case RNCPageCurlEffectLand:
        [self landToward:effect.direction];
        break;
      case RNCPageCurlEffectRequestSettle:
        [self requestSettleWithToken:effect.token];
        break;
      case RNCPageCurlEffectNote:
        RNCPageCurlLog(@"[page-curl] %@", effect.reason);
        break;
    }
  }
}

- (void)enterState:(RNCPageCurlState)state reason:(NSString *)reason
{
  RNCPageCurlLog(@"[page-curl] -> %@ (%@)", RNCPageCurlStateName(state), reason);
  if (state == RNCPageCurlStateBaking || state == RNCPageCurlStateAnimating || state == RNCPageCurlStateAwaitingSettle) {
    _fullBakeSerial += 1;
    _currentRefreshPending = NO;
  }
  // both overlays follow the state: idle is the webview, bare, with touches reaching it
  _inputBlocker.hidden = state == RNCPageCurlStateIdle;
  if (state == RNCPageCurlStateAwaitingTapResult) {
    NSUInteger serial = _machine.stateSerial;
    NSUInteger teardownCount = _teardownCount;
    __weak __typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(RNCPageCurlTapTimeoutSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      __strong __typeof(weakSelf) strongSelf = weakSelf;
      if (strongSelf != nil && strongSelf->_teardownCount == teardownCount) {
        [strongSelf apply:[strongSelf->_machine tapTimedOutForSerial:serial]];
      }
    });
  }
  if (state == RNCPageCurlStateIdle) {
    // sheets still curling stay on screen over the page; taps go through the renderer to the webview
    _renderer.hidden = _flights.count == 0;
    [self emit:@"ready" direction:nil detail:reason];
    [self beginTurnForPan];
    if (_queuedTapTurns.count > 0) {
      // after the effects that led here have all run
      __weak __typeof(self) weakSelf = self;
      dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf runQueuedTapTurn];
      });
    }
    if (_currentRefreshPending && _touchObserver.touch == nil) {
      [self refreshCurrentSlotInPlace];
    }
  }
}

// the manager turns to the landed page the way a margin tap does; past the chunk edge that is its own chunk switch
- (void)landToward:(NSString *)direction
{
  NSString *fn = [direction isEqualToString:RNCPageCurlSlotNext] ? @"instantlyScrollPageDown" : @"instantlyScrollPageUp";
  RNCPageCurlLog(@"[page-curl] turn landed toward %@; %@", direction, fn);
  NSUInteger teardownCount = _teardownCount;
  __weak __typeof(self) weakSelf = self;
  [self callBridge:fn argument:nil completion:^(BOOL ok, id result) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil || teardownCount != strongSelf->_teardownCount) {
      return;
    }
    // the manager answers NO when it refused the turn (text selected); older content frames answer nothing
    BOOL refused = [result isKindOfClass:[NSNumber class]] && ![result boolValue];
    if (refused) {
      [strongSelf->_queuedTapTurns removeAllObjects];
    }
    [strongSelf apply:[strongSelf->_machine landingFinished:ok && !refused]];
  }];
  // only the manager's settle leaves this state; say so if it has not come
  NSUInteger serial = _machine.stateSerial;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf != nil && strongSelf->_machine.stateSerial == serial) {
      RNCPageCurlLog(@"[page-curl] no settle 3s after landing toward %@; still awaiting it", direction);
    }
  });
}

- (void)requestSettleWithToken:(NSUInteger)token
{
  NSUInteger teardownCount = _teardownCount;
  __weak __typeof(self) weakSelf = self;
  [self callBridge:@"invalidateNativePageCurl" argument:nil completion:^(BOOL ok, id result) {
    __strong __typeof(weakSelf) strongSelf = weakSelf;
    if (strongSelf == nil || teardownCount != strongSelf->_teardownCount) {
      return;
    }
    [strongSelf apply:[strongSelf->_machine settleRequestFinished:ok token:token]];
  }];
}

- (BOOL)panActive
{
  return _pan.state == UIGestureRecognizerStateBegan || _pan.state == UIGestureRecognizerStateChanged;
}

#pragma mark - gestures

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer
{
  if (gestureRecognizer != _pan) {
    return YES;
  }
  if (_touchObserver.touch == nil) {
    RNCPageCurlLog(@"[page-curl] pan refused: no active observed touch");
    return NO;
  }
  CFTimeInterval now = CACurrentMediaTime();
  // A finger that stayed stationary past the intent-hold threshold before moving was meant to
  // interact with text, not turn a page; swipes that began moving early are still allowed.
  if (RNCPageCurlShouldRefusePanForHold(
          YES, _touchObserver.moved, _touchObserver.startTime, _touchObserver.firstMoveTime, now)) {
    CFTimeInterval held = (_touchObserver.moved ? _touchObserver.firstMoveTime : now) - _touchObserver.startTime;
    RNCPageCurlLog(@"[page-curl] pan refused: long hold (%.0fms)", held * 1000);
    return NO;
  }
  // the curl pan claims every drag while the curl is on, so WebKit's pans never scroll the page
  // themselves; if the controller is busy the turn starts once it is idle
  RNCPageCurlLog(@"[page-curl] pan should begin? state=%@", RNCPageCurlStateName(_machine.state));
  return _machine.state != RNCPageCurlStateAnimating;
}

// the active pan's turn, from its original touch-down: the pan's own translation restarts from zero
// where recognition began, and a pan that began while the controller was busy starts here once it is idle
- (void)beginTurnForPan
{
  if (![self panActive] || _turnDirection != nil || _turnDeclined || !_machine.canBeginTurn) {
    return;
  }
  CGPoint touchDown = _touchObserver.startPoint;
  CGPoint location = [_pan locationInView:_hostView];
  CGFloat dx = location.x - touchDown.x;
  if (dx == 0) {
    return;
  }
  [self beginTurn:dx < 0 ? RNCPageCurlSlotNext : RNCPageCurlSlotPrevious from:touchDown];
  _turnDeclined = _turnDirection == nil;
  if (_turnDirection != nil) {
    [_queuedTapTurns removeAllObjects];
    [self moveTurnTo:location];
  }
}

- (void)onPan:(UIPanGestureRecognizer *)pan
{
  CGPoint location = [pan locationInView:_hostView];
  RNCPageCurlLog(@"[page-curl] pan state=%ld location=%.1f,%.1f touchDown=%@ curlState=%@ turn=%@", (long)pan.state, location.x, location.y,
                      NSStringFromCGPoint(_touchObserver.startPoint), RNCPageCurlStateName(_machine.state), _turnDirection);
  BOOL moving = pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged;
  if (_turnDirection == nil && moving) {
    if (!_machine.canBeginTurn && pan.state == UIGestureRecognizerStateBegan) {
      RNCPageCurlLog(@"[page-curl] pan began while %@; holding the drag until idle", RNCPageCurlStateName(_machine.state));
    }
    [self beginTurnForPan];
    return;
  }
  if (_turnDirection == nil) {
    if (pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled ||
        pan.state == UIGestureRecognizerStateFailed) {
      _turnDeclined = NO;
      RNCPageCurlLog(@"[page-curl] pan ended without a turn (state=%@)", RNCPageCurlStateName(_machine.state));
    }
    return;
  }
  if (moving) {
    [self moveTurnTo:location];
    return;
  }
  if (pan.state == UIGestureRecognizerStateEnded) {
    [self releaseTurnWithVelocity:[pan velocityInView:_hostView]];
    return;
  }
  if (pan.state == UIGestureRecognizerStateCancelled || pan.state == UIGestureRecognizerStateFailed) {
    RNCPageCurlLog(@"[page-curl] pan cancelled by the system; the turn cancels");
    [self endTurnCompleting:NO velocity:CGPointZero];
  }
}

#pragma mark - turns

- (void)beginTurn:(NSString *)direction from:(CGPoint)start
{
  RNCPageCurlSlot *target = [self slot:direction];
  if (!target.hasPage) {
    RNCPageCurlLog(@"[page-curl] no page toward %@; no curl", direction);
    return;
  }
  // a page that exists but was never baked is never curled onto: the sheet would lift onto blank paper
  if (target.texture == nil) {
    if (!_edgeEmitted) {
      _edgeEmitted = YES;
      [self emit:@"edge" direction:direction detail:nil];
    }
    RNCPageCurlLog(@"[page-curl] page toward %@ not baked; no curl", direction);
    return;
  }
  if ([self flightsTurnAwayFrom:direction]) {
    RNCPageCurlLog(@"[page-curl] sheets still curling toward %@; no turn toward %@ yet", _flights.firstObject.direction, direction);
    return;
  }
  BOOL next = [direction isEqualToString:RNCPageCurlSlotNext];
  _turnDirection = direction;
  _turnReversed = !next && !_spread;
  [self apply:[_machine turnBegan]];
  [self showTurnScene:direction];
  CGFloat width = _turnSheetRect.size.width;
  CGFloat height = _turnSheetRect.size.height;
  _turnRadiusMax = MIN([self tune:@"radiusMax"], width * [self tune:@"radiusFraction"]);
  _renderer.curlRadiusMax = _turnRadiusMax;
  // the sheet is grabbed under the finger, no closer to the spine than grabFloor of the width, and
  // that point moves exactly as far as the finger does
  CGFloat grabX = MIN(MAX([self localXFor:start.x], width * [self tune:@"grabFloor"]), width);
  _turnStart = CGPointMake(grabX, MIN(MAX(start.y - _turnSheetRect.origin.y, 0), height));
  _turnRest = _turnReversed ? [self turnedFinger] : _turnStart;
  _turnTouchDown = CGPointMake([self localXFor:start.x], start.y - _turnSheetRect.origin.y);
  _turnDrag = 0;
  _renderer.curlStart = _turnStart;
  RNCPageCurlLog(@"[page-curl] turn %@ begins at %@ grab=%@ sheet=%@ mirrored=%d reversed=%d radiusMax=%.0f", direction, NSStringFromCGPoint(start),
        NSStringFromCGPoint(_turnStart), NSStringFromCGRect(_turnSheetRect), _turnMirrored, _turnReversed, _turnRadiusMax);
  [self applyFinger:_turnRest];
  // the layer would otherwise show whatever it drew last for a frame
  [_renderer draw];
  _renderer.hidden = NO;
}

- (CGFloat)localXFor:(CGFloat)x
{
  return _turnMirrored ? CGRectGetMaxX(_turnSheetRect) - x : x - _turnSheetRect.origin.x;
}

// where the grabbed point sits once the sheet lies flat on the other side: mirrored across the spine,
// less the part of the flattening that settleGain lets the finger skip
- (CGPoint)turnedFinger
{
  CGFloat gain = MAX([self tune:@"settleGain"], 1);
  CGFloat skipped = M_PI * _turnRadiusMax * (1 - 1 / gain);
  return CGPointMake(-_turnStart.x + skipped, _turnStart.y);
}

// the grabbed point moves as far as the finger does; a sheet being unfolded comes in from the spine, the
// far side of its curl as far in as the finger has moved, wherever the finger landed
- (void)moveTurnTo:(CGPoint)location
{
  CGPoint local = CGPointMake([self localXFor:location.x], location.y - _turnSheetRect.origin.y);
  _turnDrag = _turnReversed ? local.x - _turnTouchDown.x : _turnTouchDown.x - local.x;
  CGFloat y = MIN(MAX(_turnRest.y + local.y - _turnTouchDown.y, 0), _turnSheetRect.size.height);
  if (_turnReversed) {
    [self applyFinger:CGPointMake([self unfoldingFingerWithCurlAt:MAX(_turnDrag, 0) y:y], y)];
    return;
  }
  CGFloat x = MIN(MAX(_turnRest.x + local.x - _turnTouchDown.x, [self turnedFinger].x), _turnStart.x);
  [self applyFinger:CGPointMake(x, y)];
}

// the grabbed point's position that puts the unfolding sheet's curl at x; the curl moves right as the point does
- (CGFloat)unfoldingFingerWithCurlAt:(CGFloat)x y:(CGFloat)y
{
  RNCPageCurlTurnGeometry geometry = [self turnGeometry];
  CGFloat low = [self turnedFinger].x;
  CGFloat high = _turnStart.x;
  for (int i = 0; i < 30; i++) {
    CGFloat mid = (low + high) / 2;
    RNCPageCurlPose pose = [self poseForFinger:CGPointMake(mid, y) geometry:geometry];
    if (pose.foldX + pose.radius < x) {
      low = mid;
    } else {
      high = mid;
    }
  }
  return (low + high) / 2;
}

- (RNCPageCurlTurnGeometry)turnGeometry
{
  RNCPageCurlTurnGeometry geometry;
  geometry.start = _turnStart;
  geometry.sheetSize = _turnSheetRect.size;
  geometry.radiusMax = _turnRadiusMax;
  geometry.bendIn = [self bendInDistance];
  return geometry;
}

- (void)applyFinger:(CGPoint)finger
{
  RNCPageCurlPose pose = [self poseForFinger:finger geometry:[self turnGeometry]];
  _turnFinger = pose.trackedFinger;
  _renderer.curlStart = pose.curlStart;
  _renderer.curlFinger = pose.curlFinger;
  _renderer.curlRadius = pose.radius;
  _renderer.curlBendStrength = pose.bendStrength;
  _turnFold = pose.fold;
  RNCPageCurlLog(@"[page-curl] finger %.1f,%.1f (grab=%.1f,%.1f distance=%.1f room=%.1f foldOffset=%.1f foldX=%.1f R=%.1f fold=%.2f)",
                      pose.finger.x, pose.finger.y, _turnStart.x, _turnStart.y, pose.distance, pose.room, pose.foldOffset, pose.foldX, pose.radius, _turnFold);
  [_renderer setNeedsDisplay];
}

- (RNCPageCurlPose)poseForFinger:(CGPoint)finger geometry:(RNCPageCurlTurnGeometry)geometry
{
  CGPoint start = geometry.start;
  CGFloat width = geometry.sheetSize.width;
  CGFloat height = geometry.sheetSize.height;
  CGFloat dx = MAX(start.x - finger.x, 0);
  CGFloat dy = start.y - finger.y;
  // the tilt follows the vertical offset against the horizontal drag plus tiltSoftness, so a small
  // vertical move tilts the fold a little instead of flipping it
  CGFloat soft = MAX([self tune:@"tiltSoftness"], 0);
  CGFloat ex = dx + soft;
  CGFloat norm = sqrt(ex * ex + dy * dy);
  CGFloat nx = 1, ny = 0;
  if (norm > 0.5) {
    nx = ex / norm;
    ny = dy / norm;
  }
  CGFloat distance = MAX(dx * nx + dy * ny, 0);
  // the fold, (distance + pi R) / 2 behind the grab point along n, must leave the whole spine (local
  // x = 0) on the flat side: the tilt gives way first, then the bend flattens, then the finger is held
  CGFloat farthest = MAX(start.y, height - start.y);
  CGFloat room = start.x * nx - fabs(ny) * farthest;
  // paper lifts into its full curve as soon as it is pulled: the bend is complete bendInDistance into the drag
  CGFloat wantedRadius = geometry.radiusMax * MIN(1, distance / MAX(geometry.bendIn, 1));
  CGFloat need = (distance + M_PI * wantedRadius) / 2;
  if (need > room && fabs(ny) > 0.0005) {
    // the largest tilt that leaves room for the full bend (room falls as the tilt grows)
    CGFloat low = 0, high = fabs(ny);
    for (int i = 0; i < 30; i++) {
      CGFloat mid = (low + high) / 2;
      CGFloat midRoom = start.x * sqrt(1 - mid * mid) - mid * farthest;
      if (need > midRoom) {
        high = mid;
      } else {
        low = mid;
      }
    }
    ny = copysign(low, ny);
    nx = sqrt(1 - ny * ny);
    room = start.x * nx - fabs(ny) * farthest;
  }
  if (distance / 2 > room) {
    nx = 1;
    ny = 0;
    room = start.x;
    distance = MIN(distance, 2 * room);
  }
  finger = CGPointMake(start.x - nx * distance, start.y - ny * distance);
  RNCPageCurlPose pose;
  pose.trackedFinger = finger;
  // once the fold reaches the spine the bend must flatten, which slides the sheet by pi R; settleGain
  // lets the finger drive that last phase faster so it takes fewer points of travel
  CGFloat gain = MAX([self tune:@"settleGain"], 1);
  CGFloat settleStart = M_PI * wantedRadius / 2;
  CGFloat foldFree = room - distance / 2;
  if (foldFree < settleStart) {
    foldFree = MAX(settleStart - (settleStart - foldFree) * gain, 0);
    distance = 2 * (room - foldFree);
    finger = CGPointMake(start.x - nx * distance, start.y - ny * distance);
  }
  CGFloat radius = MIN(wantedRadius, MAX(2 * (room - distance / 2) / M_PI, 0));
  // a zero drag is a flat sheet: the fold starts past the outer edge and sweeps in to the grab point
  // at sweepGain times the finger's speed, instead of appearing at the grab point with everything
  // beyond it already folded over
  CGFloat beyond = width - start.x;
  CGFloat sweepIn = MAX(MAX(geometry.bendIn, 1), beyond / MAX([self tune:@"sweepGain"], 0.01));
  CGFloat settle = MAX(0, 1 - distance / sweepIn);
  CGFloat foldOffset = settle * (beyond + M_PI * radius / 2 + 4);
  CGFloat foldX = start.x + nx * foldOffset - nx * (distance + M_PI * radius) / 2;
  pose.finger = finger;
  pose.curlStart = CGPointMake(start.x + nx * foldOffset, start.y + ny * foldOffset);
  pose.curlFinger = CGPointMake(finger.x + nx * foldOffset, finger.y + ny * foldOffset);
  pose.radius = radius;
  pose.bendStrength = MIN(1, distance / MAX([self tune:@"bendDarkenIn"], 1));
  pose.distance = distance;
  pose.room = room;
  pose.foldOffset = foldOffset;
  pose.foldX = foldX;
  pose.fold = MIN(MAX((start.x - foldX) / MAX(start.x, 1), 0), 1);
  return pose;
}

// a tap's turn forms its bend over a longer run than a drag does: a timed animation through the short
// one makes the fold leap ahead of the page edge and then fall back
- (CGFloat)bendInDistance
{
  return _animation != nil && _animationFromRest ? [self tune:@"tapBendInDistance"] : [self tune:@"bendInDistance"];
}

// 0 at the start of the turn, 1 when the page has fully turned
- (CGFloat)turnProgress
{
  return _turnReversed ? 1 - _turnFold : _turnFold;
}

- (void)releaseTurnWithVelocity:(CGPoint)velocity
{
  BOOL next = [_turnDirection isEqualToString:RNCPageCurlSlotNext];
  CGFloat toward = next ? -velocity.x : velocity.x;
  // the content frame's own swipe rule: a drag past completeDistance, or one whose average speed over
  // the touch beats flickVelocity, turns the page, unless the finger was moving back when it lifted
  CGFloat elapsed = MAX(CACurrentMediaTime() - _touchObserver.startTime, 0.001);
  CGFloat average = _turnDrag / elapsed;
  BOOL movingBack = toward < -50;
  BOOL completes = !movingBack && (_turnDrag > [self tune:@"completeDistance"] || average > [self tune:@"flickVelocity"]);
  RNCPageCurlLog(@"[page-curl] release velocity=%.0f drag=%.0f over %.0fms average=%.0f -> %@", velocity.x, _turnDrag, elapsed * 1000, average,
        completes ? @"complete" : @"cancel");
  [self endTurnCompleting:completes velocity:velocity];
}

- (void)endTurnCompleting:(BOOL)completes velocity:(CGPoint)velocity
{
  CGFloat progress = [self turnProgress];
  CGFloat speedMin = [self tune:@"speedMin"];
  CGFloat speed = MIN([self tune:@"speedMax"], MAX(speedMin, speedMin + fabs(velocity.x) / 3000.0));
  CGFloat remaining = completes ? 1 - progress : progress;
  CGFloat duration = ([self tune:@"durationBase"] + [self tune:@"durationPerRemaining"] * remaining) / speed;
  BOOL endsTurned = completes != _turnReversed;
  RNCPageCurlLog(@"[page-curl] turn %@ from progress=%.2f in %.0fms", completes ? @"completes" : @"cancels", progress, duration * 1000);
  [self animateFingerTo:endsTurned ? [self turnedFinger] : _turnStart duration:duration completes:completes];
}

- (void)animateFingerTo:(CGPoint)target duration:(CFTimeInterval)duration completes:(BOOL)completes
{
  [self stopAnimation];
  _animationFrom = _turnFinger;
  _animationTo = target;
  _animationStart = CACurrentMediaTime();
  _animationDuration = MAX(duration, 0.01);
  _animationCompletes = completes;
  _animationFromRest = NO;
  _animation = [CADisplayLink displayLinkWithTarget:self selector:@selector(onAnimationTick:)];
  [_animation addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)onAnimationTick:(CADisplayLink *)link
{
  CGFloat t = MIN(1, (CACurrentMediaTime() - _animationStart) / _animationDuration);
  CGFloat eased = _animationFromRest ? RNCPageCurlEaseInOut(t) : RNCPageCurlEaseOut(t);
  CGPoint finger = CGPointMake(_animationFrom.x + (_animationTo.x - _animationFrom.x) * eased,
                               _animationFrom.y + (_animationTo.y - _animationFrom.y) * eased);
  [self applyFinger:finger];
  if (t >= 1) {
    BOOL completes = _animationCompletes;
    [self stopAnimation];
    [self finishTurnCompleted:completes];
  }
}

- (void)stopAnimation
{
  [_animation invalidate];
  _animation = nil;
}

- (void)finishTurnCompleted:(BOOL)completed
{
  NSString *direction = _turnDirection;
  _turnDirection = nil;
  _edgeEmitted = NO;
  RNCPageCurlLog(@"[page-curl] turn %@ finished completed=%d", direction, completed);
  if (completed) {
    [self emit:@"turn" direction:direction detail:[NSString stringWithFormat:@"from page %ld", (long)_page]];
  } else {
    [self emit:@"cancel" direction:nil detail:nil];
  }
  [self apply:[_machine turnFinishedToward:direction completed:completed]];
}

@end
