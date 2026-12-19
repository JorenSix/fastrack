// Exercise the real engine using fake USB interfaces/pipes; never open hardware.
#include "../common/ftp_usb.m"
#include <assert.h>

@interface TestRequest : NSObject
@property IOUSBHostIsochronousTransaction *transactions;
@property NSUInteger count;
@property uint64_t frame;
@property(copy) IOUSBHostIsochronousTransactionCompletionHandler completion;
@property(strong) NSData *payload;
@end
@implementation TestRequest
@end

@interface TestPipe : NSObject
@property(strong) NSMutableArray<TestRequest *> *requests;
@property dispatch_queue_t queue;
@property BOOL failNext;
@property uint64_t earliestFrame;
@property BOOL holdAbort;
@end
@implementation TestPipe
- (instancetype)init { if ((self = [super init])) _requests = [NSMutableArray new]; return self; }
- (BOOL)enqueueIORequestWithData:(NSMutableData *)data transactionList:(IOUSBHostIsochronousTransaction *)tx
           transactionListCount:(NSUInteger)count firstFrameNumber:(uint64_t)frame
                        options:(IOUSBHostIsochronousTransferOptions)options error:(NSError **)error
              completionHandler:(IOUSBHostIsochronousTransactionCompletionHandler)completion
{
    if (self.failNext || frame < self.earliestFrame) {
        self.failNext = NO;
        if (error) *error = [NSError errorWithDomain:@"test" code:kIOReturnIsoTooOld userInfo:nil];
        return NO;
    }
    TestRequest *r = [TestRequest new];
    r.transactions = tx; r.count = count; r.frame = frame;
    r.completion = completion; r.payload = [data copy];
    [self.requests addObject:r];
    return YES;
}
- (BOOL)abortWithOption:(IOUSBHostAbortOption)option error:(NSError **)error
{
    if (self.holdAbort) return YES;
    NSArray<TestRequest *> *pending = [self.requests copy];
    [self.requests removeAllObjects];
    for (TestRequest *r in pending)
        dispatch_async(self.queue, ^{ r.completion(kIOReturnAborted, r.transactions); });
    return YES;
}
@end

@interface TestInterface : NSObject
@property(strong) TestPipe *pipe;
@end
@implementation TestInterface
- (uint64_t)frameNumberWithTime:(IOUSBHostTime *)time { return 100; }
- (BOOL)selectAlternateSetting:(NSUInteger)alt error:(NSError **)error { return YES; }
- (NSMutableData *)ioDataWithCapacity:(NSUInteger)capacity error:(NSError **)error
{ return [NSMutableData dataWithLength:capacity]; }
- (IOUSBHostPipe *)copyPipeWithAddress:(NSUInteger)address error:(NSError **)error
{ return (IOUSBHostPipe *)self.pipe; }
@end

@interface TestDevice : NSObject
@end
@implementation TestDevice
- (BOOL)sendDeviceRequest:(IOUSBDeviceRequest)request data:(NSMutableData *)data
        bytesTransferred:(NSUInteger *)transferred completionTimeout:(NSTimeInterval)timeout error:(NSError **)error
{ if (transferred) *transferred = 0; return YES; }
@end

typedef struct { uint64_t next, renders, recoveries, clocks, captures; } test_context;
static void render_test(void *ctx, uint64_t pos, float *buf, uint32_t frames)
{
    test_context *c = ctx;
    assert(pos == c->next);
    c->next += frames; c->renders++;
    // Both output pairs must carry the same block identity.
    float v = (float)(c->renders % 100) / 128;
    for (size_t i = 0; i < frames * 4; i++) buf[i] = v;
}
static void recover_test(void *ctx, const char *reason) { ((test_context *)ctx)->recoveries++; }
static void clock_test(void *ctx, uint64_t sample, uint64_t host, double tps)
{ assert(tps > 0 && host > 0); ((test_context *)ctx)->clocks++; }

