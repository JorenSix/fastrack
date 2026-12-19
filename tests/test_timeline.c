// Exercise the HAL implementation without loading it into coreaudiod.
#include <mach/mach_time.h>
static uint64_t now_ticks;
#define mach_absolute_time() now_ticks
#include "../plugin/FastTrackPro.c"
#undef mach_absolute_time
#include "../common/ftp_clock.h"
#include "../common/ftp_format.h"
#include "../common/ftp_output.h"
#include <assert.h>
#include <stdio.h>

static ftp_shm shm;

static void timeline(unsigned rate, unsigned generation)
{
    const unsigned depth = rate <= 48000 ? 3 : 2;
    ftp_output_queue q;
    ftp_output_init(&q, depth, rate <= 48000 ? 2 : 1);
    ftp_sched sched;
    ftp_sched_init(&sched, rate);
    ftp_dll dll;
    // Synthetic 24 MHz host clock, USB periods 50 ppm longer than nominal.
    const double period = 192000 * 1.00005;
    const uint64_t start = 24000000000000ULL;
    ftp_dll_init(&dll, start, 192000, .008, 2);
    shm.generation = generation;
    g_rate = rate;
    uint64_t frames = 0, last_host = 0;
    double last_sample = -1, max_error = 0, repeated_span = 0;
    uint64_t first_host = 0;
    for (unsigned tick = 0; tick < 48 * 3600 * 125; tick++) {
        unsigned slot = tick % depth;
        for (unsigned ep = q.endpoints; ep-- > 0;) {
            ftp_output_complete(&q, slot, ep);
            assert(ftp_output_ready(&q) == (ep == 0));
        }
        ftp_output_advance(&q);
        for (int i = 0; i < 8; i++) frames += ftp_sched_next(&sched);
        now_ticks = start + (uint64_t)(tick * period);
        if (tick) ftp_dll_update(&dll, now_ticks);
        if (tick == 250) ftp_dll_set_bw(&dll, .5);
        // Model the engine's queued sample lead at completion.
        uint64_t anchor = (uint64_t)(tick + depth + 1) * 8 * rate / 1000;
        ftp_shm_write_clock(&shm, anchor, (uint64_t)dll.t0, dll.e2 / (.008 * rate));
        Float64 sample;
        UInt64 host, seed;
        GetZeroTimeStamp(NULL, 0, 0, &sample, &host, &seed);
        assert(seed == ((1ULL << 32) | generation) && sample >= last_sample);
        if (sample != last_sample) {
            assert(host > last_host);
            first_host = host;
        } else {
            repeated_span = fmax(repeated_span, fabs((double)host - first_host) / 24);
        }
        last_sample = sample;
        last_host = host;
        double expected = start + (sample / (.008 * rate) - depth - 1) * period;
        max_error = fmax(max_error, fabs(expected - host) / 24);
    }
    assert(frames == (uint64_t)rate * 48 * 3600);
    printf("%u Hz: 48h, max timestamp error %.3f us\n", rate, max_error);
    printf("Max change at same zero sample %.3f us\n", repeated_span);
    assert(max_error < 50);
}

static void samples(unsigned rate)
{
    // Cross the shared ring boundary with channel-specific asymmetric bytes.
    enum { N = 1024 };
    uint8_t raw[N*12], usb[N*6];
    float mix[N*4], decoded[N*4];
    for (int i = 0; i < N; i++) {
        mix[i*4] = i == 0 ? -1 : 0;
        mix[i*4+1] = .25 * sin(2 * M_PI * 997 * i / rate);
        mix[i*4+2] = 0x123456 / 8388608.f;
        mix[i*4+3] = 1;
    }
    ftp_f32_to_i24le(raw, mix, N*4);
    assert(raw[2] == 128 && raw[6] == 0x56 && raw[11] == 127);
    AudioServerPlugInIOCycleInfo ci = {0};
    uint64_t pos = FTP_RING_FRAMES - 7;
    ci.mOutputTime.mSampleTime = pos;
    DoIOOperation(NULL, 0, 0, 0, kAudioServerPlugInIOOperationWriteMix, N, &ci, raw, NULL);
    assert(shm.out_written_end == pos + N);
    for (int i = 0; i < N; i++)
        ftp_i24le_to_f32(decoded + i*4, shm.out_ring + ((pos+i)%FTP_RING_FRAMES)*12, 4);
    for (int ep = 0; ep < 2; ep++) {
        ftp_pack_s24be(usb, decoded, N, 4, ep*2);
        for (int i = 0; i < N*6; i++)
            assert(usb[i] == raw[i/6*12 + ep*6 + i%6/3*3 + 2-i%3]);
    }
}

// Model a mapping replacement between HAL callbacks, without calling XPC.
static void remap(void)
{
    static ftp_shm replacement;
    UInt64 host, seed1, seed2;
    Float64 before, after;
    g_ticks_per_sample_nominal = 24000000;
    g_rate = 48000;
    shm.generation = replacement.generation = 1;
    replacement.running = 1;
    ftp_shm_write_clock(&shm, 480000, now_ticks, 500);
    GetZeroTimeStamp(NULL, 0, 0, &before, &host, &seed1);
    ftp_shm_write_clock(&replacement, 1024, now_ticks, 500);
    publish_mapping(&replacement);
    GetZeroTimeStamp(NULL, 0, 0, &after, &host, &seed2);
    assert(after < before && seed1 != seed2 && seed2 != 1);
    printf("Remap with matching generations: seed %llu -> %llu, sample %.0f -> %.0f\n",
           seed1, seed2, before, after);
    replacement.clock_seq = 3; // writer held through all read attempts
    GetZeroTimeStamp(NULL, 0, 0, &after, &host, &seed2);
    assert(seed2 == 1 && isfinite(after));
    publish_mapping(&shm);
}

int main(void)
{
    publish_mapping(&shm);
    shm.running = 1;
    unsigned rates[] = {44100,48000,88200,96000};
    for (unsigned i = 0; i < 4; i++) {
        samples(rates[i]);
        timeline(rates[i], i+1);
    }
    remap();
}
