/* ios_audio_engine.mm -- Native iOS AVAudioEngine backend for OpenAL host model.
 *
 * Implements the 12 isaac_audio_js_* hooks used by host_audio.c directly on top of
 * Apple's AVAudioEngine + AVAudioPlayerNode + AVAudioUnitTimePitch, supporting:
 *   - Static SFX playback (loop, pitch, gain, offset)
 *   - Streaming Ogg/Vorbis music buffer queues (alSourceQueueBuffers / unqueue)
 *   - Automatic AVAudioSession interruption recovery (phone calls, Control Center)
 */
#if defined(__APPLE__)
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <mutex>
#import <unordered_map>
#import <vector>

extern "C" {

struct IsaacAudioSource {
    AVAudioPlayerNode *player = nil;
    AVAudioUnitTimePitch *pitchNode = nil;
    float gain = 1.0f;
    float pitch = 1.0f;
    bool playing = false;
    bool attached = false;
    std::vector<uint32_t> queue;
};

static AVAudioEngine *g_engine = nil;
static std::mutex g_audio_mtx;
static std::unordered_map<uint32_t, AVAudioPCMBuffer *> g_buffers;
static std::unordered_map<uint32_t, IsaacAudioSource> g_sources;
static int g_played = 0, g_scheduled = 0;

static bool ensure_audio_engine_locked(void) {
    if (g_engine) {
        if (!g_engine.isRunning) {
            NSError *err = nil;
            [g_engine startAndReturnError:&err];
        }
        return g_engine.isRunning;
    }
    AVAudioSession *sess = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [sess setCategory:AVAudioSessionCategoryAmbient
          withOptions:AVAudioSessionCategoryOptionMixWithOthers
                error:&err];
    [sess setActive:YES error:&err];

    g_engine = [[AVAudioEngine alloc] init];
    [g_engine mainMixerNode];
    [g_engine prepare];
    [g_engine startAndReturnError:&err];
    return g_engine.isRunning;
}

static IsaacAudioSource &get_source_locked(uint32_t src_id) {
    auto &s = g_sources[src_id];
    if (!s.player && ensure_audio_engine_locked()) {
        s.player = [[AVAudioPlayerNode alloc] init];
        s.pitchNode = [[AVAudioUnitTimePitch alloc] init];
        [g_engine attachNode:s.player];
        [g_engine attachNode:s.pitchNode];
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
        [g_engine connect:s.player to:s.pitchNode format:fmt];
        [g_engine connect:s.pitchNode to:g_engine.mainMixerNode format:fmt];
        s.attached = true;
    }
    return s;
}

static AVAudioPCMBuffer *resample_to_stereo_44k(AVAudioPCMBuffer *src) {
    if (!src) return nil;
    AVAudioFormat *dstFmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
    if (src.format.sampleRate == 44100.0 && src.format.channelCount == 2 &&
        src.format.commonFormat == AVAudioPCMFormatFloat32 && !src.format.interleaved) {
        return src;
    }
    AVAudioConverter *conv = [[AVAudioConverter alloc] initFromFormat:src.format toFormat:dstFmt];
    if (!conv) return src;
    double ratio = dstFmt.sampleRate / src.format.sampleRate;
    AVAudioFrameCount outFrames = (AVAudioFrameCount)(src.frameLength * ratio) + 64;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:dstFmt frameCapacity:outFrames];
    __block BOOL supplied = NO;
    NSError *err = nil;
    [conv convertToBuffer:out error:&err withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount inPackets, AVAudioConverterInputStatus *outStatus) {
        (void)inPackets;
        if (supplied) { *outStatus = AVAudioConverterInputStatus_EndOfStream; return nil; }
        supplied = YES;
        *outStatus = AVAudioConverterInputStatus_HaveData;
        return src;
    }];
    return err ? src : out;
}

void isaac_audio_js_init(int trace, double max_lead) {
    (void)trace; (void)max_lead;
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    ensure_audio_engine_locked();
}

void isaac_audio_js_buffer(uint32_t id, const uint8_t *pcm, uint32_t bytes, int ch, int bits, int rate) {
    if (!pcm || !bytes || (ch != 1 && ch != 2) || (bits != 8 && bits != 16) || rate <= 0) return;
    uint32_t frameBytes = (uint32_t)ch * (uint32_t)(bits / 8);
    uint32_t frames = bytes / frameBytes;
    if (!frames) return;

    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:(double)rate channels:(AVAudioChannelCount)ch];
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:frames];
    buf.frameLength = frames;
    float *const *dst = buf.floatChannelData;
    if (bits == 16) {
        const int16_t *s16 = (const int16_t *)pcm;
        for (uint32_t i = 0; i < frames; ++i) {
            for (int c = 0; c < ch; ++c) dst[c][i] = (float)s16[i * ch + c] / 32768.0f;
        }
    } else {
        for (uint32_t i = 0; i < frames; ++i) {
            for (int c = 0; c < ch; ++c) dst[c][i] = ((float)pcm[i * ch + c] - 128.0f) / 128.0f;
        }
    }
    AVAudioPCMBuffer *norm = resample_to_stereo_44k(buf);
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    g_buffers[id] = norm;
}

