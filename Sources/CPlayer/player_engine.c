#include "player_engine.h"

#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libavcodec/avcodec.h>
#include <libavcodec/codec_desc.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/display.h>
#include <libavutil/error.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>

#include <CoreFoundation/CoreFoundation.h>
#include <CoreVideo/CoreVideo.h>

#define AUDIO_CHUNK 2048
#define AUDIO_READY_SECONDS 4
#define VIDEO_HOLD_MAX 12

typedef struct VideoSlot {
    AVFrame *frame;
    double pts;
    double duration;
} VideoSlot;

struct PlayerMedia {
    AVFormatContext *fmt;
    AVCodecContext *video_ctx;
    AVCodecContext *audio_ctx;
    int video_index;
    int audio_index;
    int cover_index;
    AVPacket *packet;
    AVFrame *video_frame;
    AVFrame *audio_frame;
    AVFrame *rgb;
    SwsContext *sws;
    int sws_fmt;
    int sws_w;
    int sws_h;
    AVBufferRef *hw_device;
    int video_hw;
    int hw_format_chosen;
    SwrContext *swr;
    int swr_rate;
    enum AVSampleFormat swr_fmt;
    AVChannelLayout swr_layout;
    int swr_ready;

    VideoSlot *video_q;
    int video_count;
    int video_cap;

    float *audio_fifo;
    int audio_cap;
    int audio_count;
    double audio_pts;
    float *audio_out;
    int audio_out_cap;

    uint8_t *packed;
    int packed_cap;
    uint8_t *cover;
    int cover_size;
    int cover_w;
    int cover_h;

    int sample_rate;
    int out_channels;
    double start_time;
    double fps;
    double discard_until;
    double last_video_kept;

    int demux_eof;
    int video_flushed;
    int audio_flushed;
    int video_done;
    int audio_done;
    int audio_runout;
    double audio_cursor;
    int have_audio_cursor;

    char fail[256];
};

static void copy_text(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) {
        return;
    }
    if (!src) {
        dst[0] = '\0';
        return;
    }
    snprintf(dst, cap, "%s", src);
}

static void set_av_error(char *err, size_t cap, const char *prefix, int averr) {
    char buf[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(averr, buf, sizeof buf);
    if (err && cap > 0) {
        snprintf(err, cap, "%s: %s", prefix, buf);
    }
}

static int stream_is_text_subtitle(const AVStream *stream);

static void meta_copy(char *dst, size_t cap, AVDictionary *dict, const char *key) {
    AVDictionaryEntry *entry = av_dict_get(dict, key, NULL, 0);
    if (entry && entry->value) {
        copy_text(dst, cap, entry->value);
    }
}

const char *player_ffmpeg_version(void) {
    const char *v = av_version_info();
    return v ? v : "unknown";
}

static void clear_video_queue(PlayerMedia *m) {
    for (int i = 0; i < m->video_count; i++) {
        av_frame_free(&m->video_q[i].frame);
    }
    m->video_count = 0;
    m->last_video_kept = -1.0;
}

static void clear_audio(PlayerMedia *m) {
    m->audio_count = 0;
    m->audio_pts = 0;
    m->have_audio_cursor = 0;
    m->audio_cursor = 0;
    if (m->swr) {
        swr_free(&m->swr);
    }
    m->swr_ready = 0;
}

void player_close(PlayerMedia *m) {
    if (!m) {
        return;
    }
    clear_video_queue(m);
    av_frame_free(&m->video_frame);
    av_frame_free(&m->audio_frame);
    av_frame_free(&m->rgb);
    av_packet_free(&m->packet);
    sws_freeContext(m->sws);
    swr_free(&m->swr);
    av_channel_layout_uninit(&m->swr_layout);
    avcodec_free_context(&m->video_ctx);
    avcodec_free_context(&m->audio_ctx);
    av_buffer_unref(&m->hw_device);
    if (m->fmt) {
        avformat_close_input(&m->fmt);
    }
    free(m->audio_fifo);
    free(m->audio_out);
    free(m->packed);
    free(m->cover);
    free(m->video_q);
    free(m);
}

static int open_decoder(AVCodecContext **out, AVStream *stream, char *err, size_t err_len) {
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) {
        if (err && err_len) {
            snprintf(err, err_len, "No decoder for %s", avcodec_get_name(stream->codecpar->codec_id));
        }
        return -1;
    }
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) {
        if (err && err_len) {
            snprintf(err, err_len, "Out of memory opening %s", codec->name);
        }
        return -1;
    }
    int ret = avcodec_parameters_to_context(ctx, stream->codecpar);
    if (ret < 0) {
        avcodec_free_context(&ctx);
        set_av_error(err, err_len, "Could not copy codec parameters", ret);
        return -1;
    }
    ret = avcodec_open2(ctx, codec, NULL);
    if (ret < 0) {
        avcodec_free_context(&ctx);
        set_av_error(err, err_len, "Could not open decoder", ret);
        return -1;
    }
    *out = ctx;
    return 0;
}

static int codec_supports_videotoolbox(const AVCodec *codec) {
    if (!codec) {
        return 0;
    }
    for (int i = 0;; i++) {
        const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i);
        if (!config) {
            return 0;
        }
        if (config->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX &&
            (config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX)) {
            return 1;
        }
    }
}

static enum AVPixelFormat choose_video_format(AVCodecContext *ctx, const enum AVPixelFormat *fmts) {
    PlayerMedia *media = ctx ? ctx->opaque : NULL;
    if (media) {
        media->hw_format_chosen = 1;
    }
    for (const enum AVPixelFormat *fmt = fmts; fmt && *fmt != AV_PIX_FMT_NONE; fmt++) {
        if (*fmt == AV_PIX_FMT_VIDEOTOOLBOX) {
            if (media) {
                media->video_hw = 1;
            }
            return *fmt;
        }
    }
    if (media) {
        media->video_hw = 0;
    }
    return fmts ? fmts[0] : AV_PIX_FMT_NONE;
}

static int open_video_decoder(PlayerMedia *m, AVStream *stream, char *err, size_t err_len) {
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) {
        if (err && err_len) {
            snprintf(err, err_len, "No decoder for %s", avcodec_get_name(stream->codecpar->codec_id));
        }
        return -1;
    }
    m->video_hw = 0;
    if (codec_supports_videotoolbox(codec)) {
        AVBufferRef *device = NULL;
        int created = av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0);
        if (created >= 0 && device) {
            AVCodecContext *ctx = avcodec_alloc_context3(codec);
            if (ctx) {
                int ret = avcodec_parameters_to_context(ctx, stream->codecpar);
                if (ret >= 0) {
                    ctx->opaque = m;
                    ctx->get_format = choose_video_format;
                    ctx->hw_device_ctx = av_buffer_ref(device);
                    /* VideoToolbox decodes one frame at a time. */
                    ctx->thread_count = 1;
                    ret = avcodec_open2(ctx, codec, NULL);
                }
                /* get_format runs on the first picture, not during open. */
                if (ret >= 0 && ctx->hw_device_ctx) {
                    m->video_ctx = ctx;
                    m->hw_device = device;
                    if (!m->hw_format_chosen) {
                        m->video_hw = 1;
                    }
                    return 0;
                }
                avcodec_free_context(&ctx);
            }
            av_buffer_unref(&device);
            m->hw_device = NULL;
        }
        m->video_hw = 0;
        if (err && err_len) {
            err[0] = '\0';
        }
    }
    return open_decoder(&m->video_ctx, stream, err, err_len);
}

