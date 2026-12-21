#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <math.h>
#import <stdio.h>

#import "NativeTouchHandler.h"

#ifndef LI_TOUCH_EVENT_DOWN
#define LI_TOUCH_EVENT_DOWN 0x01
#define LI_TOUCH_EVENT_UP 0x02
#define LI_TOUCH_EVENT_MOVE 0x03
#define LI_TOUCH_EVENT_CANCEL 0x04
#define LI_ROT_UNKNOWN 0xFFFF
#endif

@interface RecordedTouchEvent : NSObject
@property (nonatomic) uint8_t eventType;
@property (nonatomic) uint32_t pointerId;
@property (nonatomic) float x;
@property (nonatomic) float y;
@property (nonatomic) float pressure;
@property (nonatomic) float contactMajor;
@property (nonatomic) float contactMinor;
@property (nonatomic) uint16_t rotation;
@end

@implementation RecordedTouchEvent
@end

static void Require(BOOL condition, NSString *message) {
    if (!condition) {
        @throw [NSException exceptionWithName:@"NativeTouchCheckFailed" reason:message userInfo:nil];
    }
}

static BOOL NearlyEqual(float a, float b, float eps) {
    return fabsf(a - b) <= eps;
}

static SLNativeTouchStateMachine *MakeRecorder(NSMutableArray<RecordedTouchEvent *> *events) {
    return [[SLNativeTouchStateMachine alloc] initWithEventSender:^(
        uint8_t eventType,
        uint32_t pointerId,
        float x,
        float y,
        float pressure,
        float contactAreaMajor,
        float contactAreaMinor,
        uint16_t rotation
    ) {
        RecordedTouchEvent *event = [[RecordedTouchEvent alloc] init];
        event.eventType = eventType;
        event.pointerId = pointerId;
        event.x = x;
        event.y = y;
        event.pressure = pressure;
        event.contactMajor = contactAreaMajor;
        event.contactMinor = contactAreaMinor;
        event.rotation = rotation;
        [events addObject:event];
    }];
}

static void TestContactAreaNormalizationAndCapping(void) {
    CGSize videoSize = CGSizeMake(750.0, 422.0);
    Require(SLNativeTouchContactArea(0.0, videoSize) == 0.0f, @"Zero radius must yield 0");
    Require(SLNativeTouchContactArea(-5.0, videoSize) == 0.0f, @"Negative radius must yield 0");
    Require(SLNativeTouchContactArea(NAN, videoSize) == 0.0f, @"NaN radius must yield 0");
    Require(SLNativeTouchContactArea(10.0, CGSizeZero) == 0.0f, @"Zero video size must yield 0");

    float smallArea = SLNativeTouchContactArea(2.0, videoSize);
    float expectedRms = sqrt((750.0 * 750.0 + 422.0 * 422.0) * 0.5);
    float expectedSmall = (float)(4.0 / expectedRms);
    Require(NearlyEqual(smallArea, expectedSmall, 1e-5f), @"Small radius should use aspect-consistent RMS normalization");

    float hugeArea = SLNativeTouchContactArea(45.0, videoSize);
    Require(NearlyEqual(hugeArea, kSLNativeTouchMaxNormalizedContactAxis, 1e-6f), @"Large finger radius must cap at max normalized contact axis");

    // Verify 4K pixel size stays small (~37px, far below 300-560px)
    double host4kRms = sqrt((3840.0 * 3840.0 + 2160.0 * 2160.0) * 0.5);
    double host4kPx = hugeArea * host4kRms;
    Require(host4kPx > 0.0 && host4kPx <= 48.0, @"Capped contact area must stay <= 48px on 4K desktop");
}

