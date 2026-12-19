// USB engine for the M-Audio FastTrack Pro on IOUSBHost.framework.
//
// Replaces the libusb engine: buffers come from -ioDataWithCapacity: (kernel
// memory mapped once, no per-submit wiring), completions arrive directly on
// our dispatch queue, frames are scheduled explicitly, and the clock DLL is
// fed with the controller's per-transaction timestamps instead of
// user-space wake-up times.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOMessage.h>
#import <IOUSBHost/IOUSBHost.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>

#include "ftp_usb.h"
#include "ftp_format.h"
#include "ftp_clock.h"
#include "ftp_output.h"

#define MAX_XFERS FTP_OUTPUT_MAX_SLOTS
#define MAX_PKTS  16

#define LOG(d, ...) do { if ((d)->verbose) { fprintf(stderr, "ftp: " __VA_ARGS__); fputc('\n', stderr); } } while (0)

typedef struct {
    IOUSBHostIsochronousTransaction tx[MAX_PKTS];
    uint64_t frame;          // first USB frame of this transfer
} iso_xfer;

typedef struct {
    iso_xfer  x[2];          // [0] EP 0x03 (out 1/2), [1] EP 0x04 (out 3/4)
    uint64_t end_time[2];    // last USB frame time inferred from successful packets
    uint32_t  sizes[MAX_PKTS];
    uint32_t  total;
    float    *staging;
} out_slot;

@interface FTPEngine : NSObject {
@public
    ftp_callbacks cb;
    int verbose;
    dispatch_queue_t q;

    IOUSBHostDevice *dev;
    IOUSBHostInterface *ifMidi, *ifOut12, *ifOut34, *ifInA, *ifInD;
    IOUSBHostPipe *pOut[2], *pIn, *pMidiIn, *pMidiOut;
    NSMutableData *outData[MAX_XFERS][2], *inData[MAX_XFERS], *midiInData;

    pthread_mutex_t lock;
    pthread_cond_t cond;
    int inflight;
    atomic_bool stopping, gone, closing;
    atomic_bool running;
    dispatch_source_t watchdog;
    uint64_t last_completion[3];

    ftp_stream_config cfg;
    int alt, max_packet, n_out;
    bool use_in;
    uint32_t max_frames;
    ftp_sched sched;
    uint64_t out_pos, in_pos;
    out_slot slots[MAX_XFERS];
    ftp_output_queue output;
    iso_xfer in_x[MAX_XFERS];
    uint64_t next_frame[3];  // per stream: out12, out34, in
    float *in_tmp;

    ftp_dll dll;
    bool dll_init;
    int trace_left;
    double ticks_per_ms;
    ftp_stats stats;
}
@end
@implementation FTPEngine
- (void)dealloc
{
    for (int i = 0; i < MAX_XFERS; i++) free(slots[i].staging);
    free(in_tmp);
    pthread_mutex_destroy(&lock);
    pthread_cond_destroy(&cond);
}
@end

struct ftp_dev { void *engine; }; // opaque wrapper (holds a retained FTPEngine)

static inline FTPEngine *E(ftp_dev *d) { return (__bridge FTPEngine *)d->engine; }

const char *ftp_strerror(int err)
{
    switch (err) {
    case 0: return "success";
    case -1: return "I/O error";
    case -3: return "access denied (run as root)";
    case -4: return "device not present";
    case -5: return "device not found";
    case -6: return "device busy";
    case -12: return "not supported";
    }
    static __thread char buf[48];
    snprintf(buf, sizeof buf, "IOReturn 0x%08x", (unsigned)err);
    return buf;
}

static int err_from(NSError *e)
{
    if (!e) return -1;
    switch ((IOReturn)e.code) {
    case kIOReturnNotPrivileged: return -3;
    case kIOReturnExclusiveAccess: return -6;
    case kIOReturnNoDevice: return -4;
    }
    return (int)e.code;
}

bool ftp_rate_supported(uint32_t rate)
{
    return rate == 44100 || rate == 48000 || rate == 88200 || rate == 96000;
}

static void report_xrun(FTPEngine *e, const char *what) { if (e->cb.xrun) e->cb.xrun(e->cb.ctx, what); }

static void mark_gone(FTPEngine *e)
{
    if (!atomic_exchange(&e->gone, true) && e->cb.gone) e->cb.gone(e->cb.ctx);
}

static bool fatal(IOReturn r) { return r == kIOReturnNoDevice || r == kIOReturnNotAttached || r == kIOReturnNotResponding || r == kIOReturnOffline; }

