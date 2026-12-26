// Перекладывает фильм из любого контейнера в MP4. Видео, которое iPhone умеет декодировать, копируется без изменений,
// остальное перекодируется в HEVC. Звук копируется или переводится в AAC, текстовые субтитры — в mov_text.
#include "mediaprep.h"

#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/display.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/mathematics.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

typedef enum { SKIP, COPY, VIDEO, AUDIO, SUBTITLE } Mode;

typedef struct {
    Mode mode;
    AVStream *in, *out;
    AVCodecContext *dec, *enc;
    AVFilterGraph *graph;
    AVFilterContext *source, *sink;
    // С какими параметрами собран граф фильтров.
    int format, width, height, rate;
    AVChannelLayout layout;
    AVRational aspect;
    int64_t shown, last_dts, next_pts, written, next_dts_us;
    int started;
    AVPacket *held[32];     // копируемые кадры, у которых ещё неизвестно время декодирования
    int held_count;
} Track;

typedef struct {
    AVFormatContext *in, *out;
    Track *tracks;
    int count, video;
    int64_t offset_us;      // вычитается из всех меток
    AVPacket *packet, *encoded;
    AVFrame *frame, *filtered;
    mp_info *info;
    double quality;
} Job;

static int fail(Job *j, int code, const char *what) {
    char text[AV_ERROR_MAX_STRING_SIZE] = "";
    av_strerror(code, text, sizeof text);
    if (!j->info->error[0]) snprintf(j->info->error, sizeof j->info->error, "%s: %s", what, text);
    return code < 0 ? code : AVERROR_EXTERNAL;
}

static void note(mp_info *info, const char *format, ...) {
    size_t used = strlen(info->summary);
    va_list args;
    va_start(args, format);
    if (used && used + 2 < sizeof info->summary) { strcat(info->summary, ", "); used += 2; }
    vsnprintf(info->summary + used, sizeof info->summary - used, format, args);
    va_end(args);
}

static int depth_of(int format) {
    const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(format);
    return d ? d->comp[0].depth : 8;
}

/// Можно ли отдать видео iPhone как есть.
static int video_copies(const AVStream *s, const char *container) {
    const AVCodecParameters *p = s->codecpar;
    const AVPixFmtDescriptor *d = av_pix_fmt_desc_get(p->format);
    if (!d || d->log2_chroma_w != 1 || d->log2_chroma_h != 1 || !p->width) return 0;
    int depth = d->comp[0].depth;
    // В AVI нет времени показа кадров, честно его восстановит только декодер.
    if (strstr(container, "avi")) return 0;
    if (p->field_order > AV_FIELD_PROGRESSIVE) return 0;
    switch (p->codec_id) {
    case AV_CODEC_ID_H264: return depth == 8 && p->extradata_size > 0;
    case AV_CODEC_ID_HEVC: return depth <= 10 && p->extradata_size > 0;
    case AV_CODEC_ID_AV1: case AV_CODEC_ID_VP9: return depth <= 10;
    default: return 0;
    }
}

static int audio_copies(const AVCodecParameters *p) {
    switch (p->codec_id) {
    case AV_CODEC_ID_AAC: return p->ch_layout.nb_channels > 0 && p->sample_rate > 0;
    case AV_CODEC_ID_AC3: case AV_CODEC_ID_EAC3: return p->sample_rate > 0;
    case AV_CODEC_ID_ALAC: return p->extradata_size > 0;
    default: return 0;
    }
}

static int open_decoder(Job *j, Track *t) {
    const AVCodec *codec = avcodec_find_decoder(t->in->codecpar->codec_id);
    if (!codec) return AVERROR_DECODER_NOT_FOUND;
    if (!(t->dec = avcodec_alloc_context3(codec))) return AVERROR(ENOMEM);
    int e = avcodec_parameters_to_context(t->dec, t->in->codecpar);
    if (e < 0) return e;
    t->dec->pkt_timebase = t->in->time_base;
    t->dec->framerate = av_guess_frame_rate(j->in, t->in, NULL);
    if (t->dec->framerate.num <= 0 || t->dec->framerate.den <= 0) t->dec->framerate = (AVRational){25, 1};
    t->dec->thread_count = t->mode == VIDEO ? 0 : 1;
    return avcodec_open2(t->dec, codec, NULL);
}

// MARK: - Фильтры