static int ensure_rgb(PlayerMedia *m, int w, int h) {
    if (m->rgb && m->rgb->width == w && m->rgb->height == h && m->rgb->data[0]) {
        return 0;
    }
    av_frame_free(&m->rgb);
    m->rgb = av_frame_alloc();
    if (!m->rgb) {
        return AVERROR(ENOMEM);
    }
    m->rgb->format = AV_PIX_FMT_BGRA;
    m->rgb->width = w;
    m->rgb->height = h;
    m->rgb->color_range = AVCOL_RANGE_JPEG;
    int ret = av_frame_get_buffer(m->rgb, 32);
    if (ret < 0) {
        av_frame_free(&m->rgb);
    }
    return ret;
}

static int convert_bgra(PlayerMedia *m, AVFrame *frame, uint8_t **bytes, int *size, int *w_out, int *h_out) {
    AVFrame *software = frame;
    AVFrame *transferred = NULL;
    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
        transferred = av_frame_alloc();
        if (!transferred) {
            return AVERROR(ENOMEM);
        }
        int moved = av_hwframe_transfer_data(transferred, frame, 0);
        if (moved < 0) {
            av_frame_free(&transferred);
            return moved;
        }
        av_frame_copy_props(transferred, frame);
        if (transferred->width <= 0 || transferred->height <= 0) {
            transferred->width = frame->width;
            transferred->height = frame->height;
        }
        software = transferred;
    }
    int w = software->width > 0 ? software->width : frame->width;
    int h = software->height > 0 ? software->height : frame->height;
    if (w <= 0 || h <= 0 || w > INT_MAX / 4) {
        av_frame_free(&transferred);
        return AVERROR_INVALIDDATA;
    }
    int stride = w * 4;
    if (h > INT_MAX / stride) {
        av_frame_free(&transferred);
        return AVERROR_INVALIDDATA;
    }
    if (m->sws && (m->sws_fmt != software->format || m->sws_w != w || m->sws_h != h)) {
        sws_freeContext(m->sws);
        m->sws = NULL;
    }
    if (!m->sws) {
        m->sws = sws_alloc_context();
        if (!m->sws) {
            av_frame_free(&transferred);
            return AVERROR(ENOMEM);
        }
        /* Playback samples chroma. Bicubic resampling of a full 4K frame
           cannot keep up with the clock on this machine. */
        m->sws->scaler = SWS_SCALE_BILINEAR;
        m->sws->flags = SWS_FAST_BILINEAR;
        m->sws->threads = 4;
        m->sws_fmt = software->format;
        m->sws_w = w;
        m->sws_h = h;
    }
    int ret = ensure_rgb(m, w, h);
    if (ret < 0) {
        av_frame_free(&transferred);
        return ret;
    }
    ret = av_frame_make_writable(m->rgb);
    if (ret < 0) {
        av_frame_free(&transferred);
        return ret;
    }
    ret = sws_scale_frame(m->sws, m->rgb, software);
    av_frame_free(&transferred);
    if (ret < 0) {
        return ret;
    }
    int bytes_needed = stride * h;
    if (m->packed_cap < bytes_needed) {
        uint8_t *grown = realloc(m->packed, (size_t)bytes_needed);
        if (!grown) {
            return AVERROR(ENOMEM);
        }
        m->packed = grown;
        m->packed_cap = bytes_needed;
    }
    for (int y = 0; y < h; y++) {
        memcpy(m->packed + (size_t)y * (size_t)stride,
               m->rgb->data[0] + (size_t)y * (size_t)m->rgb->linesize[0],
               (size_t)stride);
    }
    *bytes = m->packed;
    *size = bytes_needed;
    *w_out = w;
    *h_out = h;
    return 0;
}

static int store_cover(PlayerMedia *m, AVFrame *frame) {
    uint8_t *bytes = NULL;
    int size = 0;
    int w = 0;
    int h = 0;
    int ret = convert_bgra(m, frame, &bytes, &size, &w, &h);
    if (ret < 0 || !bytes || size <= 0) {
        return ret;
    }
    uint8_t *copy = malloc((size_t)size);
    if (!copy) {
        return AVERROR(ENOMEM);
    }
    memcpy(copy, bytes, (size_t)size);
    /* The screen expects premultiplied BGRA. Opaque pixels (alpha 255) stay as they are. */
    for (int i = 0; i + 3 < size; i += 4) {
        unsigned alpha = copy[i + 3];
        if (alpha == 0 || alpha == 255) {
            continue;
        }
        copy[i] = (uint8_t)((copy[i] * alpha + 127) / 255);
        copy[i + 1] = (uint8_t)((copy[i + 1] * alpha + 127) / 255);
        copy[i + 2] = (uint8_t)((copy[i + 2] * alpha + 127) / 255);
    }
    free(m->cover);
    m->cover = copy;
    m->cover_size = size;
    m->cover_w = w;
    m->cover_h = h;
    return 0;
}

static void decode_cover(PlayerMedia *m) {
    if (m->cover_index < 0) {
        return;
    }
    AVStream *stream = m->fmt->streams[m->cover_index];
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) {
        return;
    }
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) {
        return;
    }
    if (avcodec_parameters_to_context(ctx, stream->codecpar) < 0 ||
        avcodec_open2(ctx, codec, NULL) < 0) {
        avcodec_free_context(&ctx);
        return;
    }
    AVPacket *attached = &stream->attached_pic;
    AVFrame *frame = av_frame_alloc();
    if (frame && attached->data && attached->size > 0 &&
        avcodec_send_packet(ctx, attached) >= 0 &&
        avcodec_receive_frame(ctx, frame) >= 0) {
        store_cover(m, frame);
    }
    av_frame_free(&frame);
    avcodec_free_context(&ctx);
}

static double stream_duration(AVFormatContext *fmt) {
    if (fmt->duration != AV_NOPTS_VALUE) {
        return (double)fmt->duration / (double)AV_TIME_BASE;
    }
    double best = 0;
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVStream *stream = fmt->streams[i];
        if (stream->duration != AV_NOPTS_VALUE && stream->time_base.den) {
            double d = stream->duration * av_q2d(stream->time_base);
            if (d > best) {
                best = d;
            }
        }
    }
    return best;
}