static void xfer_done(FTPEngine *e)
{
    pthread_mutex_lock(&e->lock);
    if (--e->inflight == 0) pthread_cond_broadcast(&e->cond);
    pthread_mutex_unlock(&e->lock);
}

/* ------------------------------------------------------------------ MIDI */

static void midi_submit(FTPEngine *e);

static void midi_submit(FTPEngine *e)
{
    if (atomic_load(&e->closing) || atomic_load(&e->gone) || !e->pMidiIn) return;
    NSError *err = nil;
    BOOL ok = [e->pMidiIn enqueueIORequestWithData:e->midiInData completionTimeout:0 error:&err
                                 completionHandler:^(IOReturn st, NSUInteger n) {
        if (st == kIOReturnAborted || atomic_load(&e->closing)) return;
        if (fatal(st)) { mark_gone(e); return; }
        if (st == kIOReturnSuccess && n >= 4 && e->cb.midi_in)
            e->cb.midi_in(e->cb.ctx, e->midiInData.bytes, n & ~(NSUInteger)3);
        midi_submit(e);
    }];
    if (!ok) LOG(e, "MIDI IN submit failed: %s", err.localizedDescription.UTF8String);
}

int ftp_midi_send(ftp_dev *d, const uint8_t *pkts, size_t len)
{
    if (!d) return -4;
    FTPEngine *e = E(d);
    if (atomic_load(&e->gone)) return -4;
    if (!len || !e->pMidiOut) return 0;
    NSData *copy = [NSData dataWithBytes:pkts length:len];
    dispatch_async(e->q, ^{
        NSError *err = nil;
        NSMutableData *buf = [e->ifMidi ioDataWithCapacity:copy.length error:&err];
        if (!buf) return;
        memcpy(buf.mutableBytes, copy.bytes, copy.length);
        [e->pMidiOut enqueueIORequestWithData:buf completionTimeout:1.0 error:&err
                            completionHandler:^(IOReturn st, NSUInteger n) { (void)buf; if (fatal(st)) mark_gone(e); }];
    });
    return 0;
}

/* ----------------------------------------------------------------- audio */

static void request_recovery(FTPEngine *e, const char *reason);

static void clock_tick(FTPEngine *e, uint64_t hw_time)
{
    double now = (double)hw_time;
    double period = e->cfg.pkts * e->ticks_per_ms;
    if (!e->dll_init) {
        ftp_dll_init(&e->dll, now, period, e->cfg.pkts / 1000.0, 2.0);
        e->dll_init = true;
    } else {
        double err = now - e->dll.t1;
        if (fabs(err) > period * (e->cfg.xfers - 1)) {
            request_recovery(e, "clock jump: USB schedule slipped");
            return;
        } else {
            ftp_dll_update(&e->dll, now);
            if (e->dll.ticks == (uint64_t)(2000 / e->cfg.pkts)) ftp_dll_set_bw(&e->dll, 0.5);
        }
    }
    if (e->cb.clock) {
        double frames_per_tick = (double)e->cfg.rate * e->cfg.pkts / 1000.0;
        e->cb.clock(e->cb.ctx, e->out_pos, (uint64_t)e->dll.t0, e->dll.e2 / frames_per_tick);
    }
}

static void render_slot(FTPEngine *e, out_slot *s)
{
    s->total = 0;
    for (int i = 0; i < e->cfg.pkts; i++) { s->sizes[i] = ftp_sched_next(&e->sched); s->total += s->sizes[i]; }
    if (e->cb.render) e->cb.render(e->cb.ctx, e->out_pos, s->staging, s->total);
    else memset(s->staging, 0, sizeof(float) * FTP_OUT_CHANNELS * s->total);
    e->out_pos += s->total;
}

// Frame scheduling stays contiguous; a missed schedule requires group recovery.
static const char *stream_name(int stream) { return stream == 0 ? "OUT12" : stream == 1 ? "OUT34" : "IN"; }

// FTP_TRACE=1: log scheduling details of the first transfers of each stream start
static int trace_budget(FTPEngine *e) { static int on = -1; if (on < 0) on = getenv("FTP_TRACE") != NULL; return on && e->trace_left > 0 ? e->trace_left-- : 0; }

static uint64_t take_frame(FTPEngine *e, int stream)
{
    uint64_t f = e->next_frame[stream];
    e->next_frame[stream] += (uint64_t)e->cfg.pkts;
    return f;
}

// A failed schedule must be reset as a group, never endpoint by endpoint.
// The owner must restart from its control queue, not from this USB queue.
static void request_recovery(FTPEngine *e, const char *reason)
{
    if (atomic_exchange(&e->stopping, true)) return;
    report_xrun(e, reason);
    if (e->cb.recover) e->cb.recover(e->cb.ctx, reason);
}