static int build_graph(Track *t, const AVFrame *f) {
    avfilter_graph_free(&t->graph);
    t->graph = avfilter_graph_alloc();
    AVFilterInOut *inputs = avfilter_inout_alloc(), *outputs = avfilter_inout_alloc();
    AVBufferSrcParameters *p = av_buffersrc_parameters_alloc();
    char text[512], layout[64];
    int video = t->mode == VIDEO, e = AVERROR(ENOMEM);
    if (!t->graph || !inputs || !outputs || !p) goto end;

    t->source = avfilter_graph_alloc_filter(t->graph, avfilter_get_by_name(video ? "buffer" : "abuffer"), "in");
    t->sink = avfilter_graph_alloc_filter(t->graph, avfilter_get_by_name(video ? "buffersink" : "abuffersink"), "out");
    if (!t->source || !t->sink) goto end;
    p->format = f->format;
    p->time_base = t->in->time_base;
    if (video) {
        p->width = f->width; p->height = f->height;
        p->sample_aspect_ratio = f->sample_aspect_ratio;
        p->frame_rate = t->dec->framerate;
        p->color_space = f->colorspace; p->color_range = f->color_range;
        // Чересстрочные кадры собираем в целые: движку интерполяции «гребёнка» противопоказана.
        snprintf(text, sizeof text, "bwdif=mode=send_frame:deint=interlaced,scale=%d:%d:flags=bicubic,setsar=1,format=%s",
                 t->enc->width, t->enc->height, av_get_pix_fmt_name(t->enc->pix_fmt));
    } else {
        p->sample_rate = f->sample_rate;
        if ((e = av_channel_layout_copy(&p->ch_layout, &f->ch_layout)) < 0) goto end;
        av_channel_layout_describe(&t->enc->ch_layout, layout, sizeof layout);
        // async=1 заполняет дыры в звуке тишиной, first_pts=0 — опоздавшее начало.
        snprintf(text, sizeof text, "aresample=%d:async=1:min_hard_comp=0.1%s,aformat=sample_fmts=fltp:sample_rates=%d:channel_layouts=%s",
                 t->enc->sample_rate, t->started ? "" : ":first_pts=0", t->enc->sample_rate, layout);
    }
    if ((e = av_buffersrc_parameters_set(t->source, p)) < 0) goto end;
    if ((e = avfilter_init_str(t->source, NULL)) < 0 || (e = avfilter_init_str(t->sink, NULL)) < 0) goto end;
    outputs->name = av_strdup("in"); outputs->filter_ctx = t->source; outputs->pad_idx = 0; outputs->next = NULL;
    inputs->name = av_strdup("out"); inputs->filter_ctx = t->sink; inputs->pad_idx = 0; inputs->next = NULL;
    if ((e = avfilter_graph_parse_ptr(t->graph, text, &inputs, &outputs, NULL)) < 0) goto end;
    if ((e = avfilter_graph_config(t->graph, NULL)) < 0) goto end;
    if (!video) av_buffersink_set_frame_size(t->sink, t->enc->frame_size);
    t->format = f->format; t->width = f->width; t->height = f->height; t->rate = f->sample_rate;
    t->aspect = f->sample_aspect_ratio;
    e = av_channel_layout_copy(&t->layout, &f->ch_layout);
end:
    if (p) av_channel_layout_uninit(&p->ch_layout);
    av_free(p);
    avfilter_inout_free(&inputs);
    avfilter_inout_free(&outputs);
    return e;
}

static int graph_fits(const Track *t, const AVFrame *f) {
    if (!t->graph || t->format != f->format) return 0;
    if (t->mode == VIDEO) return t->width == f->width && t->height == f->height;
    return t->rate == f->sample_rate && !av_channel_layout_compare(&t->layout, &f->ch_layout);
}

// MARK: - Запись

static int write_packet(Job *j, Track *t, AVPacket *p, AVRational base) {
    av_packet_rescale_ts(p, base, t->out->time_base);
    if (p->dts == AV_NOPTS_VALUE) p->dts = p->pts;
    if (p->pts == AV_NOPTS_VALUE) p->pts = p->dts;
    if (p->dts == AV_NOPTS_VALUE) return 0;
    // MP4 требует строго растущих меток.
    if (t->last_dts != AV_NOPTS_VALUE && p->dts <= t->last_dts) p->dts = t->last_dts + 1;
    if (p->pts < p->dts) p->pts = p->dts;
    t->last_dts = p->dts;
    t->written++;
    p->stream_index = t->out->index;
    p->pos = -1;
    int e = av_write_frame(j->out, p);
    av_packet_unref(p);
    return e < 0 ? fail(j, e, "Не удалось записать MP4") : 0;
}

