// Приводит любой фильм к MP4, который понимает AVFoundation. Работает на FFmpeg (LGPL).
#ifndef MEDIAPREP_H
#define MEDIAPREP_H
#include <stdint.h>

enum {
    MP_OK = 0,
    MP_CANCELLED = 1,
    MP_FAILED = 2,
    MP_NO_SPACE = 3,
    /// Видео нельзя просто переложить, нужно перекодировать.
    MP_NEEDS_TRANSCODE = 4,
};

typedef struct {
    char container[64];
    char video[64];
    /// Описание сделанного для журнала.
    char summary[1024];
    char error[512];
    int width, height;
    int video_transcoded;
    int audio_tracks, subtitle_tracks;
    /// Субтитры-картинки (PGS, VobSub), их в MP4 не перенести.
    int skipped_subtitles;
    /// Профиль Dolby Vision или 0.
    int dolby_vision;
    int64_t video_frames;
} mp_info;

/// Вызывается с рабочего потока; вернуть не 0 — отменить.
typedef int (*mp_progress)(void *context, double fraction);

/// Есть видеодорожка с данными, кроме обложки.
int mp_has_video(const char *input);

/// Сколько в файле звуковых дорожек, которые можно прочитать.
int mp_audio_tracks(const char *input);

/// quality — множитель битрейта для перекодирования, 1 — обычное высокое.
int mp_prepare(const char *input, const char *output, int force_transcode, double quality, mp_progress progress, void *context, mp_info *info);
#endif