static void xfer_add(FTPEngine *e)
{
    pthread_mutex_lock(&e->lock);
    e->inflight++;
    pthread_mutex_unlock(&e->lock);
}

static void check_progress(FTPEngine *e, uint64_t now)
{
    if (!e->running || atomic_load(&e->stopping) || atomic_load(&e->gone)) return;
    double timeout = fmax(500.0, 4.0 * e->cfg.xfers * e->cfg.pkts) * e->ticks_per_ms;
    for (int stream = 0; stream < 3; stream++) {
        if ((stream == 1 && e->n_out < 2) || (stream == 2 && !e->use_in)) continue;
        if ((double)(now - e->last_completion[stream]) > timeout) {
            request_recovery(e, "USB endpoint stalled");
            break;
        }
    }
}

static bool submit_out(FTPEngine *e, int si, int ep);
static bool submit_in(FTPEngine *e, int si);

static void out_done(FTPEngine *e, int si, int ep, IOReturn st, IOUSBHostIsochronousTransaction *tl)
{
    e->stats.out_completions++;
    e->stats.out_ep_completions[ep]++;
    e->stats.out_last_status = st;
    if (fatal(st)) mark_gone(e);
    if (atomic_load(&e->stopping) || atomic_load(&e->gone) || st == kIOReturnAborted) { xfer_done(e); return; }
    out_slot *s = &e->slots[si];
    bool bad = st != kIOReturnSuccess;
    s->end_time[ep] = 0;
    for (int i = 0; i < e->cfg.pkts; i++) {
        if (tl[i].status != kIOReturnSuccess) {
            e->stats.out_pkt_errors++;
            e->stats.out_last_pkt_status = tl[i].status;
            if (tl[i].status != kIOReturnIsoTooOld) bad = true;
        } else if (tl[i].timeStamp) {
            // Scheduled USB frames are 1 ms apart, including missed packets.
            s->end_time[ep] = tl[i].timeStamp +
                (uint64_t)((e->cfg.pkts - 1 - i) * e->ticks_per_ms);
        }
    }
    if (trace_budget(e)) {
        char pk[160] = ""; size_t o = 0;
        for (int i = 0; i < e->cfg.pkts && o < sizeof pk - 12; i++) o += (size_t)snprintf(pk + o, sizeof pk - o, " %x", tl[i].status & 0xfff);
        fprintf(stderr, "trace: %s done frame %llu now %llu status %x pkts:%s\n", stream_name(ep),
                (unsigned long long)s->x[ep].frame, (unsigned long long)[e->ifOut12 frameNumberWithTime:NULL], (unsigned)st, pk);
    }

    e->last_completion[ep] = mach_absolute_time();
    if (bad) {
        request_recovery(e, "output USB transaction failed");
    } else {
        ftp_output_complete(&e->output, (unsigned)si, (unsigned)ep);
        // Both endpoints must finish, and slots must recycle in USB order.
        // A faster endpoint cannot overwrite the slower endpoint's next block.
        while (!atomic_load(&e->stopping) && ftp_output_ready(&e->output)) {
            unsigned slot = e->output.next;
            uint64_t hw = e->slots[slot].end_time[0];
            if (!hw && e->n_out == 2) hw = e->slots[slot].end_time[1];
            if (!hw) {
                request_recovery(e, "no output USB timestamp");
                break;
            }
            render_slot(e, &e->slots[slot]);
            clock_tick(e, hw);
            if (atomic_load(&e->stopping)) break;
            ftp_output_advance(&e->output);
            for (int out = 0; out < e->n_out; out++) {
                if (!submit_out(e, (int)slot, out)) break;
            }
        }
    }
    xfer_done(e);
}

