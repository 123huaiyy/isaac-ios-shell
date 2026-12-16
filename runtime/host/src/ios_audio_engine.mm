/* ios_audio_engine.mm -- Native iOS AVAudioEngine backend for OpenAL host model.
 *
 * Implements the 11 strong isaac_audio_backend_* hooks called by host_audio.c
 * (plus legacy isaac_audio_js_* forwarding shims) directly on top of Apple's
 * AVAudioEngine + AVAudioPlayerNode + AVAudioUnitVarispeed, supporting:
 *   - Canonical 48 kHz stereo Float32 pipeline (zero resampling for 48 kHz music)
 *   - Alignment-safe PCM decoding via host_audio.c's isaac_audio_pcm_to_f32
 *   - Static SFX playback (loop, OpenAL speed+pitch varispeed, gain, offset slice)
 *   - Streaming Ogg/Vorbis music queues with head/offset resume and zero-churn node pooling
 *   - Hardware silent-switch safe AVAudioSession (Playback + MixWithOthers fallback Ambient)
 *   - Interruption, route change, graph configuration, and foreground resume recovery
 */
#if defined(__APPLE__)
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <cmath>
#import <cstdio>
#import <cstring>
#import <mutex>
#import <unordered_map>
#import <utility>
#import <vector>

extern "C" {

void isaac_audio_pcm_to_f32(const uint8_t *pcm, uint32_t frames, int channels, int bits,
                            float *ch0, float *ch1);
int isaac_audio_trace_on(void);

struct IsaacAudioSource {
    AVAudioPlayerNode *player = nil;
    AVAudioUnitVarispeed *varispeed = nil;
    float gain = 1.0f;
    float pitch = 1.0f;
    bool playing = false;
    bool looping = false;
    bool streaming = false;
    bool attached = false;
    std::vector<uint32_t> queue;
};

static constexpr double kIsaacAudioSampleRate = 48000.0;
static constexpr size_t kIsaacAudioPoolMax = 48;

static AVAudioEngine *g_engine = nil;
static AVAudioFormat *g_canon_fmt = nil;
static std::recursive_mutex g_audio_mtx;
static std::unordered_map<uint32_t, AVAudioPCMBuffer *> g_buffers;
static std::unordered_map<uint32_t, IsaacAudioSource> g_sources;
static std::vector<std::pair<AVAudioPlayerNode *, AVAudioUnitVarispeed *>> g_free_chains;
static bool g_interrupted = false;
static bool g_logged_engine_ready = false;
static bool g_logged_first_buf = false;
static bool g_logged_first_play = false;
static int g_played = 0, g_scheduled = 0;

static float clamp_gain(float g) {
    if (!std::isfinite(g) || g < 0.0f) return 0.0f;
    return (g > 4.0f) ? 4.0f : g;
}

static float clamp_pitch(float p) {
    if (!std::isfinite(p) || p <= 0.0f) return 1.0f;
    if (p < 0.25f) return 0.25f;
    if (p > 4.0f) return 4.0f;
    return p;
}

static AVAudioFormat *canonical_format(void) {
    if (!g_canon_fmt) {
        g_canon_fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:kIsaacAudioSampleRate channels:2];
    }
    return g_canon_fmt;
}

static void activate_session_locked(void) {
    @try {
        AVAudioSession *sess = [AVAudioSession sharedInstance];
        NSError *err = nil;
        if (![sess setCategory:AVAudioSessionCategoryPlayback
                   withOptions:AVAudioSessionCategoryOptionMixWithOthers
                         error:&err]) {
            fprintf(stderr, "[isaac][audio][ios] Playback session failed (%s), trying Ambient\n",
                    err ? err.localizedDescription.UTF8String : "unknown");
            err = nil;
            [sess setCategory:AVAudioSessionCategoryAmbient
                  withOptions:AVAudioSessionCategoryOptionMixWithOthers
                        error:&err];
        }
        err = nil;
        if (![sess setActive:YES error:&err] && err) {
            fprintf(stderr, "[isaac][audio][ios] setActive(YES) failed: %s\n",
                    err.localizedDescription.UTF8String);
        }
    } @catch (NSException *ex) {
        fprintf(stderr, "[isaac][audio][ios] exception in activate_session: %s\n",
                ex.reason ? ex.reason.UTF8String : "unknown");
    }
}

static bool ensure_audio_engine_locked(void);
static void schedule_pcm_on_source(IsaacAudioSource &s, AVAudioPCMBuffer *buf, AVAudioPlayerNodeBufferOptions opts);