PlayerMedia *player_open(const char *path, char *err, size_t err_len) {
    if (err && err_len) {
        err[0] = '\0';
    }
    av_log_set_level(AV_LOG_ERROR);

    PlayerMedia *m = calloc(1, sizeof *m);
    if (!m) {
        if (err && err_len) {
            snprintf(err, err_len, "Out of memory");
        }
        return NULL;
    }
    m->video_index = -1;
    m->audio_index = -1;
    m->cover_index = -1;
    m->discard_until = -1.0;
    m->last_video_kept = -1.0;
    m->out_channels = 2;

    int ret = avformat_open_input(&m->fmt, path, NULL, NULL);
    if (ret < 0) {
        set_av_error(err, err_len, "Could not open", ret);
        player_close(m);
        return NULL;
    }
    m->fmt->flags |= AVFMT_FLAG_GENPTS;
    ret = avformat_find_stream_info(m->fmt, NULL);
    if (ret < 0) {
        set_av_error(err, err_len, "Could not read streams", ret);
        player_close(m);
        return NULL;
    }

    int audio = av_find_best_stream(m->fmt, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    int video = av_find_best_stream(m->fmt, AVMEDIA_TYPE_VIDEO, -1, audio >= 0 ? audio : -1, NULL, 0);
    if (video >= 0 && (m->fmt->streams[video]->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
        video = -1;
    }
    int64_t best_area = -1;
    int best_channels = -1;
    for (unsigned i = 0; i < m->fmt->nb_streams; i++) {
        AVStream *stream = m->fmt->streams[i];
        AVCodecParameters *par = stream->codecpar;
        if (par->codec_type == AVMEDIA_TYPE_VIDEO &&
            (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            if (m->cover_index < 0) {
                m->cover_index = (int)i;
            }
            continue;
        }
        if (par->codec_type == AVMEDIA_TYPE_VIDEO && video < 0) {
            int64_t area = (int64_t)par->width * (int64_t)par->height;
            if (area > best_area) {
                video = (int)i;
                best_area = area;
            }
        }
        if (par->codec_type == AVMEDIA_TYPE_AUDIO && audio < 0) {
            int channels = par->ch_layout.nb_channels;
            if (channels > best_channels) {
                audio = (int)i;
                best_channels = channels;
            }
        }
    }
    if (video < 0 && audio < 0) {
        if (err && err_len) {
            snprintf(err, err_len, "No audio or video stream");
        }
        player_close(m);
        return NULL;
    }

    m->video_index = video;
    m->audio_index = audio;
    m->sws_fmt = -1;
    if (video >= 0) {
        if (open_video_decoder(m, m->fmt->streams[video], err, err_len) != 0) {
            player_close(m);
            return NULL;
        }
    } else {
        m->video_done = 1;
    }
    if (audio >= 0) {
        if (open_decoder(&m->audio_ctx, m->fmt->streams[audio], err, err_len) != 0) {
            player_close(m);
            return NULL;
        }
        m->sample_rate = m->fmt->streams[audio]->codecpar->sample_rate;
    } else {
        m->audio_done = 1;
    }

    if (m->fmt->start_time != AV_NOPTS_VALUE) {
        m->start_time = (double)m->fmt->start_time / (double)AV_TIME_BASE;
    }
    if (video >= 0) {
        AVRational rate = av_guess_frame_rate(m->fmt, m->fmt->streams[video], NULL);
        if (rate.num > 0 && rate.den > 0) {
            m->fps = av_q2d(rate);
        }
    }

    m->packet = av_packet_alloc();
    m->video_frame = av_frame_alloc();
    m->audio_frame = av_frame_alloc();
    if (!m->packet || !m->video_frame || !m->audio_frame) {
        if (err && err_len) {
            snprintf(err, err_len, "Out of memory");
        }
        player_close(m);
        return NULL;
    }

    decode_cover(m);
    return m;
}

int player_probe(PlayerMedia *m, PlayerProbe *out) {
    if (!m || !out) {
        return -1;
    }
    memset(out, 0, sizeof *out);
    out->pixel_aspect = 1.0;
    out->audio_stream = -1;
    out->video_hardware = m->video_hw;
    if (m->fmt->iformat) {
        const char *label = m->fmt->iformat->long_name;
        if (!label || label[0] == '\0') {
            label = m->fmt->iformat->name;
        }
        copy_text(out->container, sizeof out->container, label);
    }
    if (m->fmt->bit_rate > 0) {
        out->format_bit_rate = m->fmt->bit_rate;
    }
    out->duration = stream_duration(m->fmt);
    out->fps = m->fps;
    meta_copy(out->title, sizeof out->title, m->fmt->metadata, "title");
    meta_copy(out->artist, sizeof out->artist, m->fmt->metadata, "artist");
    if (out->artist[0] == '\0') {
        meta_copy(out->artist, sizeof out->artist, m->fmt->metadata, "album_artist");
    }

    if (m->video_index >= 0) {
        AVStream *stream = m->fmt->streams[m->video_index];
        AVCodecParameters *par = stream->codecpar;
        out->has_video = 1;
        out->width = par->width;
        out->height = par->height;
        copy_text(out->video_codec, sizeof out->video_codec, avcodec_get_name(par->codec_id));
        if (par->bit_rate > 0) {
            out->video_bit_rate = par->bit_rate;
        }
        AVRational sar = av_guess_sample_aspect_ratio(m->fmt, stream, NULL);
        if (sar.num > 0 && sar.den > 0) {
            out->pixel_aspect = av_q2d(sar);
        }
        const AVPacketSideData *matrix = av_packet_side_data_get(
            par->coded_side_data,
            par->nb_coded_side_data,
            AV_PKT_DATA_DISPLAYMATRIX);
        if (matrix && matrix->data && matrix->size >= 9 * (int)sizeof(int32_t)) {
            double rotation = av_display_rotation_get((const int32_t *)matrix->data);
            if (!isnan(rotation)) {
                out->rotation = rotation;
            }
        } else {
            AVDictionaryEntry *rotate = av_dict_get(stream->metadata, "rotate", NULL, 0);
            if (rotate && rotate->value) {
                out->rotation = strtod(rotate->value, NULL);
            }
        }
        if (out->title[0] == '\0') {
            meta_copy(out->title, sizeof out->title, stream->metadata, "title");
        }
    }
    if (m->audio_index >= 0) {
        AVStream *stream = m->fmt->streams[m->audio_index];
        AVCodecParameters *par = stream->codecpar;
        out->has_audio = 1;
        out->audio_stream = m->audio_index;
        out->sample_rate = par->sample_rate > 0 ? par->sample_rate : m->sample_rate;
        out->source_channels = par->ch_layout.nb_channels;
        copy_text(out->audio_codec, sizeof out->audio_codec, avcodec_get_name(par->codec_id));
        if (par->bit_rate > 0) {
            out->audio_bit_rate = par->bit_rate;
        }
        if (out->title[0] == '\0') {
            meta_copy(out->title, sizeof out->title, stream->metadata, "title");
        }
        if (out->artist[0] == '\0') {
            meta_copy(out->artist, sizeof out->artist, stream->metadata, "artist");
        }
    }
    out->cover_width = m->cover_w;
    out->cover_height = m->cover_h;
    for (unsigned i = 0; i < m->fmt->nb_streams; i++) {
        if (stream_is_text_subtitle(m->fmt->streams[i])) {
            out->text_subtitles += 1;
        }
    }
    return 0;
}

int player_cover(PlayerMedia *m, const uint8_t **bgra, int *width, int *height) {
    if (!m || !m->cover || m->cover_w <= 0 || m->cover_h <= 0) {
        return 0;
    }
    if (bgra) {
        *bgra = m->cover;
    }
    if (width) {
        *width = m->cover_w;
    }
    if (height) {
        *height = m->cover_h;
    }
    return 1;
}

static double frame_timestamp(AVStream *stream, AVFrame *frame, double fallback) {
    int64_t ts = frame->best_effort_timestamp;
    if (ts == AV_NOPTS_VALUE) {
        ts = frame->pts;
    }
    if (ts == AV_NOPTS_VALUE || stream->time_base.den == 0) {
        return fallback;
    }
    return ts * av_q2d(stream->time_base);
}

static int enqueue_video(PlayerMedia *m, AVFrame *frame) {
    if (m->video_count >= m->video_cap) {
        int cap = m->video_cap > 0 ? m->video_cap * 2 : 8;
        VideoSlot *grown = realloc(m->video_q, (size_t)cap * sizeof(VideoSlot));
        if (!grown) {
            return AVERROR(ENOMEM);
        }
        m->video_q = grown;
        m->video_cap = cap;
    }
    AVStream *stream = m->fmt->streams[m->video_index];
    double pts = frame_timestamp(stream, frame, m->start_time);
    double duration = 0.04;
    if (frame->duration > 0 && stream->time_base.den) {
        duration = frame->duration * av_q2d(stream->time_base);
    } else if (m->fps > 1.0) {
        duration = 1.0 / m->fps;
    }
    if (m->discard_until >= 0 && (pts + duration) <= m->discard_until + 0.0005) {
        return 0;
    }
    /* The screen is drawn at 60 Hz. A closer frame is never shown, and
       preparing it makes 120 fps and 240 fps video fall behind the audio. */
    if (m->last_video_kept >= 0.0 && pts < m->last_video_kept + (1.0 / 60.0) * 0.90) {
        return 0;
    }
    m->last_video_kept = pts;
    AVFrame *held = av_frame_alloc();
    if (!held) {
        return AVERROR(ENOMEM);
    }
    av_frame_move_ref(held, frame);
    int place = m->video_count;
    while (place > 0 && m->video_q[place - 1].pts > pts) {
        m->video_q[place] = m->video_q[place - 1];
        place--;
    }
    m->video_q[place].frame = held;
    m->video_q[place].pts = pts;
    m->video_q[place].duration = duration;
    m->video_count++;
    return 0;
}

static int fifo_reserve(PlayerMedia *m, int frames) {
    int need = m->audio_count + frames;
    if (need <= m->audio_cap) {
        return 0;
    }
    int cap = m->audio_cap > 0 ? m->audio_cap : 4096;
    while (cap < need) {
        cap *= 2;
    }
    float *grown = realloc(m->audio_fifo, (size_t)cap * (size_t)m->out_channels * sizeof(float));
    if (!grown) {
        return AVERROR(ENOMEM);
    }
    m->audio_fifo = grown;
    m->audio_cap = cap;
    return 0;
}

static int fifo_append(PlayerMedia *m, const float *interleaved, int frames, double pts) {
    if (frames <= 0) {
        return 0;
    }
    if (m->discard_until >= 0) {
        double end = pts + (double)frames / (double)m->sample_rate;
        if (end <= m->discard_until + 0.0005) {
            return 0;
        }
        if (pts < m->discard_until) {
            int drop = (int)((m->discard_until - pts) * (double)m->sample_rate);
            if (drop < 0) {
                drop = 0;
            }
            if (drop > frames) {
                drop = frames;
            }
            interleaved += drop * m->out_channels;
            frames -= drop;
            pts += (double)drop / (double)m->sample_rate;
        }
    }
    if (frames <= 0) {
        return 0;
    }
    int ret = fifo_reserve(m, frames);
    if (ret < 0) {
        return ret;
    }
    if (m->audio_count == 0) {
        m->audio_pts = pts;
    }
    memcpy(m->audio_fifo + (size_t)m->audio_count * (size_t)m->out_channels,
           interleaved,
           (size_t)frames * (size_t)m->out_channels * sizeof(float));
    m->audio_count += frames;
    return 0;
}

static int ensure_swr(PlayerMedia *m, AVFrame *frame) {
    int rate = frame->sample_rate > 0 ? frame->sample_rate : m->sample_rate;
    if (rate <= 0) {
        return AVERROR_INVALIDDATA;
    }
    int same = m->swr_ready &&
        m->swr_rate == rate &&
        m->swr_fmt == (enum AVSampleFormat)frame->format &&
        av_channel_layout_compare(&m->swr_layout, &frame->ch_layout) == 0;
    if (same) {
        return 0;
    }
    if (m->swr) {
        swr_free(&m->swr);
    }
    av_channel_layout_uninit(&m->swr_layout);
    if (frame->ch_layout.nb_channels > 0) {
        if (av_channel_layout_copy(&m->swr_layout, &frame->ch_layout) < 0) {
            av_channel_layout_default(&m->swr_layout, frame->ch_layout.nb_channels);
        }
    } else {
        return AVERROR_INVALIDDATA;
    }
    AVChannelLayout stereo;
    av_channel_layout_default(&stereo, 2);
    int ret = swr_alloc_set_opts2(&m->swr,
                                  &stereo,
                                  AV_SAMPLE_FMT_FLT,
                                  rate,
                                  &m->swr_layout,
                                  (enum AVSampleFormat)frame->format,
                                  rate,
                                  0,
                                  NULL);
    av_channel_layout_uninit(&stereo);
    if (ret < 0) {
        return ret;
    }
    if (m->swr_layout.nb_channels == 1) {
        /* A mono stream is the same sample in both speakers, at the decoded level. */
        const double mono_to_stereo[2] = {1.0, 1.0};
        swr_set_matrix(m->swr, mono_to_stereo, 1);
    }
    ret = swr_init(m->swr);
    if (ret < 0) {
        swr_free(&m->swr);
        return ret;
    }
    m->swr_rate = rate;
    m->swr_fmt = (enum AVSampleFormat)frame->format;
    m->sample_rate = rate;
    m->swr_ready = 1;
    return 0;
}

static int convert_audio(PlayerMedia *m, AVFrame *frame, double pts) {
    int ret = ensure_swr(m, frame);
    if (ret < 0) {
        return ret;
    }
    int in_samples = frame->nb_samples;
    int out_cap = in_samples + 256;
    if (out_cap < 1024) {
        out_cap = 1024;
    }
    uint8_t **out_planes = NULL;
    int lines = 0;
    ret = av_samples_alloc_array_and_samples(&out_planes, &lines, m->out_channels, out_cap, AV_SAMPLE_FMT_FLT, 0);
    if (ret < 0) {
        return ret;
    }
    int produced = swr_convert(m->swr, out_planes, out_cap, (const uint8_t **)frame->extended_data, in_samples);
    if (produced < 0) {
        av_freep(&out_planes[0]);
        av_freep(&out_planes);
        return produced;
    }
    ret = fifo_append(m, (const float *)out_planes[0], produced, pts);
    av_freep(&out_planes[0]);
    av_freep(&out_planes);
    return ret;
}

static int flush_swr(PlayerMedia *m) {
    if (!m->swr || !m->swr_ready || m->sample_rate <= 0) {
        return 0;
    }
    int out_cap = 4096;
    uint8_t **out_planes = NULL;
    int lines = 0;
    int ret = av_samples_alloc_array_and_samples(&out_planes, &lines, m->out_channels, out_cap, AV_SAMPLE_FMT_FLT, 0);
    if (ret < 0) {
        return ret;
    }
    double pts = m->have_audio_cursor ? m->audio_cursor : m->audio_pts;
    for (;;) {
        int produced = swr_convert(m->swr, out_planes, out_cap, NULL, 0);
        if (produced == 0) {
            break;
        }
        if (produced < 0) {
            ret = produced;
            break;
        }
        ret = fifo_append(m, (const float *)out_planes[0], produced, pts);
        pts += (double)produced / (double)m->sample_rate;
        if (ret < 0) {
            break;
        }
    }
    av_freep(&out_planes[0]);
    av_freep(&out_planes);
    return ret < 0 ? ret : 0;
}

static int receive_video(PlayerMedia *m) {
    for (;;) {
        int ret = avcodec_receive_frame(m->video_ctx, m->video_frame);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) {
            return 0;
        }
        if (ret < 0) {
            return ret;
        }
        ret = enqueue_video(m, m->video_frame);
        av_frame_unref(m->video_frame);
        if (ret < 0) {
            return ret;
        }
    }
}

static int receive_audio(PlayerMedia *m) {
    AVStream *stream = m->fmt->streams[m->audio_index];
    for (;;) {
        int ret = avcodec_receive_frame(m->audio_ctx, m->audio_frame);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) {
            return 0;
        }
        if (ret < 0) {
            return ret;
        }
        double fallback = m->have_audio_cursor ? m->audio_cursor : m->start_time;
        double pts = frame_timestamp(stream, m->audio_frame, fallback);
        int rate = m->audio_frame->sample_rate > 0 ? m->audio_frame->sample_rate : m->sample_rate;
        ret = convert_audio(m, m->audio_frame, pts);
        if (ret >= 0 && rate > 0) {
            int produced = m->audio_frame->nb_samples;
            m->audio_cursor = pts + (double)produced / (double)rate;
            m->have_audio_cursor = 1;
        }
        av_frame_unref(m->audio_frame);
        if (ret < 0) {
            return ret;
        }
    }
}

static int send_and_receive(PlayerMedia *m, AVCodecContext *ctx, AVPacket *packet, int is_video) {
    for (;;) {
        int ret = avcodec_send_packet(ctx, packet);
        if (ret == AVERROR(EAGAIN)) {
            ret = is_video ? receive_video(m) : receive_audio(m);
            if (ret < 0) {
                return ret;
            }
            continue;
        }
        if (ret < 0 && ret != AVERROR_EOF && ret != AVERROR_INVALIDDATA) {
            return ret;
        }
        return is_video ? receive_video(m) : receive_audio(m);
    }
}

static double stream_end_time(const AVStream *stream) {
    if (!stream || stream->duration == AV_NOPTS_VALUE || stream->time_base.den == 0) {
        return -1;
    }
    double start = 0;
    if (stream->start_time != AV_NOPTS_VALUE) {
        start = stream->start_time * av_q2d(stream->time_base);
    }
    return start + stream->duration * av_q2d(stream->time_base);
}

/* A video packet past the audio stream's end means no more audio is coming. */
static void note_audio_runout(PlayerMedia *m) {
    if (m->audio_runout || m->audio_index < 0 || m->packet->stream_index == m->audio_index) {
        return;
    }
    double end = stream_end_time(m->fmt->streams[m->audio_index]);
    if (end < 0) {
        return;
    }
    AVStream *stream = m->fmt->streams[m->packet->stream_index];
    int64_t ts = m->packet->dts != AV_NOPTS_VALUE ? m->packet->dts : m->packet->pts;
    if (ts == AV_NOPTS_VALUE || stream->time_base.den == 0) {
        return;
    }
    double when = ts * av_q2d(stream->time_base);
    if (when > end + 0.05) {
        m->audio_runout = 1;
    }
}

static int pump_one(PlayerMedia *m) {
    if (!m->demux_eof) {
        int ret = av_read_frame(m->fmt, m->packet);
        if (ret == AVERROR_EOF) {
            m->demux_eof = 1;
            av_packet_unref(m->packet);
            return 0;
        }
        if (ret < 0) {
            av_packet_unref(m->packet);
            return ret;
        }
        note_audio_runout(m);
        if (m->packet->stream_index == m->video_index && m->video_ctx) {
            ret = send_and_receive(m, m->video_ctx, m->packet, 1);
        } else if (m->packet->stream_index == m->audio_index && m->audio_ctx) {
            ret = send_and_receive(m, m->audio_ctx, m->packet, 0);
        }
        av_packet_unref(m->packet);
        return ret < 0 ? ret : 0;
    }

    if (m->video_ctx && !m->video_flushed) {
        int ret = send_and_receive(m, m->video_ctx, NULL, 1);
        m->video_flushed = 1;
        m->video_done = 1;
        return ret < 0 ? ret : 0;
    }
    if (m->audio_ctx && !m->audio_flushed) {
        int ret = send_and_receive(m, m->audio_ctx, NULL, 0);
        if (ret >= 0) {
            ret = flush_swr(m);
        }
        m->audio_flushed = 1;
        m->audio_done = 1;
        return ret < 0 ? ret : 0;
    }
    m->video_done = 1;
    m->audio_done = 1;
    return 0;
}

static int emit_hardware_frame(PlayerEvent *event, const AVFrame *frame, double pts) {
    if (!frame || frame->format != AV_PIX_FMT_VIDEOTOOLBOX || !frame->data[3]) {
        return 0;
    }
    CVPixelBufferRef pix = (CVPixelBufferRef)frame->data[3];
    if (CFGetTypeID(pix) != CVPixelBufferGetTypeID()) {
        return 0;
    }
    CFRetain(pix);
    int w = frame->width > 0 ? frame->width : (int)CVPixelBufferGetWidth(pix);
    int h = frame->height > 0 ? frame->height : (int)CVPixelBufferGetHeight(pix);
    event->kind = PLAYER_EVENT_VIDEO;
    event->pts = pts;
    event->width = w;
    event->height = h;
    event->pixel_buffer = (void *)pix;
    return 1;
}

static int emit_video(PlayerMedia *m, PlayerEvent *event) {
    VideoSlot slot = m->video_q[0];
    memmove(&m->video_q[0], &m->video_q[1], (size_t)(m->video_count - 1) * sizeof(VideoSlot));
    m->video_count--;
    if (emit_hardware_frame(event, slot.frame, slot.pts - m->start_time)) {
        av_frame_free(&slot.frame);
        return 1;
    }
    uint8_t *bytes = NULL;
    int size = 0;
    int w = 0;
    int h = 0;
    int ret = convert_bgra(m, slot.frame, &bytes, &size, &w, &h);
    av_frame_free(&slot.frame);
    if (ret < 0) {
        set_av_error(m->fail, sizeof m->fail, "Could not prepare a picture", ret);
        return 0;
    }
    event->kind = PLAYER_EVENT_VIDEO;
    event->pts = slot.pts - m->start_time;
    event->width = w;
    event->height = h;
    event->bgra = bytes;
    event->bgra_size = size;
    return 1;
}

static int emit_audio(PlayerMedia *m, PlayerEvent *event) {
    int frames = m->audio_count;
    if (frames > AUDIO_CHUNK) {
        frames = AUDIO_CHUNK;
    }
    int samples = frames * m->out_channels;
    if (m->audio_out_cap < samples) {
        float *grown = realloc(m->audio_out, (size_t)samples * sizeof(float));
        if (!grown) {
            return AVERROR(ENOMEM);
        }
        m->audio_out = grown;
        m->audio_out_cap = samples;
    }
    memcpy(m->audio_out, m->audio_fifo, (size_t)samples * sizeof(float));
    double pts = m->audio_pts;
    int left = m->audio_count - frames;
    if (left > 0) {
        memmove(m->audio_fifo,
                m->audio_fifo + samples,
                (size_t)left * (size_t)m->out_channels * sizeof(float));
    }
    m->audio_count = left;
    m->audio_pts += (double)frames / (double)m->sample_rate;

    event->kind = PLAYER_EVENT_AUDIO;
    event->pts = pts - m->start_time;
    event->samples = m->audio_out;
    event->frames = frames;
    event->channels = m->out_channels;
    event->sample_rate = m->sample_rate;
    return 1;
}

static int emit_earliest(PlayerMedia *m, PlayerEvent *event) {
    while (m->video_count > 0 || m->audio_count > 0) {
        int have_video = m->video_count > 0;
        int have_audio = m->audio_count > 0;
        int video_first = have_video && (!have_audio || m->video_q[0].pts <= m->audio_pts);
        if (video_first) {
            int ret = emit_video(m, event);
            if (ret != 0) {
                return ret;
            }
            continue;
        }
        return emit_audio(m, event);
    }
    event->kind = PLAYER_EVENT_EOF;
    return 0;
}

static int fail_event(PlayerMedia *m, PlayerEvent *event, int ret, const char *fallback) {
    event->kind = PLAYER_EVENT_ERROR;
    if (ret < 0 && m->fail[0] == '\0') {
        set_av_error(event->message, sizeof event->message, fallback, ret);
    } else {
        copy_text(event->message, sizeof event->message, m->fail[0] ? m->fail : fallback);
    }
    return -1;
}

int player_next(PlayerMedia *m, PlayerEvent *event) {
    if (!m || !event) {
        return -1;
    }
    memset(event, 0, sizeof *event);
    for (int step = 0; step < 1000000; step++) {
        int have_video = m->video_count > 0;
        int have_audio = m->audio_count > 0;
        int want_video = m->video_index >= 0 && !m->video_done;
        int want_audio = m->audio_index >= 0 && !m->audio_done;
        int video_ready = have_video || !want_video;
        int audio_ready = have_audio || !want_audio;
        int audio_pressure = m->sample_rate > 0 && m->audio_count > m->sample_rate * AUDIO_READY_SECONDS;
        int video_pressure = m->video_count >= 12;
        if ((have_video || have_audio) &&
            ((video_ready && audio_ready) || audio_pressure || video_pressure)) {
            int ret = emit_earliest(m, event);
            if (ret > 0) {
                return ret;
            }
            if (ret < 0) {
                return fail_event(m, event, ret, "Decode failed");
            }
        }
        if (!want_video && !want_audio && !have_video && !have_audio) {
            event->kind = PLAYER_EVENT_EOF;
            return 0;
        }
        int ret = pump_one(m);
        if (ret < 0) {
            return fail_event(m, event, ret, "Decode failed");
        }
    }
    event->kind = PLAYER_EVENT_ERROR;
    copy_text(event->message, sizeof event->message, "Decoder stalled");
    return -1;
}

static void drop_newest_video(PlayerMedia *m) {
    if (m->video_count <= 0) {
        return;
    }
    int last = m->video_count - 1;
    av_frame_free(&m->video_q[last].frame);
    m->video_count--;
}

int player_next_hold(PlayerMedia *m, PlayerEvent *event) {
    if (!m || !event) {
        return -1;
    }
    memset(event, 0, sizeof *event);
    for (int step = 0; step < 1000000; step++) {
        int have_video = m->video_count > 0;
        int have_audio = m->audio_count > 0;
        if (have_audio && (!have_video || m->audio_pts <= m->video_q[0].pts)) {
            int ret = emit_audio(m, event);
            if (ret > 0) {
                return ret;
            }
            if (ret < 0) {
                return fail_event(m, event, ret, "Decode failed");
            }
            continue;
        }
        int audio_finished = m->audio_index < 0 || m->audio_done || (m->audio_runout && !have_audio);
        if (have_video && audio_finished) {
            return 2;
        }
        /* The caller will not take another picture. A full queue must not
           block the rest of the audio, and it must not keep every frame. */
        if (m->video_count >= VIDEO_HOLD_MAX && have_video && have_audio &&
            m->video_q[0].pts < m->audio_pts) {
            int ret = emit_video(m, event);
            if (ret > 0) {
                return ret;
            }
            if (ret < 0) {
                return fail_event(m, event, ret, "Decode failed");
            }
            continue;
        }
        if (m->video_count >= VIDEO_HOLD_MAX && !have_audio && !audio_finished) {
            drop_newest_video(m);
        }
        int want_video = m->video_index >= 0 && !m->video_done;
        int want_audio = m->audio_index >= 0 && !m->audio_done;
        if (!want_video && !want_audio && !have_video && !have_audio) {
            event->kind = PLAYER_EVENT_EOF;
            return 0;
        }
        int ret = pump_one(m);
        if (ret < 0) {
            return fail_event(m, event, ret, "Decode failed");
        }
    }
    event->kind = PLAYER_EVENT_ERROR;
    copy_text(event->message, sizeof event->message, "Decoder stalled");
    return -1;
}

int player_audio_expecting(const PlayerMedia *m) {
    if (!m || m->audio_index < 0 || !m->audio_ctx) {
        return 0;
    }
    if (m->audio_count > 0) {
        return 1;
    }
    if (m->audio_done || m->audio_runout) {
        return 0;
    }
    return 1;
}

int player_video_hardware(const PlayerMedia *m) {
    return m && m->video_hw ? 1 : 0;
}

int player_audio_stream(const PlayerMedia *m) {
    return m ? m->audio_index : -1;
}

static void copy_audio_track(PlayerAudioTrack *out, const AVStream *stream, int index) {
    memset(out, 0, sizeof *out);
    out->stream_index = index;
    const AVCodecParameters *par = stream->codecpar;
    out->channels = par->ch_layout.nb_channels;
    out->sample_rate = par->sample_rate;
    copy_text(out->codec, sizeof out->codec, avcodec_get_name(par->codec_id));
    meta_copy(out->language, sizeof out->language, stream->metadata, "language");
    if (out->language[0] == '\0') {
        meta_copy(out->language, sizeof out->language, stream->metadata, "lang");
    }
    meta_copy(out->title, sizeof out->title, stream->metadata, "title");
}

int player_copy_audio_tracks(const PlayerMedia *m, PlayerAudioTrack *out, int cap) {
    if (!m || !m->fmt || !out || cap <= 0) {
        return 0;
    }
    int count = 0;
    for (unsigned i = 0; i < m->fmt->nb_streams && count < cap; i++) {
        const AVStream *stream = m->fmt->streams[i];
        if (!stream->codecpar || stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
            continue;
        }
        copy_audio_track(&out[count], stream, (int)i);
        count++;
    }
    return count;
}

int player_select_audio(PlayerMedia *m, int stream_index, char *err, size_t err_len) {
    if (err && err_len) {
        err[0] = '\0';
    }
    if (!m || !m->fmt) {
        if (err && err_len) {
            snprintf(err, err_len, "Nothing is open");
        }
        return -1;
    }
    if (stream_index == m->audio_index && m->audio_ctx) {
        return 0;
    }
    if (stream_index < 0 || (unsigned)stream_index >= m->fmt->nb_streams) {
        if (err && err_len) {
            snprintf(err, err_len, "That audio track is not in the file");
        }
        return -1;
    }
    AVStream *stream = m->fmt->streams[stream_index];
    if (!stream->codecpar || stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
        if (err && err_len) {
            snprintf(err, err_len, "That stream is not audio");
        }
        return -1;
    }
    int previous = m->audio_index;
    clear_audio(m);
    avcodec_free_context(&m->audio_ctx);
    m->audio_index = stream_index;
    m->audio_done = 0;
    m->audio_flushed = 0;
    m->audio_runout = 0;
    m->sample_rate = stream->codecpar->sample_rate;
    if (open_decoder(&m->audio_ctx, stream, err, err_len) != 0) {
        m->audio_ctx = NULL;
        m->audio_index = previous;
        m->audio_done = 1;
        if (previous >= 0 && (unsigned)previous < m->fmt->nb_streams) {
            char ignored[64];
            if (open_decoder(&m->audio_ctx, m->fmt->streams[previous], ignored, sizeof ignored) == 0) {
                m->audio_done = 0;
                m->sample_rate = m->fmt->streams[previous]->codecpar->sample_rate;
            }
        }
        return -1;
    }
    return 0;
}

int player_seek(PlayerMedia *m, double seconds) {
    if (!m || !m->fmt) {
        return -1;
    }
    if (seconds < 0) {
        seconds = 0;
    }
    double target = m->start_time + seconds;
    int64_t ts = (int64_t)llround(target * (double)AV_TIME_BASE);
    clear_video_queue(m);
    clear_audio(m);
    if (m->video_ctx) {
        avcodec_flush_buffers(m->video_ctx);
    }
    if (m->audio_ctx) {
        avcodec_flush_buffers(m->audio_ctx);
    }
    int ret = avformat_seek_file(m->fmt, -1, INT64_MIN, ts, ts, AVSEEK_FLAG_BACKWARD);
    if (ret < 0) {
        ret = av_seek_frame(m->fmt, -1, ts, AVSEEK_FLAG_BACKWARD);
    }
    if (ret < 0) {
        return ret;
    }
    m->demux_eof = 0;
    m->video_flushed = m->video_ctx ? 0 : 1;
    m->audio_flushed = m->audio_ctx ? 0 : 1;
    m->video_done = m->video_ctx ? 0 : 1;
    m->audio_done = m->audio_ctx ? 0 : 1;
    m->audio_runout = 0;
    m->discard_until = target;
    m->fail[0] = '\0';
    return 0;
}

static int stream_is_text_subtitle(const AVStream *stream) {
    if (!stream || !stream->codecpar) {
        return 0;
    }
    if (stream->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) {
        return 0;
    }
    const AVCodecDescriptor *desc = avcodec_descriptor_get(stream->codecpar->codec_id);
    if (desc && (desc->props & AV_CODEC_PROP_BITMAP_SUB)) {
        return 0;
    }
    return 1;
}

static void cue_copy_field(char *dst, size_t cap, AVDictionary *meta, const char *key) {
    dst[0] = '\0';
    meta_copy(dst, cap, meta, key);
}

static char *subtitle_plain(const char *raw) {
    if (!raw || !raw[0]) {
        return NULL;
    }
    const char *body = raw;
    if (strncmp(raw, "Dialogue:", 9) == 0) {
        int commas = 0;
        for (const char *scan = raw; *scan; scan++) {
            if (*scan == ',' && ++commas == 9) {
                body = scan + 1;
                break;
            }
        }
    } else if (raw[0] >= '0' && raw[0] <= '9' && strstr(raw, ",,") != NULL) {
        /* libavcodec stores "readorder,layer,style,speaker,0,0,0,,body". */
        int commas = 0;
        for (const char *scan = raw; *scan; scan++) {
            if (*scan == ',' && ++commas == 8) {
                body = scan + 1;
                break;
            }
        }
    }
    size_t cap = strlen(body) + 1;
    char *out = malloc(cap);
    if (!out) {
        return NULL;
    }
    char *write = out;
    for (const char *p = body; *p; p++) {
        if (*p == '{') {
            const char *end = strchr(p + 1, '}');
            if (end) {
                p = end;
                continue;
            }
        }
        if (*p == '<') {
            const char *end = strchr(p + 1, '>');
            if (end) {
                p = end;
                continue;
            }
        }
        if (*p == '\\' && (p[1] == 'N' || p[1] == 'n')) {
            *write++ = '\n';
            p++;
            continue;
        }
        if (*p == '\\' && p[1] == 'h') {
            *write++ = ' ';
            p++;
            continue;
        }
        if (*p == '\r') {
            continue;
        }
        *write++ = *p;
    }
    *write = '\0';
    while (out[0] == ' ' || out[0] == '\n' || out[0] == '\t') {
        memmove(out, out + 1, strlen(out));
    }
    size_t len = strlen(out);
    while (len > 0 && (out[len - 1] == ' ' || out[len - 1] == '\n' || out[len - 1] == '\t')) {
        out[--len] = '\0';
    }
    if (!out[0]) {
        free(out);
        return NULL;
    }
    return out;
}

static char *subtitle_rect_text(const AVSubtitleRect *rect) {
    if (!rect) {
        return NULL;
    }
    if (rect->type == SUBTITLE_TEXT && rect->text) {
        return subtitle_plain(rect->text);
    }
    if (rect->ass) {
        char *plain = subtitle_plain(rect->ass);
        if (plain) {
            return plain;
        }
    }
    if (rect->text) {
        return subtitle_plain(rect->text);
    }
    return NULL;
}

static int cue_append(PlayerCueTrack *track, double start, double end, char *text) {
    if (!text) {
        return 0;
    }
    if (track->count > 0) {
        PlayerCue *prev = &track->cues[track->count - 1];
        if (prev->text && strcmp(prev->text, text) == 0 &&
            fabs(prev->start - start) < 0.02 && fabs(prev->end - end) < 0.02) {
            free(text);
            return 0;
        }
    }
    if (track->count == 0 || track->cues == NULL) {
        /* count is the length. Capacity lives one past the used entries by growing exactly. */
    }
    PlayerCue *grown = realloc(track->cues, (size_t)(track->count + 1) * sizeof(PlayerCue));
    if (!grown) {
        free(text);
        return -1;
    }
    track->cues = grown;
    track->cues[track->count].start = start;
    track->cues[track->count].end = end;
    track->cues[track->count].text = text;
    track->count += 1;
    return 0;
}

static int cue_take_subtitle(PlayerCueTrack *track, AVStream *stream, const AVPacket *packet, AVSubtitle *sub, double origin) {
    double base = 0;
    int have_base = 0;
    if (sub->pts != AV_NOPTS_VALUE) {
        base = (double)sub->pts / (double)AV_TIME_BASE;
        have_base = 1;
    } else if (packet && packet->pts != AV_NOPTS_VALUE && stream->time_base.den) {
        base = packet->pts * av_q2d(stream->time_base);
        have_base = 1;
    }
    if (!have_base) {
        return 0;
    }
    double start = base + (double)sub->start_display_time / 1000.0;
    double end = base + (double)sub->end_display_time / 1000.0;
    if (end <= start && packet && packet->duration > 0 && stream->time_base.den) {
        end = base + packet->duration * av_q2d(stream->time_base);
    }
    if (end <= start) {
        end = start + 4.0;
    }
    start -= origin;
    end -= origin;
    if (end <= 0) {
        return 0;
    }
    if (start < 0) {
        start = 0;
    }
    char *joined = NULL;
    size_t used = 0;
    for (unsigned i = 0; i < sub->num_rects; i++) {
        char *piece = subtitle_rect_text(sub->rects[i]);
        if (!piece) {
            continue;
        }
        size_t piece_len = strlen(piece);
        size_t extra = piece_len + (joined ? 1 : 0);
        char *grown = realloc(joined, used + extra + 1);
        if (!grown) {
            free(piece);
            free(joined);
            return -1;
        }
        joined = grown;
        if (used > 0) {
            joined[used++] = '\n';
        }
        memcpy(joined + used, piece, piece_len);
        used += piece_len;
        joined[used] = '\0';
        free(piece);
    }
    return cue_append(track, start, end, joined);
}

static int cue_decode_packet(PlayerCueTrack *track, AVCodecContext *ctx, AVStream *stream, AVPacket *packet, double origin) {
    int guard = 0;
    while (guard++ < 8) {
        AVSubtitle sub;
        memset(&sub, 0, sizeof sub);
        int got = 0;
        int ret = avcodec_decode_subtitle2(ctx, &sub, &got, packet);
        if (ret < 0) {
            avsubtitle_free(&sub);
            return 0;
        }
        if (!got) {
            avsubtitle_free(&sub);
            return 0;
        }
        int appended = cue_take_subtitle(track, stream, packet, &sub, origin);
        avsubtitle_free(&sub);
        if (appended < 0) {
            return -1;
        }
        /* One packet produces one subtitle. A positive return means bytes consumed. */
        return 0;
    }
    return 0;
}

void player_free_subtitles(PlayerCueTrack *tracks, int count) {
    if (!tracks || count <= 0) {
        free(tracks);
        return;
    }
    for (int i = 0; i < count; i++) {
        for (int c = 0; c < tracks[i].count; c++) {
            free(tracks[i].cues[c].text);
        }
        free(tracks[i].cues);
    }
    free(tracks);
}

int player_load_subtitles(const char *path, PlayerCueTrack **tracks, int *count, char *err, size_t err_len) {
    if (tracks) {
        *tracks = NULL;
    }
    if (count) {
        *count = 0;
    }
    if (err && err_len) {
        err[0] = '\0';
    }
    if (!path || !tracks || !count) {
        return -1;
    }
    av_log_set_level(AV_LOG_ERROR);

    AVFormatContext *fmt = NULL;
    AVPacket *packet = NULL;
    PlayerCueTrack *list = NULL;
    int list_count = 0;
    AVCodecContext **decoders = NULL;
    int *indexes = NULL;
    int status = -1;

    int ret = avformat_open_input(&fmt, path, NULL, NULL);
    if (ret < 0) {
        set_av_error(err, err_len, "Could not open", ret);
        goto cleanup;
    }
    fmt->flags |= AVFMT_FLAG_GENPTS;
    ret = avformat_find_stream_info(fmt, NULL);
    if (ret < 0) {
        set_av_error(err, err_len, "Could not read streams", ret);
        goto cleanup;
    }

    int text_streams = 0;
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        if (stream_is_text_subtitle(fmt->streams[i])) {
            text_streams += 1;
        }
    }
    if (text_streams == 0) {
        status = 0;
        goto cleanup;
    }

    list = calloc((size_t)text_streams, sizeof(PlayerCueTrack));
    decoders = calloc((size_t)text_streams, sizeof(AVCodecContext *));
    indexes = calloc((size_t)text_streams, sizeof(int));
    packet = av_packet_alloc();
    if (!list || !decoders || !indexes || !packet) {
        if (err && err_len) {
            snprintf(err, err_len, "Out of memory");
        }
        goto cleanup;
    }

    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVStream *stream = fmt->streams[i];
        if (!stream_is_text_subtitle(stream)) {
            continue;
        }
        AVCodecContext *ctx = NULL;
        if (open_decoder(&ctx, stream, err, err_len) != 0) {
            continue;
        }
        ctx->pkt_timebase = stream->time_base;
        int slot = list_count++;
        decoders[slot] = ctx;
        indexes[slot] = (int)i;
        cue_copy_field(list[slot].language, sizeof list[slot].language, stream->metadata, "language");
        cue_copy_field(list[slot].title, sizeof list[slot].title, stream->metadata, "title");
        copy_text(list[slot].codec, sizeof list[slot].codec, avcodec_get_name(stream->codecpar->codec_id));
    }
    if (list_count == 0) {
        if (err && err_len) {
            err[0] = '\0';
        }
        status = 0;
        goto cleanup;
    }

    double origin = 0;
    if (fmt->start_time != AV_NOPTS_VALUE) {
        origin = (double)fmt->start_time / (double)AV_TIME_BASE;
    }

    while ((ret = av_read_frame(fmt, packet)) >= 0) {
        for (int slot = 0; slot < list_count; slot++) {
            if (packet->stream_index != indexes[slot]) {
                continue;
            }
            if (cue_decode_packet(&list[slot], decoders[slot], fmt->streams[indexes[slot]], packet, origin) < 0) {
                if (err && err_len) {
                    snprintf(err, err_len, "Out of memory");
                }
                av_packet_unref(packet);
                goto cleanup;
            }
        }
        av_packet_unref(packet);
    }

    AVPacket *flush = av_packet_alloc();
    if (flush) {
        for (int slot = 0; slot < list_count; slot++) {
            cue_decode_packet(&list[slot], decoders[slot], fmt->streams[indexes[slot]], flush, origin);
        }
        av_packet_free(&flush);
    }

    *tracks = list;
    *count = list_count;
    list = NULL;
    if (err && err_len) {
        err[0] = '\0';
    }
    status = 0;

cleanup:
    if (decoders) {
        for (int slot = 0; slot < list_count; slot++) {
            avcodec_free_context(&decoders[slot]);
        }
    }
    free(decoders);
    free(indexes);
    av_packet_free(&packet);
    if (fmt) {
        avformat_close_input(&fmt);
    }
    if (list) {
        player_free_subtitles(list, list_count);
    }
    return status;
}