static FTPEngine *test_engine(test_context *ctx)
{
    FTPEngine *e = [FTPEngine new];
    pthread_mutex_init(&e->lock, NULL); pthread_cond_init(&e->cond, NULL);
    e->q = dispatch_queue_create("test.usb", DISPATCH_QUEUE_SERIAL);
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    e->ticks_per_ms = 1e6 * tb.denom / tb.numer;
    e->dev = (IOUSBHostDevice *)[TestDevice new];
    IOUSBHostInterface *__strong *interfaces[] = { &e->ifOut12, &e->ifOut34, &e->ifInA };
    for (unsigned i = 0; i < 3; i++) {
        TestInterface *iface = [TestInterface new];
        iface.pipe = [TestPipe new]; iface.pipe.queue = e->q;
        *interfaces[i] = (IOUSBHostInterface *)iface;
    }
    e->cb = (ftp_callbacks){ .ctx = ctx, .render = render_test, .recover = recover_test, .clock = clock_test };
    return e;
}

static void complete(FTPEngine *e, unsigned ep, NSUInteger index, IOReturn packet_status)
{
    dispatch_sync(e->q, ^{
        TestPipe *p = (TestPipe *)(ep == 2 ? e->pIn : e->pOut[ep]);
        assert(index < p.requests.count);
        TestRequest *r = p.requests[index];
        [p.requests removeObjectAtIndex:index];
        uint64_t base = (uint64_t)(r.frame * e->ticks_per_ms);
        for (NSUInteger i = 0; i < r.count; i++) {
            // Pre-marked packets model partial losses in an otherwise successful transfer.
            if (!r.transactions[i].status) r.transactions[i].status = packet_status;
            r.transactions[i].timeStamp = base + (uint64_t)(i * e->ticks_per_ms);
        }
        r.completion(kIOReturnSuccess, r.transactions);
    });
}

static void test_order(uint32_t rate)
{
    test_context ctx = {0}; FTPEngine *e = test_engine(&ctx);
    ftp_dev d = { .engine = (__bridge void *)e };
    ftp_stream_config cfg = { .rate = rate, .no_input = true };
    assert(ftp_start(&d, &cfg) == 0);
    assert(ctx.renders == 2);
    if (e->n_out == 2) {
        // The entire first endpoint finishes before the second. Neither slot
        // may be rendered again or resubmitted yet.
        complete(e, 0, 0, 0); complete(e, 0, 0, 0);
        assert(ctx.renders == 2 && ctx.clocks == 0);
        // Slot 1 finishes first on the slow endpoint: still wait for slot 0.
        complete(e, 1, 1, 0);
        assert(ctx.renders == 2);
        complete(e, 1, 0, 0);
        assert(ctx.renders == 4 && ctx.clocks == 2);
    }
    for (unsigned i = 0; i < 1000; i++) {
        if (e->n_out == 2) {
            TestRequest *a = ((TestPipe *)e->pOut[0]).requests[0];
            TestRequest *b = ((TestPipe *)e->pOut[1]).requests[0];
            assert(a.frame == b.frame && [a.payload isEqualToData:b.payload]);
            complete(e, 1, 0, 0);
        }
        complete(e, 0, 0, 0);
    }
    assert(ctx.recoveries == 0);
    ftp_stop(&d); assert(e->inflight == 0);
}