static void TestMicroMoveDeadzoneAndDragExit(void) {
    NSMutableArray<RecordedTouchEvent *> *events = [NSMutableArray array];
    SLNativeTouchStateMachine *machine = MakeRecorder(events);
    CGSize videoSize = CGSizeMake(800.0, 450.0);
    NSObject *key = [NSObject new];

    uint32_t pid = [machine beginTouchKey:key
                                viewPoint:CGPointMake(100.0, 100.0)
                               videoPoint:CGPointMake(100.0, 100.0)
                                videoSize:videoSize
                                timestamp:1.0
                                 pressure:0.0f
                              majorRadius:25.0
                          batchTouchCount:1];
    Require(events.count == 1 && events[0].eventType == LI_TOUCH_EVENT_DOWN, @"Expected single DOWN event");
    Require(events[0].contactMajor == events[0].contactMinor && events[0].contactMajor <= kSLNativeTouchMaxNormalizedContactAxis,
            @"DOWN contact area must be circular and capped");

    // Jitter inside 6pt deadzone must be suppressed.
    [machine moveTouchKey:key
                viewPoint:CGPointMake(104.0, 103.0) // 5.0 pt < 6.0 pt
               videoPoint:CGPointMake(104.0, 103.0)
                videoSize:videoSize
                 pressure:0.0f
              majorRadius:25.0];
    Require(events.count == 1, @"Micro-move inside deadzone must be suppressed");

    // UP while still inside deadzone must emit locked DOWN coordinates.
    [machine endTouchKey:key
              videoPoint:CGPointMake(104.0, 103.0)
               videoSize:videoSize
               timestamp:1.08
                pressure:0.0f
             majorRadius:25.0];
    Require(events.count == 2 && events[1].eventType == LI_TOUCH_EVENT_UP, @"Expected UP event");
    Require(events[1].pointerId == pid, @"UP must reuse touch pointerId");
    Require(NearlyEqual(events[1].x, 100.0f / 800.0f, 1e-6f) && NearlyEqual(events[1].y, 100.0f / 450.0f, 1e-6f),
            @"In-deadzone UP must use locked DOWN coordinates");

    // Now test exiting deadzone -> drag emits smooth MOVE and actual UP coordinates.
    [events removeAllObjects];
    [machine beginTouchKey:key
                 viewPoint:CGPointMake(200.0, 200.0)
                videoPoint:CGPointMake(200.0, 200.0)
                 videoSize:videoSize
                 timestamp:2.0
                  pressure:0.5f
               majorRadius:12.0
           batchTouchCount:1];
    [machine moveTouchKey:key
                viewPoint:CGPointMake(206.0, 200.0) // exactly 6.0 pt -> exit deadzone
               videoPoint:CGPointMake(206.0, 200.0)
                videoSize:videoSize
                 pressure:0.5f
              majorRadius:12.0];
    Require(events.count == 2 && events[1].eventType == LI_TOUCH_EVENT_MOVE, @"Move at deadzone boundary must emit MOVE");
    Require(NearlyEqual(events[1].x, 206.0f / 800.0f, 1e-6f), @"MOVE must use actual current coordinates");

    [machine endTouchKey:key
              videoPoint:CGPointMake(240.0, 210.0)
               videoSize:videoSize
               timestamp:2.2
                pressure:0.5f
             majorRadius:12.0];
    Require(events.count == 3 && events[2].eventType == LI_TOUCH_EVENT_UP, @"Expected UP after drag");
    Require(NearlyEqual(events[2].x, 240.0f / 800.0f, 1e-6f) && NearlyEqual(events[2].y, 210.0f / 450.0f, 1e-6f),
            @"Dragged UP must emit actual release coordinates");
}