static void resume_active_players_locked(bool reschedule_streams) {
    if (g_interrupted) return;
    activate_session_locked();
    if (!ensure_audio_engine_locked()) return;
    for (auto &kv : g_sources) {
        auto &s = kv.second;
        if (!s.playing || !s.player || s.player.isPlaying) continue;
        @try {
            if (reschedule_streams && s.streaming && !s.queue.empty()) {
                [s.player stop];
                for (uint32_t bid : s.queue) {
                    auto it = g_buffers.find(bid);
                    if (it != g_buffers.end() && it->second) {
                        schedule_pcm_on_source(s, it->second, (AVAudioPlayerNodeBufferOptions)0);
                    }
                }
            }
            [s.player play];
        } @catch (NSException *) {}
    }
}

static void register_observers_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
            AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNum.unsignedIntegerValue;
            std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
            if (type == AVAudioSessionInterruptionTypeBegan) {
                g_interrupted = true;
            } else if (type == AVAudioSessionInterruptionTypeEnded) {
                g_interrupted = false;
                resume_active_players_locked(false);
            }
        }];
        [nc addObserverForName:AVAudioEngineConfigurationChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
            resume_active_players_locked(true);
        }];
        [nc addObserverForName:AVAudioSessionRouteChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
            resume_active_players_locked(true);
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
            g_interrupted = false;
            resume_active_players_locked(false);
        }];
    });
}

static bool create_attached_chain_locked(AVAudioPlayerNode **outPlayer, AVAudioUnitVarispeed **outVarispeed) {
    if (!g_engine) return false;
    @try {
        AVAudioFormat *fmt = canonical_format();
        AVAudioPlayerNode *player = [[AVAudioPlayerNode alloc] init];
        AVAudioUnitVarispeed *vs = [[AVAudioUnitVarispeed alloc] init];
        [g_engine attachNode:player];
        [g_engine attachNode:vs];
        [g_engine connect:player to:vs format:fmt];
        [g_engine connect:vs to:g_engine.mainMixerNode format:fmt];
        *outPlayer = player;
        *outVarispeed = vs;
        return true;
    } @catch (NSException *ex) {
        fprintf(stderr, "[isaac][audio][ios] attachNode exception: %s\n",
                ex.reason ? ex.reason.UTF8String : "unknown");
        *outPlayer = nil;
        *outVarispeed = nil;
        return false;
    }
}

static bool ensure_audio_engine_locked(void) {
    if (g_interrupted) return false;
    register_observers_once();
    @try {
        if (!g_engine) {
            activate_session_locked();
            g_engine = [[AVAudioEngine alloc] init];
            [g_engine mainMixerNode];
            for (int i = 0; i < 8; ++i) {
                AVAudioPlayerNode *p = nil;
                AVAudioUnitVarispeed *v = nil;
                if (create_attached_chain_locked(&p, &v)) {
                    g_free_chains.push_back({p, v});
                } else {
                    break;
                }
            }
            [g_engine prepare];
        }
        if (!g_engine.isRunning) {
            activate_session_locked();
            NSError *err = nil;
            [g_engine prepare];
            if (![g_engine startAndReturnError:&err] && err) {
                fprintf(stderr, "[isaac][audio][ios] AVAudioEngine start failed: %s\n",
                        err.localizedDescription.UTF8String);
            }
        }
        if (!g_logged_engine_ready && g_engine && g_engine.isRunning) {
            g_logged_engine_ready = true;
            AVAudioSession *sess = [AVAudioSession sharedInstance];
            fprintf(stderr,
                    "[isaac][audio][ios] AVAudioEngine running (category=%s, hwRate=%.0f Hz, canonRate=%.0f Hz, prewarm=%zu)\n",
                    sess.category.UTF8String, sess.sampleRate, kIsaacAudioSampleRate, g_free_chains.size());
        }
        return g_engine && g_engine.isRunning;
    } @catch (NSException *ex) {
        fprintf(stderr, "[isaac][audio][ios] exception starting AVAudioEngine: %s\n",
                ex.reason ? ex.reason.UTF8String : "unknown");
        return false;
    }
}