static bool submit_out(FTPEngine *e, int si, int ep)
{
    out_slot *s = &e->slots[si];
    iso_xfer *x = &s->x[ep];
    NSMutableData *buf = e->outData[si][ep];
    (e->cfg.little_endian ? ftp_pack_s24le : ftp_pack_s24be)(
        buf.mutableBytes, s->staging, s->total, FTP_OUT_CHANNELS, (unsigned)(2 * ep));
    uint32_t off = 0;
    for (int i = 0; i < e->cfg.pkts; i++) {
        x->tx[i] = (IOUSBHostIsochronousTransaction){ .requestCount = s->sizes[i] * FTP_BYTES_PER_FRAME, .offset = off };
        off += s->sizes[i] * FTP_BYTES_PER_FRAME;
    }
    x->frame = take_frame(e, ep);
    NSError *err = nil;
    xfer_add(e);
    BOOL ok = [e->pOut[ep] enqueueIORequestWithData:buf transactionList:x->tx transactionListCount:(NSUInteger)e->cfg.pkts
                                   firstFrameNumber:x->frame options:IOUSBHostIsochronousTransferOptionsNone error:&err
                                  completionHandler:^(IOReturn st, IOUSBHostIsochronousTransaction tl[]) { out_done(e, si, ep, st, tl); }];
    if (!ok) {
        e->stats.submit_errors++;
        e->stats.last_submit_error = (int)err.code;
        if (getenv("FTP_TRACE")) fprintf(stderr, "trace: OUT%d submit frame %llu now %llu -> %x\n", ep, (unsigned long long)x->frame,
                                         (unsigned long long)[e->ifOut12 frameNumberWithTime:NULL], (unsigned)err.code);
        xfer_done(e);
        request_recovery(e, "OUT submit failed");
    }
    return ok;
}

static void in_done(FTPEngine *e, int si, IOReturn st, IOUSBHostIsochronousTransaction *tl)
{
    e->stats.in_completions++;
    e->stats.in_last_status = st;
    if (fatal(st)) mark_gone(e);
    if (atomic_load(&e->stopping) || atomic_load(&e->gone) || st == kIOReturnAborted) { xfer_done(e); return; }
    e->last_completion[2] = mach_absolute_time();
    if (st != kIOReturnSuccess && st != kIOReturnUnderrun) {
        request_recovery(e, "input USB transfer failed");
        xfer_done(e);
        return;
    }
    const uint8_t *base = e->inData[si].bytes;
    uint32_t frames = 0;
    uint64_t last_capture_time = 0;
    for (int i = 0; i < e->cfg.pkts; i++) {
        if (tl[i].status != kIOReturnSuccess && tl[i].status != kIOReturnUnderrun) {
            e->stats.in_pkt_errors++;
            e->stats.in_last_pkt_status = tl[i].status;
            // A missed capture frame cannot be replayed. Keep the remaining
            // input packets and the independently scheduled playback queue live.
            if (tl[i].status != kIOReturnIsoTooOld)
                request_recovery(e, "input USB transaction failed");
            continue;
        }
        uint32_t n = tl[i].completeCount / FTP_BYTES_PER_FRAME;
        e->stats.in_bytes += tl[i].completeCount;
        if (tl[i].completeCount) e->stats.in_last_len = tl[i].completeCount;
        (e->cfg.little_endian ? ftp_unpack_s24le : ftp_unpack_s24be)(
            e->in_tmp + (size_t)frames * FTP_IN_CHANNELS, base + tl[i].offset, n, FTP_IN_CHANNELS, 0);
        if (n) last_capture_time = tl[i].timeStamp;
        frames += n;
    }
    if (frames && e->cb.capture) e->cb.capture(e->cb.ctx, e->in_pos, last_capture_time, e->in_tmp, frames);
    e->in_pos += frames;
    if (!atomic_load(&e->stopping)) submit_in(e, si);
    xfer_done(e);
}

static bool submit_in(FTPEngine *e, int si)
{
    iso_xfer *x = &e->in_x[si];
    for (int i = 0; i < e->cfg.pkts; i++)
        x->tx[i] = (IOUSBHostIsochronousTransaction){ .requestCount = (uint32_t)e->max_packet, .offset = (uint32_t)(i * e->max_packet) };
    x->frame = take_frame(e, 2);
    NSError *err = nil;
    xfer_add(e);
    BOOL ok = [e->pIn enqueueIORequestWithData:e->inData[si] transactionList:x->tx transactionListCount:(NSUInteger)e->cfg.pkts
                              firstFrameNumber:x->frame options:IOUSBHostIsochronousTransferOptionsNone error:&err
                             completionHandler:^(IOReturn st, IOUSBHostIsochronousTransaction tl[]) { in_done(e, si, st, tl); }];
    if (!ok) {
        e->stats.submit_errors++;
        e->stats.last_submit_error = (int)err.code;
        if (getenv("FTP_TRACE")) fprintf(stderr, "trace: IN submit frame %llu now %llu -> %x\n", (unsigned long long)x->frame,
                                         (unsigned long long)[e->ifOut12 frameNumberWithTime:NULL], (unsigned)err.code);
        xfer_done(e);
        request_recovery(e, "IN submit failed");
    }
    return ok;
}

/* ------------------------------------------------------------- control */

