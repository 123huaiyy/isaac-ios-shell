#include "isaac_host.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

/* Guest-memory backing for host_audio.c unit testing */
static uint8_t g_guest[0x01000000];
uint8_t *recomp_mem_base = g_guest;
uint32_t g_isaac_ovf_n = 0;
uint32_t g_isaac_ovf[ISAAC_OVF_MAX][2];

static double g_fake_clock_ms = 1000.0;

void isaac_log(const char *fmt, ...) { (void)fmt; }
double isaac_native_now_ms(void) { return g_fake_clock_ms; }
void isaac_native_exit(int status) { (void)status; }
void isaac_native_sleep_ms(unsigned ms) { g_fake_clock_ms += (double)ms; }
void isaac_guest_call(uint32_t va, isaac_cpu *cpu) { (void)va; (void)cpu; }
int isaac_al_send_device_event(CpuState *restrict cpu) { (void)cpu; return 0; }
void isaac_al_census(void) {}

/* Override host_audio.c weak backend clock with deterministic test clock */
double isaac_audio_clock_ms(void) { return g_fake_clock_ms; }

/* host_audio.c OpenAL model entrypoints */
void isaac_audio_gen_sources(uint32_t n, uint32_t out_va);
void isaac_audio_gen_buffers(uint32_t n, uint32_t out_va);
void isaac_audio_delete_sources(uint32_t n, uint32_t va);
void isaac_audio_delete_buffers(uint32_t n, uint32_t va);
void isaac_audio_buffer_data(uint32_t buf, uint32_t format, uint32_t data_va,
                             uint32_t bytes, uint32_t freq);
void isaac_audio_source_i(uint32_t src, uint32_t param, int32_t value);
void isaac_audio_source_f(uint32_t src, uint32_t param, float value);
int32_t isaac_audio_get_source_i(uint32_t src, uint32_t param);
void isaac_audio_play(uint32_t src);
void isaac_audio_stop(uint32_t src);
void isaac_audio_pause(uint32_t src);
void isaac_audio_queue(uint32_t src, uint32_t n, uint32_t bufs_va);
uint32_t isaac_audio_unqueue(uint32_t src, uint32_t n, uint32_t out_va);

static struct {
    int buf_calls;
    uint32_t last_buf_id;
    int last_channels, last_bits, last_freq;
    uint32_t last_bytes;

    int queue_calls;
    int unqueue_calls;
    uint32_t last_unqueued;

    int play_calls;
    uint32_t last_play_src, last_play_buf, last_play_head;
    int last_play_loop, last_play_stream;
    float last_play_gain, last_play_pitch, last_play_offset;

    int pause_calls, stop_calls, clear_calls, delete_calls, drop_calls;
    float last_gain, last_pitch;
} g_cap;

void isaac_audio_backend_buffer(uint32_t id, const void *pcm, uint32_t bytes,
                                int channels, int bits, int freq) {
    (void)pcm;
    ++g_cap.buf_calls;
    g_cap.last_buf_id = id;
    g_cap.last_bytes = bytes;
    g_cap.last_channels = channels;
    g_cap.last_bits = bits;
    g_cap.last_freq = freq;
}

void isaac_audio_backend_play(uint32_t src, uint32_t buffer, float gain, float pitch,
                              int looping, int streaming, uint32_t head, float offset_sec) {
    ++g_cap.play_calls;
    g_cap.last_play_src = src;
    g_cap.last_play_buf = buffer;
    g_cap.last_play_gain = gain;
    g_cap.last_play_pitch = pitch;
    g_cap.last_play_loop = looping;
    g_cap.last_play_stream = streaming;
    g_cap.last_play_head = head;
    g_cap.last_play_offset = offset_sec;
}

void isaac_audio_backend_queue(uint32_t src, uint32_t buffer) {
    (void)src; (void)buffer;
    ++g_cap.queue_calls;
}

void isaac_audio_backend_unqueue(uint32_t src, uint32_t n) {
    (void)src;
    ++g_cap.unqueue_calls;
    g_cap.last_unqueued = n;
}

void isaac_audio_backend_clear(uint32_t src) { (void)src; ++g_cap.clear_calls; }
void isaac_audio_backend_delete(uint32_t src) { (void)src; ++g_cap.delete_calls; }
void isaac_audio_backend_stop(uint32_t src) { (void)src; ++g_cap.stop_calls; }
void isaac_audio_backend_pause(uint32_t src) { (void)src; ++g_cap.pause_calls; }
void isaac_audio_backend_gain(uint32_t src, float gain) { (void)src; g_cap.last_gain = gain; }
void isaac_audio_backend_pitch(uint32_t src, float pitch) { (void)src; g_cap.last_pitch = pitch; }
void isaac_audio_backend_drop_buffer(uint32_t id) { (void)id; ++g_cap.drop_calls; }