static IsaacAudioSource &get_source_locked(uint32_t src_id) {
    auto &s = g_sources[src_id];
    if (!s.player) {
        if (!g_free_chains.empty()) {
            auto pair = g_free_chains.back();
            g_free_chains.pop_back();
            s.player = pair.first;
            s.varispeed = pair.second;
            s.attached = true;
        } else if (ensure_audio_engine_locked()) {
            AVAudioPlayerNode *p = nil;
            AVAudioUnitVarispeed *v = nil;
            if (create_attached_chain_locked(&p, &v)) {
                s.player = p;
                s.varispeed = v;
                s.attached = true;
                if (!g_engine.isRunning) {
                    NSError *err = nil;
                    [g_engine prepare];
                    [g_engine startAndReturnError:&err];
                }
            }
        }
        if (s.player) s.player.volume = s.gain;
        if (s.varispeed) s.varispeed.rate = s.pitch;
    }
    return s;
}

static AVAudioPCMBuffer *resample_stereo_to_48k(AVAudioPCMBuffer *src) {
    if (!src) return nil;
    AVAudioFormat *dstFmt = canonical_format();
    if (std::fabs(src.format.sampleRate - kIsaacAudioSampleRate) < 1.0 &&
        src.format.channelCount == 2 &&
        src.format.commonFormat == AVAudioPCMFormatFloat32 && !src.format.interleaved) {
        return src;
    }
    AVAudioConverter *conv = [[AVAudioConverter alloc] initFromFormat:src.format toFormat:dstFmt];
    if (!conv) return nil;
    conv.primeMethod = AVAudioConverterPrimeMethod_None;
    double ratio = kIsaacAudioSampleRate / src.format.sampleRate;
    AVAudioFrameCount outFrames = (AVAudioFrameCount)std::ceil((double)src.frameLength * ratio) + 64u;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:dstFmt frameCapacity:outFrames];
    __block BOOL supplied = NO;
    NSError *err = nil;
    AVAudioConverterOutputStatus st = [conv convertToBuffer:out
                                                    error:&err
                                       withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount inPackets,
                                                                           AVAudioConverterInputStatus *outStatus) {
        (void)inPackets;
        if (supplied) {
            *outStatus = AVAudioConverterInputStatus_EndOfStream;
            return nil;
        }
        supplied = YES;
        *outStatus = AVAudioConverterInputStatus_HaveData;
        return src;
    }];
    if (st == AVAudioConverterOutputStatus_Error || err || out.frameLength == 0) {
        return nil;
    }
    return out;
}

static AVAudioPCMBuffer *slice_buffer_offset(AVAudioPCMBuffer *src, float offset_sec) {
    if (!src || offset_sec <= 0.005f) return src;
    double sr = src.format.sampleRate;
    if (sr <= 0.0) return src;
    AVAudioFrameCount start = (AVAudioFrameCount)((double)offset_sec * sr);
    if (start == 0) return src;
    if (start >= src.frameLength) return nil;
    AVAudioFrameCount rem = src.frameLength - start;
    AVAudioPCMBuffer *sub = [[AVAudioPCMBuffer alloc] initWithPCMFormat:src.format frameCapacity:rem];
    if (!sub) return src;
    sub.frameLength = rem;
    AVAudioChannelCount chs = src.format.channelCount;
    for (AVAudioChannelCount c = 0; c < chs; ++c) {
        std::memcpy(sub.floatChannelData[c], src.floatChannelData[c] + start, rem * sizeof(float));
    }
    return sub;
}

static void schedule_pcm_on_source(IsaacAudioSource &s, AVAudioPCMBuffer *buf, AVAudioPlayerNodeBufferOptions opts) {
    if (!s.player || !buf || buf.frameLength == 0) return;
    @try {
        [s.player scheduleBuffer:buf atTime:nil options:opts completionHandler:nil];
        ++g_scheduled;
    } @catch (NSException *ex) {
        fprintf(stderr, "[isaac][audio][ios] scheduleBuffer exception: %s\n",
                ex.reason ? ex.reason.UTF8String : "unknown");
    }
}

/* ---- Strong hooks called directly by host_audio.c ----------------------- */

void isaac_audio_backend_buffer(uint32_t id, const void *pcm, uint32_t bytes,
                                int channels, int bits, int freq) {
    if (!pcm || !bytes || (channels != 1 && channels != 2) || (bits != 8 && bits != 16) || freq <= 0) return;
    uint32_t frameBytes = (uint32_t)channels * (uint32_t)(bits / 8);
    uint32_t frames = bytes / frameBytes;
    if (!frames) return;

    @autoreleasepool {
        AVAudioFormat *stereoSrcFmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:(double)freq channels:2];
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:stereoSrcFmt frameCapacity:frames];
        if (!buf) return;
        buf.frameLength = frames;
        float *ch0 = buf.floatChannelData[0];
        float *ch1 = buf.floatChannelData[1];
        if (channels == 1) {
            isaac_audio_pcm_to_f32((const uint8_t *)pcm, frames, 1, bits, ch0, NULL);
            std::memcpy(ch1, ch0, (size_t)frames * sizeof(float));
        } else {
            isaac_audio_pcm_to_f32((const uint8_t *)pcm, frames, 2, bits, ch0, ch1);
        }
        AVAudioPCMBuffer *norm = resample_stereo_to_48k(buf);
        if (!norm) return;

        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        g_buffers[id] = norm;
        if (!g_logged_first_buf) {
            g_logged_first_buf = true;
            fprintf(stderr, "[isaac][audio][ios] first buffer uploaded id=%u %dHz->48kHz %uch->2ch %u->%u frames\n",
                    id, freq, channels, frames, (unsigned)norm.frameLength);
        }
    }
}