static int set_rate(FTPEngine *e, uint8_t ep, uint32_t rate)
{
    // UAC1 SET_CUR SAMPLING_FREQ_CONTROL on the endpoint (Linux: set_sample_rate_v1)
    NSMutableData *d = [NSMutableData dataWithLength:3];
    uint8_t *b = d.mutableBytes;
    b[0] = (uint8_t)rate; b[1] = (uint8_t)(rate >> 8); b[2] = (uint8_t)(rate >> 16);
    IOUSBDeviceRequest req = { .bmRequestType = 0x22, .bRequest = 0x01, .wValue = 0x0100, .wIndex = ep, .wLength = 3 };
    NSError *err = nil;
    if (![e->dev sendDeviceRequest:req data:d bytesTransferred:NULL completionTimeout:1.0 error:&err]) {
        LOG(e, "SET_CUR rate on EP 0x%02x: %s", ep, err.localizedDescription.UTF8String);
        return err_from(err);
    }
    NSMutableData *rb = [NSMutableData dataWithLength:3];
    IOUSBDeviceRequest get = { .bmRequestType = 0xA2, .bRequest = 0x81, .wValue = 0x0100, .wIndex = ep, .wLength = 3 };
    NSUInteger n = 0;
    if ([e->dev sendDeviceRequest:get data:rb bytesTransferred:&n completionTimeout:1.0 error:nil] && n == 3) {
        const uint8_t *r = rb.bytes;
        uint32_t got = r[0] | (r[1] << 8) | ((uint32_t)r[2] << 16);
        if (got != rate) LOG(e, "EP 0x%02x: requested %u Hz, device reports %u Hz", ep, rate, got);
    }
    return 0;
}

static io_service_t find_device(void)
{
    CFMutableDictionaryRef m = [IOUSBHostDevice createMatchingDictionaryWithVendorID:@(FTP_VID) productID:@(FTP_PID)
                                                                           bcdDevice:nil deviceClass:nil deviceSubclass:nil
                                                                      deviceProtocol:nil speed:nil productIDArray:nil];
    return IOServiceGetMatchingService(kIOMainPortDefault, m); // consumes m
}

static io_service_t find_interface_child(io_service_t device, int number)
{
    io_iterator_t it;
    io_service_t found = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &it) != KERN_SUCCESS) return IO_OBJECT_NULL;
    io_object_t o;
    while ((o = IOIteratorNext(it))) {
        if (!found && IOObjectConformsTo(o, "IOUSBHostInterface")) {
            CFTypeRef n = IORegistryEntryCreateCFProperty(o, CFSTR("bInterfaceNumber"), NULL, 0);
            int v = -1;
            if (n) { CFNumberGetValue(n, kCFNumberIntType, &v); CFRelease(n); }
            if (v == number) { found = o; continue; }
        }
        IOObjectRelease(o);
    }
    IOObjectRelease(it);
    return found;
}

static IOUSBHostInterface *open_interface(FTPEngine *e, io_service_t devsvc, int number)
{
    for (int attempt = 0; attempt < 40; attempt++) {
        io_service_t s = find_interface_child(devsvc, number);
        if (s) {
            NSError *err = nil;
            IOUSBHostInterface *i = [[IOUSBHostInterface alloc] initWithIOService:s options:IOUSBHostObjectInitOptionsNone
                                                                            queue:e->q error:&err interestHandler:nil];
            if (!i) i = [[IOUSBHostInterface alloc] initWithIOService:s options:IOUSBHostObjectInitOptionsDeviceSeize
                                                                queue:e->q error:&err interestHandler:nil];
            IOObjectRelease(s);
            if (i) return i;
            if (attempt == 39) LOG(e, "open interface %d: %s", number, err.localizedDescription.UTF8String);
        }
        usleep(50000);
    }
    return nil;
}