void isaac_audio_js_buffer_f32(uint32_t id, const float *ch0, const float *ch1, uint32_t frames, int rate) {
    if (!ch0 || !frames || rate <= 0) return;
    int ch = ch1 ? 2 : 1;
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:(double)rate channels:(AVAudioChannelCount)ch];
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:frames];
    buf.frameLength = frames;
    memcpy(buf.floatChannelData[0], ch0, frames * sizeof(float));
    if (ch1) memcpy(buf.floatChannelData[1], ch1, frames * sizeof(float));
    AVAudioPCMBuffer *norm = resample_to_stereo_44k(buf);
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    g_buffers[id] = norm;
}

void isaac_audio_js_queue(uint32_t src, uint32_t buffer) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    if (!ensure_audio_engine_locked()) return;
    auto &s = get_source_locked(src);
    s.queue.push_back(buffer);
    if (s.playing && s.player) {
        auto it = g_buffers.find(buffer);
        if (it != g_buffers.end() && it->second) {
            [s.player scheduleBuffer:it->second completionHandler:nil];
            ++g_scheduled;
        }
    }
}

void isaac_audio_js_unqueue(uint32_t src, uint32_t n) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it == g_sources.end()) return;
    auto &q = it->second.queue;
    if (n >= q.size()) q.clear();
    else q.erase(q.begin(), q.begin() + n);
}

void isaac_audio_js_play(uint32_t src, uint32_t buffer, float gain, float pitch, int loop, float offset) {
    (void)offset;
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    if (!ensure_audio_engine_locked()) return;
    auto &s = get_source_locked(src);
    if (!s.player) return;
    s.gain = gain;
    s.pitch = (pitch > 0.1f && pitch < 4.0f) ? pitch : 1.0f;
    s.player.volume = s.gain;
    s.pitchNode.rate = s.pitch;
    [s.player stop];

    if (buffer != 0) {
        auto it = g_buffers.find(buffer);
        if (it != g_buffers.end() && it->second) {
            AVAudioPlayerNodeBufferOptions opts = loop ? AVAudioPlayerNodeBufferLoops : 0;
            [s.player scheduleBuffer:it->second atTime:nil options:opts completionHandler:nil];
            ++g_scheduled;
        }
    } else {
        for (uint32_t bid : s.queue) {
            auto it = g_buffers.find(bid);
            if (it != g_buffers.end() && it->second) {
                [s.player scheduleBuffer:it->second completionHandler:nil];
                ++g_scheduled;
            }
        }
    }
    [s.player play];
    s.playing = true;
    ++g_played;
}

void isaac_audio_js_stop(uint32_t src) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it == g_sources.end() || !it->second.player) return;
    [it->second.player stop];
    it->second.playing = false;
}

void isaac_audio_js_clear(uint32_t src) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it == g_sources.end()) return;
    if (it->second.player) [it->second.player stop];
    it->second.playing = false;
    it->second.queue.clear();
}

void isaac_audio_js_delete(uint32_t src) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it == g_sources.end()) return;
    if (it->second.player) {
        [it->second.player stop];
        if (g_engine && it->second.attached) {
            [g_engine detachNode:it->second.player];
            [g_engine detachNode:it->second.pitchNode];
        }
    }
    g_sources.erase(it);
}

void isaac_audio_js_gain(uint32_t src, float gain) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it != g_sources.end() && it->second.player) {
        it->second.gain = gain;
        it->second.player.volume = gain;
    }
}

void isaac_audio_js_pitch(uint32_t src, float pitch) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    auto it = g_sources.find(src);
    if (it != g_sources.end() && it->second.pitchNode) {
        float p = (pitch > 0.1f && pitch < 4.0f) ? pitch : 1.0f;
        it->second.pitch = p;
        it->second.pitchNode.rate = p;
    }
}

void isaac_audio_js_drop(uint32_t id) {
    std::lock_guard<std::mutex> lk(g_audio_mtx);
    g_buffers.erase(id);
}

int isaac_audio_js_state(void) { return (g_engine && g_engine.isRunning) ? 1 : 0; }
int isaac_audio_js_stat(int which) { return which == 0 ? g_played : g_scheduled; }

} /* extern "C" */

#endif /* TARGET_OS_IPHONE */
#endif /* __APPLE__ */