void isaac_audio_backend_queue(uint32_t src, uint32_t buffer) {
    @autoreleasepool {
        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        auto &s = get_source_locked(src);
        s.streaming = true;
        s.queue.push_back(buffer);
        if (s.playing && ensure_audio_engine_locked() && s.player) {
            auto it = g_buffers.find(buffer);
            if (it != g_buffers.end() && it->second) {
                schedule_pcm_on_source(s, it->second, (AVAudioPlayerNodeBufferOptions)0);
                if (!s.player.isPlaying) {
                    @try { [s.player play]; } @catch (NSException *) {}
                }
            }
        }
    }
}

void isaac_audio_backend_unqueue(uint32_t src, uint32_t n) {
    std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it == g_sources.end()) return;
    auto &q = it->second.queue;
    if (n >= q.size()) q.clear();
    else if (n > 0) q.erase(q.begin(), q.begin() + n);
}

void isaac_audio_backend_play(uint32_t src, uint32_t buffer, float gain, float pitch,
                              int looping, int streaming, uint32_t head, float offset_sec) {
    @autoreleasepool {
        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        if (!ensure_audio_engine_locked()) return;
        auto &s = get_source_locked(src);
        if (!s.player) return;

        s.gain = clamp_gain(gain);
        s.pitch = clamp_pitch(pitch);
        s.looping = (looping != 0);
        s.streaming = (streaming != 0);
        s.player.volume = s.gain;
        if (s.varispeed) s.varispeed.rate = s.pitch;

        @try { [s.player stop]; } @catch (NSException *) {}

        if (streaming) {
            for (size_t i = head; i < s.queue.size(); ++i) {
                auto it = g_buffers.find(s.queue[i]);
                if (it == g_buffers.end() || !it->second) continue;
                AVAudioPCMBuffer *chunk = (i == head) ? slice_buffer_offset(it->second, offset_sec) : it->second;
                schedule_pcm_on_source(s, chunk, (AVAudioPlayerNodeBufferOptions)0);
            }
        } else if (buffer != 0) {
            auto it = g_buffers.find(buffer);
            if (it != g_buffers.end() && it->second) {
                AVAudioPlayerNodeBufferOptions opts = looping ? AVAudioPlayerNodeBufferLoops : (AVAudioPlayerNodeBufferOptions)0;
                AVAudioPCMBuffer *chunk = looping ? it->second : slice_buffer_offset(it->second, offset_sec);
                schedule_pcm_on_source(s, chunk, opts);
            }
        }

        @try {
            [s.player play];
            s.playing = true;
            ++g_played;
            if (!g_logged_first_play) {
                g_logged_first_play = true;
                fprintf(stderr,
                        "[isaac][audio][ios] first play src=%u (%s) buf=%u gain=%.3f pitch=%.2f scheduled=%d\n",
                        src, streaming ? "stream" : "static", buffer, (double)s.gain, (double)s.pitch, g_scheduled);
            }
        } @catch (NSException *ex) {
            s.playing = false;
            fprintf(stderr, "[isaac][audio][ios] play exception: %s\n",
                    ex.reason ? ex.reason.UTF8String : "unknown");
        }
    }
}

void isaac_audio_backend_stop(uint32_t src) {
    @autoreleasepool {
        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        auto it = g_sources.find(src);
        if (it == g_sources.end()) return;
        it->second.playing = false;
        if (it->second.player) {
            @try { [it->second.player stop]; } @catch (NSException *) {}
        }
    }
}

void isaac_audio_backend_pause(uint32_t src) {
    /* host_audio.c tracks pause_ms/processed and re-submits (head, offset_sec) on resume,
     * so stopping the player queue matches OpenAL + host_audio_web cleanly. */
    isaac_audio_backend_stop(src);
}