static void test_failures(void)
{
    test_context ctx = {0}; FTPEngine *e = test_engine(&ctx);
    ftp_dev d = { .engine = (__bridge void *)e };
    ftp_stream_config cfg = { .rate = 48000, .no_input = true };
    // A partial prime must fail, abort the already queued endpoint, and drain.
    ((TestInterface *)e->ifOut34).pipe.failNext = YES;
    assert(ftp_start(&d, &cfg) != 0);
    assert(!ftp_running(&d) && e->inflight == 0 && ctx.recoveries == 1);
    ctx = (test_context){0};
    assert(ftp_start(&d, &cfg) == 0);
    ((TestPipe *)e->pOut[0]).failNext = YES;
    complete(e, 0, 0, 0); complete(e, 1, 0, 0);
    assert(ctx.recoveries == 1 && atomic_load(&e->stopping));
    ftp_stop(&d); assert(e->inflight == 0);
    ctx = (test_context){0};
    assert(ftp_start(&d, &cfg) == 0);
    complete(e, 0, 0, kIOReturnIsoTooOld);
    complete(e, 1, 0, kIOReturnIsoTooOld);
    assert(ctx.recoveries == 1);
    request_recovery(e, "duplicate");
    assert(ctx.recoveries == 1); // coalesce until a new stream is started
    ftp_stop(&d); assert(e->inflight == 0);
    ctx = (test_context){0};
    assert(ftp_start(&d, &cfg) == 0);
    dispatch_sync(e->q, ^{
        uint64_t now = mach_absolute_time();
        e->last_completion[0] = now;
        e->last_completion[1] = now - (uint64_t)(600 * e->ticks_per_ms);
        check_progress(e, now);
    });
    assert(ctx.recoveries == 1);
    ftp_stop(&d); assert(e->inflight == 0);

    // A clock discontinuity must request a fresh shared-memory timeline,
    // rather than silently moving the host anchor under Core Audio.
    ctx = (test_context){0};
    assert(ftp_start(&d, &cfg) == 0);
    dispatch_sync(e->q, ^{
        clock_tick(e, (uint64_t)(1000 * e->ticks_per_ms));
        clock_tick(e, (uint64_t)(1100 * e->ticks_per_ms));
    });
    assert(ctx.recoveries == 1 && ctx.clocks == 1);
    ftp_stop(&d); assert(e->inflight == 0);

    // Failed input prime also drains the already queued outputs.
    ctx = (test_context){0}; cfg.no_input = false;
    ((TestInterface *)e->ifInA).pipe.failNext = YES;
    assert(ftp_start(&d, &cfg) != 0);
    assert(!ftp_running(&d) && e->inflight == 0 && ctx.recoveries == 1);

    // Late callbacks after a drain timeout still own their original buffers.
    ctx = (test_context){0}; cfg.no_input = true;
    assert(ftp_start(&d, &cfg) == 0);
    TestPipe *a = (TestPipe *)e->pOut[0], *b = (TestPipe *)e->pOut[1];
    a.holdAbort = b.holdAbort = YES;
    float *original = e->slots[0].staging;
    ftp_stop(&d);
    assert(e->inflight == 4 && e->slots[0].staging == original);
    assert(ftp_start(&d, &cfg) == -6 && e->slots[0].staging == original);
    complete(e, 0, 0, 0); complete(e, 0, 0, 0);
    complete(e, 1, 0, 0); complete(e, 1, 0, 0);
    assert(e->inflight == 0);
    a.holdAbort = b.holdAbort = NO;
    ctx = (test_context){0};
    assert(ftp_start(&d, &cfg) == 0);
    ftp_stop(&d); assert(e->inflight == 0);
}

static void capture_test(void *ctx, uint64_t pos, uint64_t host, const float *buf, uint32_t frames)
{
    assert(frames == 1 && buf[0] == -1.0f && buf[1] == 1.0f / 8388608.0f);
    ((test_context *)ctx)->captures++;
}

static void test_capture_order(void)
{
    for (int le = 0; le <= 1; le++) {
        test_context ctx = {0};
        FTPEngine *e = test_engine(&ctx);
        e->cb.capture = capture_test;
        ftp_dev d = { .engine = (__bridge void *)e };
        ftp_stream_config cfg = { .rate = 48000, .little_endian = le };
        assert(ftp_start(&d, &cfg) == 0);
        uint8_t *b = e->inData[0].mutableBytes;
        b[le ? 2 : 0] = 0x80;
        b[le ? 3 : 5] = 1;
        e->in_x[0].tx[0].completeCount = 6;
        complete(e, 2, 0, 0);
        assert(ctx.captures == 1);
        ftp_stop(&d);
    }
}