int ftp_open(ftp_dev **out, const ftp_callbacks *cb, int verbose)
{
    @autoreleasepool {
        FTPEngine *e = [FTPEngine new];
        e->verbose = verbose;
        if (cb) e->cb = *cb;
        pthread_mutex_init(&e->lock, NULL);
        pthread_cond_init(&e->cond, NULL);
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        e->ticks_per_ms = 1e6 * (double)tb.denom / (double)tb.numer;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        e->q = dispatch_queue_create("be.jsix.fasttrack.usb", attr);

        io_service_t svc = find_device();
        if (!svc) return -5;
        NSError *err = nil;
        // Capture terminates AppleUSBAudio and every other client (root only).
        e->dev = [[IOUSBHostDevice alloc] initWithIOService:svc options:IOUSBHostObjectInitOptionsDeviceCapture
                                                      queue:e->q error:&err
                                            interestHandler:^(IOUSBHostObject *o, uint32_t type, void *arg) {
            if (type == kIOMessageServiceIsTerminated) mark_gone(e);
        }];
        if (!e->dev) {
            IOObjectRelease(svc);
            LOG(e, "capture device: %s", err.localizedDescription.UTF8String);
            return err_from(err);
        }
        const IOUSBConfigurationDescriptor *cd = e->dev.configurationDescriptor;
        LOG(e, "switching from configuration %d to %d", cd ? cd->bConfigurationValue : 0, FTP_CONFIG_FULL);
        if (![e->dev configureWithValue:FTP_CONFIG_FULL matchInterfaces:NO error:&err]) {
            LOG(e, "set configuration: %s", err.localizedDescription.UTF8String);
            [e->dev destroy];
            IOObjectRelease(svc);
            return err_from(err);
        }
        e->ifOut12 = open_interface(e, svc, FTP_IF_OUT12);
        if (!e->ifOut12) {
            // unregistered interfaces could not be opened: let them register (we hold the capture)
            LOG(e, "retrying configuration with interface matching");
            [e->dev configureWithValue:FTP_CONFIG_FULL matchInterfaces:YES error:&err];
        } else {
            [e->ifOut12 destroy];
            e->ifOut12 = nil;
        }
        e->ifMidi = open_interface(e, svc, FTP_IF_MIDI);
        e->ifOut12 = open_interface(e, svc, FTP_IF_OUT12);
        e->ifOut34 = open_interface(e, svc, FTP_IF_OUT34);
        e->ifInA = open_interface(e, svc, FTP_IF_IN_ANALOG);
        e->ifInD = open_interface(e, svc, FTP_IF_IN_DIGITAL);
        IOObjectRelease(svc);
        if (!e->ifOut12 || !e->ifOut34 || !e->ifInA) {
            LOG(e, "could not open the streaming interfaces");
            [e->ifMidi destroy]; [e->ifOut12 destroy]; [e->ifOut34 destroy]; [e->ifInA destroy]; [e->ifInD destroy];
            [e->dev destroy];
            return -6;
        }
        if (e->ifMidi) {
            e->pMidiIn = [e->ifMidi copyPipeWithAddress:FTP_EP_MIDI_IN error:&err];
            e->pMidiOut = [e->ifMidi copyPipeWithAddress:FTP_EP_MIDI_OUT error:&err];
            e->midiInData = [e->ifMidi ioDataWithCapacity:64 error:&err];
            if (e->pMidiIn && e->midiInData) dispatch_async(e->q, ^{ midi_submit(e); });
        }
        e->watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, e->q);
        dispatch_source_set_timer(e->watchdog, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(e->watchdog, ^{
            check_progress(e, mach_absolute_time());
        });
        dispatch_resume(e->watchdog);
        ftp_dev *d = calloc(1, sizeof *d);
        d->engine = (__bridge_retained void *)e;
        *out = d;
        return 0;
    }
}

bool ftp_running(const ftp_dev *d) { return d && E((ftp_dev *)d)->running; }
void ftp_get_stats(const ftp_dev *d, ftp_stats *out)
{
    FTPEngine *e = E((ftp_dev *)d);
    dispatch_sync(e->q, ^{ *out = e->stats; });
}

uint32_t ftp_output_queue_frames(const ftp_dev *d)
{
    FTPEngine *e = E((ftp_dev *)d);
    return (uint32_t)((uint64_t)e->cfg.rate * (uint64_t)(e->cfg.xfers * e->cfg.pkts) / 1000);
}

static void free_streams(FTPEngine *e)
{
    for (int i = 0; i < MAX_XFERS; i++) {
        free(e->slots[i].staging);
        e->slots[i].staging = NULL;
        e->outData[i][0] = e->outData[i][1] = nil;
        e->inData[i] = nil;
    }
    e->pOut[0] = e->pOut[1] = nil;
    e->pIn = nil;
    free(e->in_tmp);
    e->in_tmp = NULL;
}