static int release_held(Job *j, Track *t, int64_t dts) {
    int e = 0;
    AVRational rate = av_guess_frame_rate(j->in, t->in, NULL);
    if (rate.num <= 0 || rate.den <= 0) rate = (AVRational){25, 1};
    int64_t step = FFMAX(1, av_rescale_q(1, av_inv_q(rate), t->in->time_base));
    for (int i = 0; i < t->held_count; i++) {
        AVPacket *h = t->held[i];
        // Неизвестные метки идут прямо перед первой известной.
        h->dts = dts == AV_NOPTS_VALUE ? h->pts : dts - (t->held_count - i) * step;
        if (e >= 0) e = write_packet(j, t, h, t->in->time_base);
        av_packet_free(&t->held[i]);
    }
    t->held_count = 0;
    return e;
}

/// В MKV у первых кадров с B-кадрами нет времени декодирования. Придерживаем их, пока оно не станет известно.
static int copy_video(Job *j, Track *t, AVPacket *p) {
    if (p->dts == AV_NOPTS_VALUE && t->last_dts == AV_NOPTS_VALUE && t->held_count < 32) {
        if (!(t->held[t->held_count] = av_packet_clone(p))) return AVERROR(ENOMEM);
        t->held_count++;
        return 0;
    }
    int e = t->held_count ? release_held(j, t, p->dts) : 0;
    return e < 0 ? e : write_packet(j, t, p, t->in->time_base);
}

static int encode(Job *j, Track *t, AVFrame *f) {
    int e = avcodec_send_frame(t->enc, f);
    if (e < 0 && e != AVERROR_EOF) return fail(j, e, t->mode == VIDEO ? "Кодировщик видео" : "Кодировщик звука");
    while ((e = avcodec_receive_packet(t->enc, j->encoded)) >= 0)
        if ((e = write_packet(j, t, j->encoded, t->enc->time_base)) < 0) return e;
    return e == AVERROR(EAGAIN) || e == AVERROR_EOF ? 0 : fail(j, e, "Кодировщик");
}

static int drain_filter(Job *j, Track *t) {
    int e;
    while ((e = av_buffersink_get_frame(t->sink, j->filtered)) >= 0) {
        AVFrame *f = j->filtered;
        if (f->pts != AV_NOPTS_VALUE) f->pts = av_rescale_q(f->pts, av_buffersink_get_time_base(t->sink), t->enc->time_base);
        if (t->started && (f->pts == AV_NOPTS_VALUE || f->pts < t->next_pts)) {
            // Два кадра с одной меткой: второй показать некогда.
            if (t->mode == VIDEO) { av_frame_unref(f); continue; }
            f->pts = t->next_pts;
        }
        t->started = 1;
        t->next_pts = f->pts + (t->mode == VIDEO ? 1 : f->nb_samples);
        f->pict_type = AV_PICTURE_TYPE_NONE;
        e = encode(j, t, f);
        av_frame_unref(f);
        if (e < 0) return e;
    }
    return e == AVERROR(EAGAIN) || e == AVERROR_EOF ? 0 : fail(j, e, "Обработка кадра");
}

static int filter_frame(Job *j, Track *t, AVFrame *f) {
    int e;
    if (!graph_fits(t, f)) {
        if (t->graph) {     // формат сменился посреди файла: дописываем хвост старого
            if (av_buffersrc_add_frame(t->source, NULL) >= 0 && (e = drain_filter(j, t)) < 0) return e;
        }
        if ((e = build_graph(t, f)) < 0) return fail(j, e, "Не удалось подготовить формат");
    }
    if ((e = av_buffersrc_add_frame(t->source, f)) < 0) return fail(j, e, "Обработка кадра");
    return drain_filter(j, t);
}

static int decode(Job *j, Track *t, AVPacket *p) {
    int e = avcodec_send_packet(t->dec, p);
    if (e == AVERROR(ENOMEM)) return fail(j, e, "Не хватило памяти");
    // Битый кусок пропускаем: декодер продолжит со следующего целого кадра.
    while ((e = avcodec_receive_frame(t->dec, j->frame)) >= 0) {
        AVFrame *f = j->frame;
        f->pts = f->best_effort_timestamp;
        if (t->mode == VIDEO) {
            int64_t step = FFMAX(1, av_rescale_q(1, av_inv_q(t->dec->framerate), t->in->time_base));
            // AVI хранит только порядок декодирования: показанный кадр отстаёт на задержку B-кадров.
            if (strstr(j->in->iformat->name, "avi"))
                f->pts = f->pkt_dts == AV_NOPTS_VALUE ? AV_NOPTS_VALUE : f->pkt_dts - t->dec->has_b_frames * step;
            if (f->pts == AV_NOPTS_VALUE) f->pts = t->shown == AV_NOPTS_VALUE ? 0 : t->shown + step;
            t->shown = f->pts;
        }
        if (t->mode == AUDIO && f->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC)
            av_channel_layout_default(&f->ch_layout, f->ch_layout.nb_channels);
        e = filter_frame(j, t, f);
        av_frame_unref(f);
        if (e < 0) return e;
    }
    return 0;
}