void isaac_audio_backend_clear(uint32_t src) {
    @autoreleasepool {
        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        auto it = g_sources.find(src);
        if (it == g_sources.end()) return;
        it->second.playing = false;
        it->second.streaming = false;
        it->second.queue.clear();
        if (it->second.player) {
            @try { [it->second.player stop]; } @catch (NSException *) {}
        }
    }
}

void isaac_audio_backend_delete(uint32_t src) {
    @autoreleasepool {
        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        auto it = g_sources.find(src);
        if (it == g_sources.end()) return;
        auto &s = it->second;
        if (s.player) {
            @try { [s.player stop]; } @catch (NSException *) {}
            if (s.attached && s.varispeed && g_engine && g_free_chains.size() < kIsaacAudioPoolMax) {
                s.player.volume = 1.0f;
                s.varispeed.rate = 1.0f;
                g_free_chains.push_back({s.player, s.varispeed});
            } else if (s.attached && g_engine) {
                @try {
                    [g_engine detachNode:s.player];
                    if (s.varispeed) [g_engine detachNode:s.varispeed];
                } @catch (NSException *) {}
            }
        }
        g_sources.erase(it);
    }
}

void isaac_audio_backend_gain(uint32_t src, float gain) {
    std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
    auto &s = get_source_locked(src);
    s.gain = clamp_gain(gain);
    if (s.player) s.player.volume = s.gain;
}

void isaac_audio_backend_pitch(uint32_t src, float pitch) {
    std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
    auto &s = get_source_locked(src);
    s.pitch = clamp_pitch(pitch);
    if (s.varispeed) s.varispeed.rate = s.pitch;
}

void isaac_audio_backend_drop_buffer(uint32_t id) {
    std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
    g_buffers.erase(id);
}

/* ---- Legacy isaac_audio_js_* shims (retained for symbol completeness) ---- */

void isaac_audio_js_init(int trace, double max_lead) {
    (void)trace; (void)max_lead;
    std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
    ensure_audio_engine_locked();
}

void isaac_audio_js_buffer(uint32_t id, const uint8_t *pcm, uint32_t bytes, int ch, int bits, int rate) {
    isaac_audio_backend_buffer(id, pcm, bytes, ch, bits, rate);
}

void isaac_audio_js_buffer_f32(uint32_t id, const float *ch0, const float *ch1, uint32_t frames, int rate) {
    if (!ch0 || !frames || rate <= 0) return;
    @autoreleasepool {
        AVAudioFormat *stereoSrcFmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:(double)rate channels:2];
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:stereoSrcFmt frameCapacity:frames];
        if (!buf) return;
        buf.frameLength = frames;
        std::memcpy(buf.floatChannelData[0], ch0, (size_t)frames * sizeof(float));
        std::memcpy(buf.floatChannelData[1], ch1 ? ch1 : ch0, (size_t)frames * sizeof(float));
        AVAudioPCMBuffer *norm = resample_stereo_to_48k(buf);
        if (!norm) return;
        std::lock_guard<std::recursive_mutex> lk(g_audio_mtx);
        g_buffers[id] = norm;
    }
}

void isaac_audio_js_queue(uint32_t src, uint32_t buffer) { isaac_audio_backend_queue(src, buffer); }
void isaac_audio_js_unqueue(uint32_t src, uint32_t n) { isaac_audio_backend_unqueue(src, n); }
void isaac_audio_js_play(uint32_t src, uint32_t buffer, float gain, float pitch, int loop, float offset) {
    isaac_audio_backend_play(src, buffer, gain, pitch, loop, buffer == 0 ? 1 : 0, 0, offset);
}
void isaac_audio_js_stop(uint32_t src) { isaac_audio_backend_stop(src); }
void isaac_audio_js_clear(uint32_t src) { isaac_audio_backend_clear(src); }
void isaac_audio_js_delete(uint32_t src) { isaac_audio_backend_delete(src); }
void isaac_audio_js_gain(uint32_t src, float gain) { isaac_audio_backend_gain(src, gain); }
void isaac_audio_js_pitch(uint32_t src, float pitch) { isaac_audio_backend_pitch(src, pitch); }
void isaac_audio_js_drop(uint32_t id) { isaac_audio_backend_drop_buffer(id); }
int isaac_audio_js_state(void) { return (g_engine && g_engine.isRunning) ? 1 : 0; }
int isaac_audio_js_stat(int which) { return which == 0 ? g_played : g_scheduled; }

} /* extern "C" */

#endif /* TARGET_OS_IPHONE */
#endif /* __APPLE__ */