int ftp_start(ftp_dev *d, const ftp_stream_config *cfg)
{
    FTPEngine *e = E(d);
    if (e->running) ftp_stop(d);
    if (atomic_load(&e->gone)) return -4;
    pthread_mutex_lock(&e->lock);
    bool drained = e->inflight == 0;
    pthread_mutex_unlock(&e->lock);
    if (!drained) return -6; // Never reuse storage still owned by the kernel.
    free_streams(e);
    if (!ftp_rate_supported(cfg->rate)) return -2;

    @autoreleasepool {
        e->cfg = *cfg;
        if (e->cfg.xfers <= 1 || e->cfg.xfers > MAX_XFERS) e->cfg.xfers = 2;
        if (e->cfg.pkts <= 0 || e->cfg.pkts > MAX_PKTS) e->cfg.pkts = 8;
        if (e->cfg.input_iface != FTP_IF_IN_DIGITAL || !e->ifInD) e->cfg.input_iface = FTP_IF_IN_ANALOG;
        const char *env;
        if ((env = getenv("FTP_XFERS")) && atoi(env) > 1 && atoi(env) <= MAX_XFERS) e->cfg.xfers = atoi(env);
        if ((env = getenv("FTP_PKTS")) && atoi(env) > 0 && atoi(env) <= MAX_PKTS) e->cfg.pkts = atoi(env);

        // Full-speed USB reserves at most ~1350 bytes/frame for periodic traffic,
        // and bit-stuffing overhead is counted on top of wMaxPacketSize. At
        // 44.1/48 kHz alt 2 (296 B) carries all 4 outputs + input. At 88.2/96 kHz
        // alt 3 (584 B) fits only ONE stream: macOS refuses the second endpoint
        // (kIOReturnNotFound), so high rates are output 1/2 only.
        bool high = e->cfg.rate > 48000;
        e->alt = high ? FTP_ALT_24BIT_96K : FTP_ALT_24BIT_48K;
        e->max_packet = high ? FTP_MAX_PACKET : FTP_MAX_PACKET_48K;
        e->n_out = (high || e->cfg.no_out34) ? 1 : 2;
        e->use_in = !e->cfg.no_input && !high;
        IOUSBHostInterface *inIf = e->cfg.input_iface == FTP_IF_IN_DIGITAL ? e->ifInD : e->ifInA;
        IOUSBHostInterface *otherIn = inIf == e->ifInA ? e->ifInD : e->ifInA;
        uint8_t inEp = inIf == e->ifInA ? FTP_EP_IN_ANALOG : FTP_EP_IN_DIGITAL;
        memset(&e->stats, 0, sizeof e->stats);

        NSError *err = nil;
        if (otherIn) [otherIn selectAlternateSetting:0 error:nil];
        if (![e->ifOut12 selectAlternateSetting:(NSUInteger)e->alt error:&err]) { LOG(e, "IF2 alt %d: %s", e->alt, err.localizedDescription.UTF8String); return err_from(err); }
        if (![e->ifOut34 selectAlternateSetting:(NSUInteger)(e->n_out == 2 ? e->alt : 0) error:&err]) { LOG(e, "IF3: %s", err.localizedDescription.UTF8String); return err_from(err); }
        if (![inIf selectAlternateSetting:(NSUInteger)(e->use_in ? e->alt : 0) error:&err]) { LOG(e, "IN IF: %s", err.localizedDescription.UTF8String); return err_from(err); }
        int r;
        if ((r = set_rate(e, FTP_EP_OUT12, e->cfg.rate))) return r;
        if (e->n_out == 2 && (r = set_rate(e, FTP_EP_OUT34, e->cfg.rate))) return r;

        e->pOut[0] = [e->ifOut12 copyPipeWithAddress:FTP_EP_OUT12 error:&err];
        e->pOut[1] = e->n_out == 2 ? [e->ifOut34 copyPipeWithAddress:FTP_EP_OUT34 error:&err] : nil;
        e->pIn = e->use_in ? [inIf copyPipeWithAddress:inEp error:&err] : nil;
        if (!e->pOut[0] || (e->n_out == 2 && !e->pOut[1]) || (e->use_in && !e->pIn)) {
            LOG(e, "copy pipes: %s", err.localizedDescription.UTF8String);
            return err_from(err);
        }

        e->max_frames = ftp_sched_max(e->cfg.rate);
        ftp_sched_init(&e->sched, e->cfg.rate);
        e->out_pos = e->in_pos = 0;
        e->dll_init = false;
        ftp_output_init(&e->output, (unsigned)e->cfg.xfers, (unsigned)e->n_out);
        atomic_store(&e->stopping, false);

        size_t out_len = (size_t)e->cfg.pkts * e->max_frames * FTP_BYTES_PER_FRAME;
        size_t in_len = (size_t)e->cfg.pkts * (size_t)e->max_packet;
        e->in_tmp = calloc((size_t)e->cfg.pkts * (FTP_MAX_PACKET / FTP_BYTES_PER_FRAME) * FTP_IN_CHANNELS, sizeof(float));
        for (int i = 0; i < e->cfg.xfers; i++) {
            out_slot *s = &e->slots[i];
            memset(s, 0, sizeof *s);
            s->staging = calloc((size_t)e->cfg.pkts * e->max_frames * FTP_OUT_CHANNELS, sizeof(float));
            for (int ep = 0; ep < e->n_out; ep++) {
                e->outData[i][ep] = [(ep ? e->ifOut34 : e->ifOut12) ioDataWithCapacity:out_len error:&err];
                if (!e->outData[i][ep]) { LOG(e, "ioData: %s", err.localizedDescription.UTF8String); free_streams(e); return err_from(err); }
            }
            if (e->use_in) {
                e->inData[i] = [inIf ioDataWithCapacity:in_len error:&err];
                if (!e->inData[i]) { LOG(e, "ioData: %s", err.localizedDescription.UTF8String); free_streams(e); return err_from(err); }
            }
        }

        // Prime: all streams start on the same frame, a few ms in the future.
        __block bool primed = true;
        dispatch_sync(e->q, ^{
            e->running = true;
            // The first enqueue on a fresh pipe takes several ms; starting only
            // 4 frames ahead made the first packets kIOReturnIsoTooOld.
            uint64_t f0 = [e->ifOut12 frameNumberWithTime:NULL] + 12;
            e->trace_left = 24;
            if (getenv("FTP_TRACE")) fprintf(stderr, "trace: prime at frame %llu (now %llu)\n", (unsigned long long)f0, (unsigned long long)(f0 - 12));
            for (int i = 0; i < 3; i++) e->next_frame[i] = f0;
            for (int i = 0; i < e->cfg.xfers; i++) {
                render_slot(e, &e->slots[i]);
                for (int ep = 0; ep < e->n_out; ep++) {
                    if (!submit_out(e, i, ep)) { primed = false; break; }
                }
                if (primed && e->use_in && !submit_in(e, i)) primed = false;
                if (!primed) break;
            }
            uint64_t now = mach_absolute_time();
            for (int i = 0; i < 3; i++) e->last_completion[i] = now;
        });
        if (!primed) { ftp_stop(d); return -1; }
        LOG(e, "streaming %u Hz alt %d: outputs %s, input %s, %d x %d ms transfers (IOUSBHost)", e->cfg.rate, e->alt,
            e->n_out == 2 ? "1-4" : "1/2", e->use_in ? (inIf == e->ifInA ? "analog" : "digital") : "off", e->cfg.xfers, e->cfg.pkts);
        return 0;
    }
}