static int subtitle(Job *j, Track *t, AVPacket *p) {
    AVSubtitle sub = {0};
    int got = 0;
    if (avcodec_decode_subtitle2(t->dec, &sub, &got, p) < 0 || !got) return 0;
    int e = 0;
    if (sub.num_rects > 0 && p->pts != AV_NOPTS_VALUE) {
        static const int size = 64 * 1024;
        sub.pts = av_rescale_q(p->pts, t->in->time_base, AV_TIME_BASE_Q);
        int64_t length = p->duration > 0 ? av_rescale_q(p->duration, t->in->time_base, (AVRational){1, 1000})
            : sub.end_display_time && sub.end_display_time != UINT32_MAX ? sub.end_display_time : 3000;
        sub.start_display_time = 0;
        sub.end_display_time = (uint32_t)length;
        AVPacket *o = j->encoded;
        if ((e = av_new_packet(o, size)) < 0) { avsubtitle_free(&sub); return fail(j, e, "Субтитры"); }
        int n = avcodec_encode_subtitle(t->enc, o->data, size, &sub);
        if (n > 0 && sub.pts >= 0) {
            av_shrink_packet(o, n);
            o->pts = o->dts = sub.pts / 1000;
            o->duration = length;
            o->flags |= AV_PKT_FLAG_KEY;
            e = write_packet(j, t, o, (AVRational){1, 1000});
        }
        av_packet_unref(o);
    }
    avsubtitle_free(&sub);
    return e;
}

// MARK: - Дорожки

static int setup_copy(Track *t, const char *container) {
    int e = avcodec_parameters_copy(t->out->codecpar, t->in->codecpar);
    if (e < 0) return e;
    t->out->codecpar->codec_tag = t->in->codecpar->codec_id == AV_CODEC_ID_HEVC ? MKTAG('h', 'v', 'c', '1') : 0;
    if ((t->in->codecpar->codec_id == AV_CODEC_ID_AC3 || t->in->codecpar->codec_id == AV_CODEC_ID_EAC3) && !t->in->codecpar->frame_size)
        t->out->codecpar->frame_size = 1536;
    t->out->time_base = t->in->time_base;
    t->out->avg_frame_rate = t->in->avg_frame_rate;
    t->out->sample_aspect_ratio = t->in->sample_aspect_ratio.num ? t->in->sample_aspect_ratio : t->in->codecpar->sample_aspect_ratio;
    return 0;
}