static void TestDoubleTapSnappingAndThresholds(void) {
    NSMutableArray<RecordedTouchEvent *> *events = [NSMutableArray array];
    SLNativeTouchStateMachine *machine = MakeRecorder(events);
    CGSize videoSize = CGSizeMake(800.0, 450.0);
    NSObject *key = [NSObject new];

    // First quick tap (50ms hold <= 250ms) at (300, 200)
    uint32_t id1 = [machine beginTouchKey:key viewPoint:CGPointMake(300, 200) videoPoint:CGPointMake(300, 200)
                                videoSize:videoSize timestamp:10.0 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    [machine endTouchKey:key videoPoint:CGPointMake(300, 200) videoSize:videoSize timestamp:10.05 pressure:0.0f majorRadius:10.0];

    // Second tap within 380ms and 9pt (7pt away, 250ms after UP) -> MUST snap to (300, 200), AND jitter stays locked!
    uint32_t id2 = [machine beginTouchKey:key viewPoint:CGPointMake(307, 200) videoPoint:CGPointMake(307, 200)
                                videoSize:videoSize timestamp:10.30 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(id2 != id1 && id2 == id1 + 1, @"Pointer ID must increment monotonically across taps");
    Require(NearlyEqual(events[2].x, 300.0f / 800.0f, 1e-6f) && NearlyEqual(events[2].y, 200.0f / 450.0f, 1e-6f),
            @"Second quick tap within 9pt and 380ms must snap to first tap coordinates");

    [machine moveTouchKey:key viewPoint:CGPointMake(309, 201) videoPoint:CGPointMake(309, 201)
                videoSize:videoSize pressure:0.0f majorRadius:10.0];
    Require(events.count == 3, @"Micro-jitter around snapped second tap must stay suppressed");

    [machine endTouchKey:key videoPoint:CGPointMake(309, 201) videoSize:videoSize timestamp:10.35 pressure:0.0f majorRadius:10.0];
    Require(NearlyEqual(events[3].x, 300.0f / 800.0f, 1e-6f) && NearlyEqual(events[3].y, 200.0f / 450.0f, 1e-6f),
            @"Second tap UP must stay locked to snapped coordinates");

    // Third tap outside time window (0.39s > 0.38s) must NOT snap.
    uint32_t id3 = [machine beginTouchKey:key viewPoint:CGPointMake(305, 200) videoPoint:CGPointMake(305, 200)
                                videoSize:videoSize timestamp:10.74 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(id3 == id2 + 1, @"Pointer ID must continue incrementing monotonically");
    Require(NearlyEqual(events[4].x, 305.0f / 800.0f, 1e-6f), @"Tap outside 380ms time window must not snap");
    [machine endTouchKey:key videoPoint:CGPointMake(305, 200) videoSize:videoSize timestamp:10.79 pressure:0.0f majorRadius:10.0];

    // Fourth tap outside tightened distance threshold (14pt > 9pt) must NOT snap.
    [machine beginTouchKey:key viewPoint:CGPointMake(319, 200) videoPoint:CGPointMake(319, 200)
                 videoSize:videoSize timestamp:10.95 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(NearlyEqual(events[6].x, 319.0f / 800.0f, 1e-6f), @"Quick taps 14pt apart (>9pt) must not snap");
    [machine endTouchKey:key videoPoint:CGPointMake(319, 200) videoSize:videoSize timestamp:11.00 pressure:0.0f majorRadius:10.0];

    // Long-press (>300ms hold) followed immediately by a tap within 9pt & 380ms must NOT snap.
    [machine beginTouchKey:key viewPoint:CGPointMake(400, 220) videoPoint:CGPointMake(400, 220)
                 videoSize:videoSize timestamp:12.00 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    [machine endTouchKey:key videoPoint:CGPointMake(400, 220) videoSize:videoSize timestamp:12.35 pressure:0.0f majorRadius:10.0];
    [machine beginTouchKey:key viewPoint:CGPointMake(404, 220) videoPoint:CGPointMake(404, 220)
                 videoSize:videoSize timestamp:12.50 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(NearlyEqual(events[10].x, 404.0f / 800.0f, 1e-6f), @"Tap after long-press (>250ms hold) must not snap");
    [machine endTouchKey:key videoPoint:CGPointMake(404, 220) videoSize:videoSize timestamp:12.55 pressure:0.0f majorRadius:10.0];

    // Video size change must prevent snapping.
    [machine beginTouchKey:key viewPoint:CGPointMake(405, 220) videoPoint:CGPointMake(405, 220)
                 videoSize:CGSizeMake(1000.0, 500.0) timestamp:12.60 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(NearlyEqual(events[12].x, 405.0f / 1000.0f, 1e-6f), @"Tap after video size change must not snap");
}

static void TestMultiTouchBypassesDeadzoneAndKeepsMonotonicIdsAfterCancel(void) {
    NSMutableArray<RecordedTouchEvent *> *events = [NSMutableArray array];
    SLNativeTouchStateMachine *machine = MakeRecorder(events);
    CGSize videoSize = CGSizeMake(800.0, 450.0);
    NSObject *k1 = [NSObject new];
    NSObject *k2 = [NSObject new];

    uint32_t id1 = [machine beginTouchKey:k1 viewPoint:CGPointMake(100, 100) videoPoint:CGPointMake(100, 100)
                                videoSize:videoSize timestamp:1.0 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    uint32_t id2 = [machine beginTouchKey:k2 viewPoint:CGPointMake(200, 100) videoPoint:CGPointMake(200, 100)
                                videoSize:videoSize timestamp:1.02 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(id1 == 0 && id2 == 1, @"Expected sequential pointer IDs for active fingers");

    // Tiny 1pt move must NOT be suppressed once 2 fingers are active.
    [machine moveTouchKey:k1 viewPoint:CGPointMake(101, 100) videoPoint:CGPointMake(101, 100)
                videoSize:videoSize pressure:0.0f majorRadius:10.0];
    Require(events.count == 3 && events[2].eventType == LI_TOUCH_EVENT_MOVE, @"Multi-touch must bypass deadzone immediately");
    Require(NearlyEqual(events[2].x, 101.0f / 800.0f, 1e-6f), @"Multi-touch move must pass exact coordinates");

    // Lift k2, move k1 by 1pt -> k1 hadMultiTouch stays YES, so still un-suppressed!
    [machine endTouchKey:k2 videoPoint:CGPointMake(202, 100) videoSize:videoSize timestamp:1.1 pressure:0.0f majorRadius:10.0];
    [machine moveTouchKey:k1 viewPoint:CGPointMake(102, 100) videoPoint:CGPointMake(102, 100)
                videoSize:videoSize pressure:0.0f majorRadius:10.0];
    Require(events.count == 5 && events[4].eventType == LI_TOUCH_EVENT_MOVE, @"Touch that participated in multi-touch must stay un-suppressed");

    [machine cancelAllTouches];
    Require(machine.activeTouchCount == 0, @"cancelAllTouches must clear active contacts");

    // Next tap after cancel must NOT reuse id 0.
    uint32_t id3 = [machine beginTouchKey:k1 viewPoint:CGPointMake(50, 50) videoPoint:CGPointMake(50, 50)
                                videoSize:videoSize timestamp:2.0 pressure:0.0f majorRadius:10.0 batchTouchCount:1];
    Require(id3 == 2, @"Pointer ID must remain monotonic across cancelAllTouches");

    // Ending with zero videoSize must still clean up state and emit CANCEL.
    [machine endTouchKey:k1 videoPoint:CGPointZero videoSize:CGSizeZero timestamp:2.1 pressure:0.0f majorRadius:0.0];
    Require(machine.activeTouchCount == 0, @"endTouchKey with zero videoSize must still release contact");
    Require(events.lastObject.eventType == LI_TOUCH_EVENT_CANCEL, @"endTouchKey with zero videoSize must emit CANCEL");
}

int main(void) {
    @autoreleasepool {
        @try {
            TestContactAreaNormalizationAndCapping();
            TestMicroMoveDeadzoneAndDragExit();
            TestDoubleTapSnappingAndThresholds();
            TestMultiTouchBypassesDeadzoneAndKeepsMonotonicIdsAfterCancel();
            puts("Native touch checks passed: contact area normalization/capping, deadzone suppression/drag exit, double-tap snapping/thresholds, multi-touch bypass, UP coordinates, and monotonic pointerId.");
        } @catch (NSException *exception) {
            fprintf(stderr, "Native touch check failed: %s\n", exception.description.UTF8String);
            return 1;
        }
    }
    return 0;
}