void ftp_stop(ftp_dev *d)
{
    FTPEngine *e = E(d);
    if (!e->running) return;
    atomic_store(&e->stopping, true);
    dispatch_sync(e->q, ^{
        for (int ep = 0; ep < 2; ep++) if (e->pOut[ep]) [e->pOut[ep] abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil];
        if (e->pIn) [e->pIn abortWithOption:IOUSBHostAbortOptionAsynchronous error:nil];
    });
    pthread_mutex_lock(&e->lock);
    while (e->inflight > 0) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_sec += 2;
        if (pthread_cond_timedwait(&e->cond, &e->lock, &ts) != 0) { LOG(e, "stop: %d transfers stuck", e->inflight); break; }
    }
    bool clean = e->inflight == 0;
    pthread_mutex_unlock(&e->lock);
    if (!atomic_load(&e->gone)) {
        [e->ifOut12 selectAlternateSetting:0 error:nil];
        [e->ifOut34 selectAlternateSetting:0 error:nil];
        [(e->cfg.input_iface == FTP_IF_IN_DIGITAL ? e->ifInD : e->ifInA) selectAlternateSetting:0 error:nil];
    }
    if (clean) free_streams(e); // otherwise keep buffers alive for the kernel
    e->running = false;
}

void ftp_close(ftp_dev *d)
{
    if (!d) return;
    FTPEngine *e = (__bridge_transfer FTPEngine *)d->engine;
    ftp_dev tmp = { (__bridge void *)e };
    ftp_stop(&tmp);
    atomic_store(&e->closing, true);
    if (e->watchdog) { dispatch_source_cancel(e->watchdog); e->watchdog = nil; }
    @autoreleasepool {
        if (e->pMidiIn) [e->pMidiIn abortWithOption:IOUSBHostAbortOptionSynchronous error:nil];
        [e->ifMidi destroy]; [e->ifOut12 destroy]; [e->ifOut34 destroy]; [e->ifInA destroy]; [e->ifInD destroy];
        // destroy resets the device and re-registers drivers: AppleUSBAudio takes over again
        [e->dev destroy];
    }
    // Late completions retain the engine after a drain timeout. Its lock and
    // condition must remain valid until those callbacks have returned.
    free(d);
}