static int setup_video(Job *j, Track *t) {
    const AVCodec *codec = avcodec_find_encoder_by_name("hevc_videotoolbox");
    int hardware = codec != NULL;
    if (!codec) codec = avcodec_find_encoder(AV_CODEC_ID_MPEG4);    // только для проверки на Linux
    if (!codec) return fail(j, AVERROR_ENCODER_NOT_FOUND, "Кодировщик видео");
    int e = open_decoder(j, t);
    if (e < 0) {
        snprintf(j->info->error, sizeof j->info->error, "Видео %s в этом файле прочитать нечем.", avcodec_get_name(t->in->codecpar->codec_id));
        return e;
    }
    AVCodecParameters *p = t->in->codecpar;
    AVCodecContext *c = t->enc = avcodec_alloc_context3(codec);
    if (!c) return AVERROR(ENOMEM);
    // Старые фильмы хранят неквадратные пиксели; растягиваем сразу.
    AVRational aspect = av_guess_sample_aspect_ratio(j->in, t->in, NULL);
    double stretch = aspect.num > 0 && aspect.den > 0 ? av_q2d(aspect) : 1;
    if (stretch < 0.25 || stretch > 4) stretch = 1;
    c->width = FFMAX(2, (int)(p->width * FFMAX(stretch, 1) / 2 + 0.5) * 2);
    c->height = FFMAX(2, (int)(p->height / FFMIN(stretch, 1) / 2 + 0.5) * 2);
    c->sample_aspect_ratio = (AVRational){1, 1};

    AVRational rate = av_guess_frame_rate(j->in, t->in, NULL);
    double fps = rate.num > 0 && rate.den > 0 ? av_q2d(rate) : 25;
    if (fps < 1 || fps > 240) fps = 25;
    c->framerate = av_d2q(fps, 1000000);
    // Вдвое мельче исходной шкалы, чтобы метки остались точными.
    int64_t scale = 2LL * t->in->time_base.den;
    c->time_base = (AVRational){1, scale <= (hardware ? 240000 : 65535) ? (int)scale : hardware ? 90000 : 60000};
    int ten = hardware && depth_of(p->format) > 8;
    c->pix_fmt = !hardware ? AV_PIX_FMT_YUV420P : ten ? AV_PIX_FMT_P010 : AV_PIX_FMT_NV12;
    c->bit_rate = FFMAX((int64_t)(c->width * (double)c->height * FFMIN(fps, 60) * 0.25 * j->quality), 4000000);
    c->gop_size = (int)(fps * 2 + 0.5);
    c->max_b_frames = 0;
    c->color_primaries = p->color_primaries;
    c->color_trc = p->color_trc;
    c->colorspace = p->color_space == AVCOL_SPC_RGB ? AVCOL_SPC_BT709 : p->color_space;
    c->color_range = AVCOL_RANGE_MPEG;
    c->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if (hardware) {
        c->codec_tag = MKTAG('h', 'v', 'c', '1');
        av_opt_set_int(c->priv_data, "allow_sw", 1, 0);
        av_opt_set(c->priv_data, "profile", ten ? "main10" : "main", 0);
    }
    if ((e = avcodec_open2(c, codec, NULL)) < 0) return fail(j, e, "Кодировщик видео не запустился");
    if ((e = avcodec_parameters_from_context(t->out->codecpar, c)) < 0) return e;
    const AVPacketSideData *turn = av_packet_side_data_get(p->coded_side_data, p->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
    if (turn) {
        AVPacketSideData *copy = av_packet_side_data_new(&t->out->codecpar->coded_side_data, &t->out->codecpar->nb_coded_side_data,
                                                         AV_PKT_DATA_DISPLAYMATRIX, turn->size, 0);
        if (copy) memcpy(copy->data, turn->data, turn->size);
    }
    t->out->time_base = c->time_base;
    t->out->avg_frame_rate = c->framerate;
    t->out->sample_aspect_ratio = c->sample_aspect_ratio;
    return 0;
}

static int setup_audio(Job *j, Track *t) {
    const AVCodec *codec = avcodec_find_encoder(AV_CODEC_ID_AAC);
    int e = open_decoder(j, t);
    if (e < 0) return e;
    AVCodecContext *c = t->enc = avcodec_alloc_context3(codec);
    if (!c) return AVERROR(ENOMEM);
    int channels = t->in->codecpar->ch_layout.nb_channels, rate = t->in->codecpar->sample_rate;
    if (channels <= 0 || rate <= 0) return AVERROR_INVALIDDATA;
    c->sample_rate = rate == 44100 || rate == 32000 ? rate : 48000;
    av_channel_layout_from_mask(&c->ch_layout, channels == 1 ? AV_CH_LAYOUT_MONO : channels == 2 ? AV_CH_LAYOUT_STEREO : AV_CH_LAYOUT_5POINT1_BACK);
    c->sample_fmt = AV_SAMPLE_FMT_FLTP;
    c->bit_rate = c->ch_layout.nb_channels == 1 ? 128000 : c->ch_layout.nb_channels == 2 ? 256000 : 448000;
    c->time_base = (AVRational){1, c->sample_rate};
    c->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if ((e = avcodec_open2(c, codec, NULL)) < 0) return e;
    if ((e = avcodec_parameters_from_context(t->out->codecpar, c)) < 0) return e;
    t->out->time_base = c->time_base;
    return 0;
}

static int setup_subtitle(Job *j, Track *t) {
    const AVCodec *codec = avcodec_find_encoder(AV_CODEC_ID_MOV_TEXT);
    int e = open_decoder(j, t);
    if (e < 0) return e;
    AVCodecContext *c = t->enc = avcodec_alloc_context3(codec);
    if (!c) return AVERROR(ENOMEM);
    c->time_base = (AVRational){1, 1000};
    if (t->dec->subtitle_header_size > 0) {
        if (!(c->subtitle_header = av_mallocz(t->dec->subtitle_header_size + 1))) return AVERROR(ENOMEM);
        memcpy(c->subtitle_header, t->dec->subtitle_header, t->dec->subtitle_header_size);
        c->subtitle_header_size = t->dec->subtitle_header_size;
    }
    if ((e = avcodec_open2(c, codec, NULL)) < 0) return e;
    if ((e = avcodec_parameters_from_context(t->out->codecpar, c)) < 0) return e;
    t->out->time_base = c->time_base;
    return 0;
}

static void close_codecs(Track *t) {
    avcodec_free_context(&t->dec);
    avcodec_free_context(&t->enc);
    avfilter_graph_free(&t->graph);
}

static int add_track(Job *j, int index, Mode mode) {
    Track *t = &j->tracks[index];
    t->mode = mode;
    if (!(t->out = avformat_new_stream(j->out, NULL))) return AVERROR(ENOMEM);
    int e = mode == COPY ? setup_copy(t, j->in->iformat->name) : mode == VIDEO ? setup_video(j, t)
        : mode == AUDIO ? setup_audio(j, t) : setup_subtitle(j, t);
    if (e < 0) return e;
    t->out->disposition = t->in->disposition & (AV_DISPOSITION_DEFAULT | AV_DISPOSITION_FORCED);
    for (const char **key = (const char *[]){"language", "title", "handler_name", NULL}; *key; key++) {
        AVDictionaryEntry *v = av_dict_get(t->in->metadata, *key, NULL, 0);
        if (v) av_dict_set(&t->out->metadata, strcmp(*key, "title") ? *key : "handler_name", v->value, 0);
    }
    return 0;
}

/// Проверяет заранее, что дорожку удастся открыть: убрать её из уже собранного файла нельзя.
static int can_decode(const AVStream *s) { return avcodec_find_decoder(s->codecpar->codec_id) != NULL; }

static int copy_chapters(Job *j) {
    AVFormatContext *in = j->in, *out = j->out;
    if (!in->nb_chapters || !(out->chapters = av_calloc(in->nb_chapters, sizeof *out->chapters))) return 0;
    for (unsigned i = 0; i < in->nb_chapters; i++) {
        AVChapter *s = in->chapters[i], *d = av_mallocz(sizeof *d);
        if (!d) return AVERROR(ENOMEM);
        int64_t shift = av_rescale_q(j->offset_us, AV_TIME_BASE_Q, s->time_base);
        d->id = i + 1;
        d->time_base = s->time_base;
        d->start = FFMAX(s->start - shift, 0);
        d->end = FFMAX(s->end - shift, d->start);
        av_dict_copy(&d->metadata, s->metadata, 0);
        out->chapters[out->nb_chapters++] = d;
    }
    return 0;
}

/// Склеенные записи (DVD, эфир) сбрасывают часы посреди файла; выпрямляем их.
static void fix_jump(Job *j, Track *t, const AVPacket *p) {
    if (!(j->in->iformat->flags & AVFMT_TS_DISCONT) || p->dts == AV_NOPTS_VALUE || t->mode == SUBTITLE) return;
    int64_t dts = av_rescale_q(p->dts, t->in->time_base, AV_TIME_BASE_Q) - j->offset_us;
    if (t->next_dts_us != AV_NOPTS_VALUE && (dts - t->next_dts_us > 10 * AV_TIME_BASE || dts - t->next_dts_us < -AV_TIME_BASE)) {
        j->offset_us += dts - t->next_dts_us;
        dts = t->next_dts_us;
    }
    t->next_dts_us = dts + (p->duration > 0 ? av_rescale_q(p->duration, t->in->time_base, AV_TIME_BASE_Q) : 0);
}

static int run(Job *j, const char *input, const char *output, int force, mp_progress progress, void *context) {
    mp_info *info = j->info;
    AVDictionary *options = NULL;
    av_dict_set(&options, "probesize", "100000000", 0);
    av_dict_set(&options, "analyzeduration", "30000000", 0);
    av_dict_set(&options, "fflags", "+genpts", 0);
    int e = avformat_open_input(&j->in, input, NULL, &options);
    av_dict_free(&options);
    if (e < 0) return fail(j, e, "Это не видео или файл повреждён");
    if ((e = avformat_find_stream_info(j->in, NULL)) < 0) return fail(j, e, "Не удалось разобрать файл");
    snprintf(info->container, sizeof info->container, "%s", j->in->iformat->name);

    j->video = av_find_best_stream(j->in, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (j->video < 0 || (j->in->streams[j->video]->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
        snprintf(info->error, sizeof info->error, "В файле нет видеодорожки.");
        return AVERROR_STREAM_NOT_FOUND;
    }
    AVStream *video = j->in->streams[j->video];
    snprintf(info->video, sizeof info->video, "%s", avcodec_get_name(video->codecpar->codec_id));
    info->width = video->codecpar->width;
    info->height = video->codecpar->height;
    const AVPacketSideData *dovi = av_packet_side_data_get(video->codecpar->coded_side_data, video->codecpar->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF);
    if (dovi) info->dolby_vision = ((const AVDOVIDecoderConfigurationRecord *)dovi->data)->dv_profile;

    if ((e = avformat_alloc_output_context2(&j->out, NULL, "mp4", output)) < 0) return fail(j, e, "MP4");
    j->count = (int)j->in->nb_streams;
    j->tracks = av_calloc(j->count, sizeof *j->tracks);
    j->packet = av_packet_alloc(); j->encoded = av_packet_alloc();
    j->frame = av_frame_alloc(); j->filtered = av_frame_alloc();
    if (!j->tracks || !j->packet || !j->encoded || !j->frame || !j->filtered) return AVERROR(ENOMEM);
    for (int i = 0; i < j->count; i++) {
        j->tracks[i].in = j->in->streams[i];
        j->tracks[i].shown = j->tracks[i].last_dts = j->tracks[i].next_dts_us = AV_NOPTS_VALUE;
    }
    j->offset_us = j->in->start_time != AV_NOPTS_VALUE ? j->in->start_time : 0;

    // Видео — первой дорожкой.
    int copy = !force && video_copies(video, j->in->iformat->name);
    if ((e = add_track(j, j->video, copy ? COPY : VIDEO)) < 0) return fail(j, e, "Видео");
    info->video_transcoded = !copy;
    note(info, "видео %s %dx%d %s", info->video, info->width, info->height, copy ? "без перекодирования" : "перекодировано в HEVC");

    for (int i = 0; i < j->count; i++) {
        AVStream *s = j->in->streams[i];
        const AVCodecParameters *p = s->codecpar;
        const char *name = avcodec_get_name(p->codec_id);
        if (i == j->video) continue;
        if (p->codec_type == AVMEDIA_TYPE_AUDIO) {
            int as_is = audio_copies(p);
            if (!as_is && (!can_decode(s) || p->ch_layout.nb_channels <= 0 || p->sample_rate <= 0)) { note(info, "звук %s пропущен", name); s->discard = AVDISCARD_ALL; continue; }
            if ((e = add_track(j, i, as_is ? COPY : AUDIO)) < 0) return fail(j, e, "Звук");
            info->audio_tracks++;
            note(info, "звук %s %d кан.%s", name, p->ch_layout.nb_channels, as_is ? "" : " в AAC");
        } else if (p->codec_type == AVMEDIA_TYPE_SUBTITLE) {
            const AVCodecDescriptor *d = avcodec_descriptor_get(p->codec_id);
            if (!d || !(d->props & AV_CODEC_PROP_TEXT_SUB) || !can_decode(s)) { info->skipped_subtitles++; s->discard = AVDISCARD_ALL; continue; }
            if ((e = add_track(j, i, SUBTITLE)) < 0) return fail(j, e, "Субтитры");
            info->subtitle_tracks++;
        } else s->discard = AVDISCARD_ALL;
    }
    if (info->subtitle_tracks) note(info, "субтитров %d", info->subtitle_tracks);
    if (info->skipped_subtitles) note(info, "субтитры-картинки пропущены: %d", info->skipped_subtitles);

    av_dict_copy(&j->out->metadata, j->in->metadata, 0);
    if ((e = copy_chapters(j)) < 0) return e;
    if ((e = avio_open(&j->out->pb, output, AVIO_FLAG_WRITE)) < 0) return fail(j, e, "Не удалось создать файл");
    if ((e = avformat_write_header(j->out, NULL)) < 0) return fail(j, e, "MP4 не принял дорожки");

    int64_t total = avio_size(j->in->pb);
    double reported = -1;
    int errors = 0;
    while (1) {
        e = av_read_frame(j->in, j->packet);
        if (e == AVERROR(EAGAIN)) continue;
        if (e == AVERROR_EOF) break;
        if (e < 0) {
            // Оборванный файл — обычное дело: берём всё, что прочиталось.
            if (e == AVERROR(ENOMEM) || ++errors > 100) break;
            continue;
        }
        AVPacket *p = j->packet;
        Track *t = p->stream_index < j->count ? &j->tracks[p->stream_index] : NULL;
        if (t && t->mode != SKIP) {
            fix_jump(j, t, p);
            int64_t shift = av_rescale_q(j->offset_us, AV_TIME_BASE_Q, t->in->time_base);
            if (p->pts != AV_NOPTS_VALUE) p->pts -= shift;
            if (p->dts != AV_NOPTS_VALUE) p->dts -= shift;
            if (t->mode == COPY) {
                int is_video = p->stream_index == j->video;
                if (!t->started && is_video && !(p->flags & AV_PKT_FLAG_KEY)) { av_packet_unref(p); continue; }
                if (is_video && p->pts == AV_NOPTS_VALUE) { av_packet_unref(p); return MP_NEEDS_TRANSCODE; }
                // Кадры до первого ключевого опираются на то, чего в файле нет.
                if (is_video && !t->started) t->next_pts = p->pts;
                t->started = 1;
                if (is_video && p->pts < t->next_pts) { av_packet_unref(p); continue; }
                e = p->size <= 0 ? 0 : is_video ? copy_video(j, t, p) : write_packet(j, t, p, t->in->time_base);
            } else if (t->mode == SUBTITLE) e = subtitle(j, t, p);
            else e = decode(j, t, p);
            if (e < 0) { av_packet_unref(p); return e; }
        }
        av_packet_unref(p);
        double fraction = total > 0 ? (double)avio_tell(j->in->pb) / total : 0;
        if (fraction < reported || fraction - reported > 0.002 || reported < 0) {
            reported = fraction;
            if (progress && progress(context, FFMIN(fraction, 1))) return MP_CANCELLED;
        }
    }
    for (int i = 0; i < j->count; i++) {
        Track *t = &j->tracks[i];
        if (t->held_count && (e = release_held(j, t, AV_NOPTS_VALUE)) < 0) return e;
        if (t->mode != VIDEO && t->mode != AUDIO) continue;
        if ((e = decode(j, t, NULL)) < 0) return e;
        if (!t->graph) continue;
        if (av_buffersrc_add_frame(t->source, NULL) >= 0 && (e = drain_filter(j, t)) < 0) return e;
        if ((e = encode(j, t, NULL)) < 0) return e;
    }
    info->video_frames = j->tracks[j->video].written;
    if (!info->video_frames) { snprintf(info->error, sizeof info->error, "В файле нет целых кадров."); return AVERROR_INVALIDDATA; }
    if ((e = av_write_trailer(j->out)) < 0) return fail(j, e, "Не удалось закончить MP4");
    // Ошибка записи может всплыть только при закрытии.
    if ((e = avio_closep(&j->out->pb)) < 0) return fail(j, e, "Не удалось дописать файл");
    return 0;
}

int mp_has_video(const char *input) {
    AVFormatContext *in = NULL;
    if (avformat_open_input(&in, input, NULL, NULL) < 0) return 0;
    int found = 0;
    if (avformat_find_stream_info(in, NULL) >= 0) {
        int has_track = 0;
        for (unsigned i = 0; i < in->nb_streams; i++) {
            AVStream *stream = in->streams[i];
            if (stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
                !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) has_track = 1;
        }
        AVPacket *packet = has_track ? av_packet_alloc() : NULL;
        while (packet && av_read_frame(in, packet) >= 0) {
            AVStream *stream = in->streams[packet->stream_index];
            found = stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
                    !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC) && packet->size > 0;
            av_packet_unref(packet);
            if (found) break;
        }
        av_packet_free(&packet);
    }
    avformat_close_input(&in);
    return found;
}

int mp_audio_tracks(const char *input) {
    AVFormatContext *in = NULL;
    int count = 0;
    av_log_set_level(AV_LOG_FATAL);
    if (avformat_open_input(&in, input, NULL, NULL) < 0) return 0;
    if (avformat_find_stream_info(in, NULL) >= 0)
        for (unsigned i = 0; i < in->nb_streams; i++) {
            const AVCodecParameters *p = in->streams[i]->codecpar;
            if (p->codec_type == AVMEDIA_TYPE_AUDIO && p->ch_layout.nb_channels > 0 && p->sample_rate > 0 && can_decode(in->streams[i])) count++;
        }
    avformat_close_input(&in);
    return count;
}

int mp_prepare(const char *input, const char *output, int force, double quality, mp_progress progress, void *context, mp_info *info) {
    memset(info, 0, sizeof *info);
    av_log_set_level(AV_LOG_FATAL);
    Job j = {.info = info, .quality = quality > 0 ? quality : 1};
    int e = run(&j, input, output, force, progress, context);
    for (int i = 0; i < j.count && j.tracks; i++) {
        while (j.tracks[i].held_count) av_packet_free(&j.tracks[i].held[--j.tracks[i].held_count]);
        close_codecs(&j.tracks[i]);
        av_channel_layout_uninit(&j.tracks[i].layout);
    }
    av_free(j.tracks);
    av_packet_free(&j.packet); av_packet_free(&j.encoded);
    av_frame_free(&j.frame); av_frame_free(&j.filtered);
    avformat_close_input(&j.in);
    if (j.out) { if (j.out->pb) avio_closep(&j.out->pb); avformat_free_context(j.out); }
    if (e == AVERROR(ENOSPC)) return MP_NO_SPACE;
    if (e < 0) {
        if (!info->error[0]) av_strerror(e, info->error, sizeof info->error);
        return MP_FAILED;
    }
    return e;
}