static void test_late_capture(void)
{
    test_context ctx = {0};
    FTPEngine *e = test_engine(&ctx);
    ftp_dev d = { .engine = (__bridge void *)e };
    ftp_stream_config cfg = { .rate = 48000 };
    assert(ftp_start(&d, &cfg) == 0);
    for (int ep = 0; ep < 2; ep++) {
        TestRequest *r = ((TestPipe *)e->pOut[ep]).requests[0];
        r.transactions[6].status = r.transactions[7].status = kIOReturnIsoTooOld;
    }
    complete(e, 2, 0, kIOReturnIsoTooOld);
    assert(e->stats.in_pkt_errors == (unsigned)e->cfg.pkts);
    assert(ctx.recoveries == 0 && ((TestPipe *)e->pIn).requests.count == 2);
    complete(e, 0, 0, 0);
    complete(e, 1, 0, 0);
    assert(ctx.clocks == 1 && ctx.renders == 3 && ctx.recoveries == 0);
    assert(e->stats.out_pkt_errors == 4);
    ftp_stop(&d);
}

// Model a busy serial queue by advancing the controller's submission cutoff.
// This tests the recovery policy, not the controller's true lead requirement.
static void test_cutoff(void)
{
    test_context ctx = {0};
    FTPEngine *e = test_engine(&ctx);
    ftp_dev d = { .engine = (__bridge void *)e };
    const unsigned delays[] = {1,4,8,16,32,100};
    const unsigned rates[] = {44100,96000,48000,88200};
    for (unsigned r = 0; r < 4; r++) {
        unsigned depth = rates[r] <= 48000 ? 3 : 2;
        for (unsigned i = 0; i < 6; i++) {
            ctx = (test_context){0};
            TestPipe *p = ((TestInterface *)e->ifOut12).pipe;
            p.earliestFrame = 0;
            ftp_stream_config cfg = { .rate = rates[r], .xfers = depth, .little_endian = i % 2 };
            assert(ftp_start(&d, &cfg) == 0);
            // First value is 1/128, encoded as 0x010000.
            const uint8_t *b = p.requests[0].payload.bytes;
            assert(b[0] == !cfg.little_endian && b[1] == 0 && b[2] == cfg.little_endian);
            p.earliestFrame = p.requests[0].frame + 8 + delays[i];
            complete(e, 0, 0, 0);
            if (depth == 3) {
                assert(ctx.renders == depth);
                complete(e, 1, 0, 0); // capture still outstanding
            }
            assert(ctx.recoveries == (delays[i] > 8 * (depth - 1)));
            assert(p.requests.count == depth - ctx.recoveries);
            ftp_stop(&d);
            assert(!e->inflight);
        }
    }
}

static void test_long_run(void)
{
    // Eight hours of virtual USB time at each rate; exercise the actual slot
    // coordinator and packet scheduler without wall-clock sleeps or hardware.
    const uint32_t rates[] = {44100, 48000, 88200, 96000};
    for (unsigned r = 0; r < 4; r++) {
        ftp_output_queue q; ftp_output_init(&q, 2, rates[r] <= 48000 ? 2 : 1);
        ftp_sched sched; ftp_sched_init(&sched, rates[r]);
        uint64_t frames = 0;
        for (unsigned ms = 0; ms < 8 * 60 * 60 * 1000; ms += 16) {
            for (unsigned ep = 0; ep < q.endpoints; ep++) {
                ftp_output_complete(&q, 1, ep); ftp_output_complete(&q, 0, ep);
            }
            for (unsigned slot = 0; slot < 2; slot++) {
                assert(ftp_output_ready(&q) && q.next == slot);
                for (unsigned p = 0; p < 8; p++) frames += ftp_sched_next(&sched);
                ftp_output_advance(&q);
            }
            assert(!ftp_output_ready(&q));
        }
        assert(frames == (uint64_t)rates[r] * 8 * 60 * 60);
    }
}

int main(void)
{
    @autoreleasepool {
        unsetenv("FTP_XFERS"); unsetenv("FTP_PKTS");
        test_order(44100); test_order(48000); test_order(88200); test_order(96000);
        test_capture_order(); test_cutoff(); test_failures(); test_late_capture(); test_long_run();
        puts("USB ordering, recovery and 8-hour virtual stream tests passed");
    }
}
