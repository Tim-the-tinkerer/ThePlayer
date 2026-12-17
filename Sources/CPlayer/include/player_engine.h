#ifndef THE_PLAYER_ENGINE_H
#define THE_PLAYER_ENGINE_H

#include <stddef.h>
#include <stdint.h>

/*
 * Decode-only media reader.
 *
 * Packets are demuxed and decoded. Audio comes out as interleaved stereo
 * float at the file's sample rate. A hardware picture is the decoder's own
 * pixel buffer. Software pictures are packed BGRA at the frame's own width
 * and height. Nothing is encoded, and nothing is written back to a file.
 *
 * H.264, HEVC, and the other codecs VideoToolbox can decode are tried on
 * that hardware first. If it refuses the stream, the software decoder is
 * used instead.
 */

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PlayerMedia PlayerMedia;

typedef enum PlayerEventKind {
    PLAYER_EVENT_EOF = 0,
    PLAYER_EVENT_VIDEO = 1,
    PLAYER_EVENT_AUDIO = 2,
    PLAYER_EVENT_ERROR = -1
} PlayerEventKind;

typedef struct PlayerProbe {
    int has_video;
    int has_audio;
    int width;
    int height;
    int sample_rate;
    int source_channels;
    double duration;
    double fps;
    double rotation;
    double pixel_aspect;
    char container[128];
    char video_codec[80];
    char audio_codec[80];
    /* Bits per second. Zero when the file does not say. */
    int64_t video_bit_rate;
    int64_t audio_bit_rate;
    int64_t format_bit_rate;
    char title[256];
    char artist[256];
    int cover_width;
    int cover_height;
    /* Text subtitle streams in the container. Picture subtitles are not included. */
    int text_subtitles;
    /* 1 when the open video decoder is VideoToolbox. Software is 0. */
    int video_hardware;
    /* Stream index of the audio decoder, or -1 when the file has no audio. */
    int audio_stream;
} PlayerProbe;

#define PLAYER_AUDIO_TRACK_CAP 32

typedef struct PlayerAudioTrack {
    int stream_index;
    int channels;
    int sample_rate;
    char language[16];
    char codec[40];
    char title[128];
} PlayerAudioTrack;

typedef struct PlayerEvent {
    PlayerEventKind kind;
    double pts;
    int width;
    int height;
    const uint8_t *bgra;
    int bgra_size;
    /* Retained CVPixelBufferRef when the picture was hardware decoded.
       The caller releases it. Null when bgra is set. */
    void *pixel_buffer;
    const float *samples;
    int frames;
    int channels;
    int sample_rate;
    char message[256];
} PlayerEvent;

const char *player_ffmpeg_version(void);

PlayerMedia *player_open(const char *path, char *err, size_t err_len);
void player_close(PlayerMedia *media);
int player_probe(PlayerMedia *media, PlayerProbe *out);

/* Audio streams in file order. Returns how many were copied, at most cap. */
int player_copy_audio_tracks(const PlayerMedia *media, PlayerAudioTrack *out, int cap);

/* Switch the audio decoder to this stream. The caller seeks afterwards. */
int player_select_audio(PlayerMedia *media, int stream_index, char *err, size_t err_len);
int player_audio_stream(const PlayerMedia *media);

/*
 * 1 when more audio packets may still arrive. 0 when the file has no audio,
 * or the audio stream has finished and its decoded samples have been taken.
 */
int player_audio_expecting(const PlayerMedia *media);
int player_video_hardware(const PlayerMedia *media);

/* Packed BGRA cover, valid until player_close. Returns 0 when there is none. */
int player_cover(PlayerMedia *media, const uint8_t **bgra, int *width, int *height);

/* seconds is relative to the start of the file. */
int player_seek(PlayerMedia *media, double seconds);

/*
 * One decoded event. Pointers in the event are valid until the next
 * player_next, player_seek, or player_close on this media.
 * Returns 0 for EOF, 1 for a picture or samples, -1 for an error.
 */
int player_next(PlayerMedia *media, PlayerEvent *event);

/*
 * Like player_next, but a picture is left queued when the caller already
 * has enough of them. Returns 2 when the only thing ready is a picture.
 * Audio that is due is still returned. 0 is EOF and -1 is an error.
 */
int player_next_hold(PlayerMedia *media, PlayerEvent *event);

/*
 * One cue of subtitle text. Times are seconds from the start of the file,
 * the same clock as picture and sample events. text is UTF-8.
 */
typedef struct PlayerCue {
    double start;
    double end;
    char *text;
} PlayerCue;

typedef struct PlayerCueTrack {
    char language[32];
    char codec[40];
    char title[128];
    PlayerCue *cues;
    int count;
} PlayerCueTrack;

/*
 * Read every text subtitle stream. Picture subtitles are skipped.
 * A file with no text subtitles returns 0 and a count of 0.
 * The caller frees a successful result with player_free_subtitles.
 */
int player_load_subtitles(const char *path, PlayerCueTrack **tracks, int *count, char *err, size_t err_len);
void player_free_subtitles(PlayerCueTrack *tracks, int count);

#ifdef __cplusplus
}
#endif

#endif