int main(void) {
    /* Verify unaligned 16-bit stereo and 8-bit mono PCM scaling */
    uint8_t raw_stereo[10] = { 0 };
    int16_t s_l = -32768, s_r = 16384;
    memcpy(raw_stereo + 1, &s_l, 2);
    memcpy(raw_stereo + 3, &s_r, 2);
    float c0[2] = {0}, c1[2] = {0};
    isaac_audio_pcm_to_f32(raw_stereo + 1, 1, 2, 16, c0, c1);
    assert(fabsf(c0[0] - (-1.0f)) < 1e-6f);
    assert(fabsf(c1[0] - 0.5f) < 1e-6f);

    uint8_t raw_mono8[2] = { 0, 255 };
    isaac_audio_pcm_to_f32(raw_mono8, 2, 1, 8, c0, NULL);
    assert(fabsf(c0[0] - (-1.0f)) < 1e-6f);
    assert(fabsf(c0[1] - (127.0f / 128.0f)) < 1e-6f);

    /* Allocate 1 source & 2 buffers inside guest arena */
    uint32_t src_va = 0x00500000u, bufs_va = 0x00500100u, pcm_va = 0x00510000u;
    isaac_audio_gen_sources(1, src_va);
    isaac_audio_gen_buffers(2, bufs_va);
    uint32_t src = isaac_r32(src_va);
    uint32_t b0 = isaac_r32(bufs_va);
    uint32_t b1 = isaac_r32(bufs_va + 4u);
    assert(src && b0 && b1);

    /* 48000 Hz stereo 16-bit: 19200 bytes = 0.100 s */
    isaac_audio_buffer_data(b0, 0x1103u, pcm_va, 19200u, 48000u);
    isaac_audio_buffer_data(b1, 0x1103u, pcm_va, 19200u, 48000u);
    assert(g_cap.buf_calls == 2 && g_cap.last_channels == 2 && g_cap.last_bits == 16 && g_cap.last_freq == 48000);

    isaac_audio_queue(src, 2, bufs_va);
    assert(g_cap.queue_calls == 2);

    isaac_audio_source_f(src, 0x100Au, 0.75f); /* AL_GAIN */
    isaac_audio_source_f(src, 0x1003u, 1.00f); /* AL_PITCH */
    isaac_audio_play(src);
    assert(g_cap.play_calls == 1 && g_cap.last_play_stream == 1 && g_cap.last_play_head == 0);
    assert(fabsf(g_cap.last_play_gain - 0.75f) < 1e-6f);

    /* Advance 150 ms -> first buffer (100 ms) retired, 50 ms into second buffer */
    g_fake_clock_ms += 150.0;
    assert(isaac_audio_get_source_i(src, 0x1016u) == 1); /* AL_BUFFERS_PROCESSED */

    /* Pause at +50 ms into second chunk, then resume -> must pass head=1, offset~=0.05s */
    isaac_audio_pause(src);
    assert(g_cap.pause_calls == 1);
    g_fake_clock_ms += 500.0;
    isaac_audio_play(src);
    assert(g_cap.play_calls == 2 && g_cap.last_play_stream == 1 && g_cap.last_play_head == 1);
    assert(fabsf(g_cap.last_play_offset - 0.05f) < 0.005f);

    /* Unqueue first buffer, finish, play static SFX */
    uint32_t out_va = 0x00500200u;
    assert(isaac_audio_unqueue(src, 1, out_va) == 1 && isaac_r32(out_va) == b0 && g_cap.unqueue_calls == 1);
    isaac_audio_stop(src);
    isaac_audio_source_i(src, 0x1009u, 0); /* AL_BUFFER 0 */
    assert(g_cap.stop_calls == 1 && g_cap.clear_calls == 1);

    /* Static 44.1kHz mono 16-bit SFX */
    isaac_audio_buffer_data(b0, 0x1101u, pcm_va, 8820u, 44100u);
    isaac_audio_source_i(src, 0x1009u, (int32_t)b0);
    isaac_audio_source_i(src, 0x1007u, 1); /* AL_LOOPING */
    isaac_audio_play(src);
    assert(g_cap.play_calls == 3 && g_cap.last_play_stream == 0 && g_cap.last_play_buf == b0 && g_cap.last_play_loop == 1);

    isaac_audio_delete_sources(1, src_va);
    isaac_audio_delete_buffers(2, bufs_va);
    assert(g_cap.delete_calls == 1 && g_cap.drop_calls == 2);

    puts("Audio backend hooks and PCM pipeline passed");
    return 0;
}
