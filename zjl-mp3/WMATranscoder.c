#include "WMATranscoder.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/error.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void set_error(char *buf, int buf_len, const char *msg, int errnum) {
    if (!buf || buf_len <= 0) {
        return;
    }
    if (errnum != 0) {
        char av_err[128] = {0};
        av_strerror(errnum, av_err, sizeof(av_err));
        snprintf(buf, (size_t)buf_len, "%s (%s)", msg, av_err);
    } else {
        snprintf(buf, (size_t)buf_len, "%s", msg);
    }
}

static void write_le16(uint8_t *dst, uint16_t val) {
    dst[0] = (uint8_t)(val & 0xFF);
    dst[1] = (uint8_t)((val >> 8) & 0xFF);
}

static void write_le32(uint8_t *dst, uint32_t val) {
    dst[0] = (uint8_t)(val & 0xFF);
    dst[1] = (uint8_t)((val >> 8) & 0xFF);
    dst[2] = (uint8_t)((val >> 16) & 0xFF);
    dst[3] = (uint8_t)((val >> 24) & 0xFF);
}

static int write_wav_header(FILE *fp, uint32_t sample_rate, uint16_t channels, uint32_t data_bytes) {
    uint8_t header[44];
    uint16_t bits_per_sample = 16;
    uint16_t block_align = (uint16_t)(channels * (bits_per_sample / 8));
    uint32_t byte_rate = sample_rate * block_align;
    uint32_t riff_size = 36 + data_bytes;

    memcpy(header + 0, "RIFF", 4);
    write_le32(header + 4, riff_size);
    memcpy(header + 8, "WAVE", 4);
    memcpy(header + 12, "fmt ", 4);
    write_le32(header + 16, 16); // PCM fmt chunk size
    write_le16(header + 20, 1);  // PCM format
    write_le16(header + 22, channels);
    write_le32(header + 24, sample_rate);
    write_le32(header + 28, byte_rate);
    write_le16(header + 32, block_align);
    write_le16(header + 34, bits_per_sample);
    memcpy(header + 36, "data", 4);
    write_le32(header + 40, data_bytes);

    if (fseek(fp, 0, SEEK_SET) != 0) {
        return -1;
    }
    if (fwrite(header, 1, sizeof(header), fp) != sizeof(header)) {
        return -1;
    }
    return 0;
}

static int drain_resampler_and_write(SwrContext *swr_ctx,
                                     const uint8_t *const *in_data,
                                     int in_samples,
                                     int out_channels,
                                     uint8_t **out_buf,
                                     int *out_buf_samples,
                                     FILE *out_fp,
                                     uint64_t *total_data_bytes) {
    int64_t delay = swr_get_delay(swr_ctx, 48000);
    int max_out = (int)delay + in_samples + 256;
    if (max_out > *out_buf_samples) {
        uint8_t *new_buf = (uint8_t *)realloc(*out_buf, (size_t)max_out * (size_t)out_channels * 2);
        if (!new_buf) {
            return AVERROR(ENOMEM);
        }
        *out_buf = new_buf;
        *out_buf_samples = max_out;
    }

    uint8_t *out_planes[1] = { *out_buf };
    int converted = swr_convert(swr_ctx, out_planes, *out_buf_samples, in_data, in_samples);
    if (converted < 0) {
        return converted;
    }
    if (converted > 0) {
        size_t bytes = (size_t)converted * (size_t)out_channels * 2;
        if (fwrite(*out_buf, 1, bytes, out_fp) != bytes) {
            return AVERROR(EIO);
        }
        *total_data_bytes += bytes;
    }
    return 0;
}

int wma_transcode_to_wav(const char *input_path,
                         const char *output_path,
                         char *error_buf,
                         int error_buf_len) {
    if (!input_path || !output_path) {
        set_error(error_buf, error_buf_len, "Invalid input or output path", 0);
        return -1;
    }

    av_log_set_level(AV_LOG_QUIET);

    AVFormatContext *fmt_ctx = NULL;
    AVCodecContext *dec_ctx = NULL;
    SwrContext *swr_ctx = NULL;
    AVPacket *pkt = NULL;
    AVFrame *frame = NULL;
    FILE *out_fp = NULL;
    uint8_t *out_buf = NULL;
    int out_buf_samples = 0;
    uint64_t total_data_bytes = 0;
    int ret = 0;

    AVChannelLayout in_ch_layout = {0};
    AVChannelLayout out_ch_layout = {0};

    ret = avformat_open_input(&fmt_ctx, input_path, NULL, NULL);
    if (ret < 0) {
        set_error(error_buf, error_buf_len, "Failed to open WMA file", ret);
        goto cleanup;
    }

    ret = avformat_find_stream_info(fmt_ctx, NULL);
    if (ret < 0) {
        set_error(error_buf, error_buf_len, "Failed to read WMA stream info", ret);
        goto cleanup;
    }

    const AVCodec *decoder = NULL;
    int audio_stream_idx = av_find_best_stream(fmt_ctx, AVMEDIA_TYPE_AUDIO, -1, -1, &decoder, 0);
    if (audio_stream_idx < 0 || !decoder) {
        set_error(error_buf, error_buf_len, "No supported WMA audio stream found", audio_stream_idx);
        ret = audio_stream_idx < 0 ? audio_stream_idx : -1;
        goto cleanup;
    }

    dec_ctx = avcodec_alloc_context3(decoder);
    if (!dec_ctx) {
        set_error(error_buf, error_buf_len, "Failed to allocate decoder context", 0);
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    ret = avcodec_parameters_to_context(dec_ctx, fmt_ctx->streams[audio_stream_idx]->codecpar);
    if (ret < 0) {
        set_error(error_buf, error_buf_len, "Failed to copy codec parameters", ret);
        goto cleanup;
    }

    ret = avcodec_open2(dec_ctx, decoder, NULL);
    if (ret < 0) {
        set_error(error_buf, error_buf_len, "Failed to open WMA decoder", ret);
        goto cleanup;
    }

    if (dec_ctx->ch_layout.nb_channels > 0) {
        av_channel_layout_copy(&in_ch_layout, &dec_ctx->ch_layout);
    } else {
        av_channel_layout_default(&in_ch_layout, 2);
    }

    int out_channels = (in_ch_layout.nb_channels == 1) ? 1 : 2;
    av_channel_layout_default(&out_ch_layout, out_channels);
    int out_sample_rate = dec_ctx->sample_rate > 0 ? dec_ctx->sample_rate : 44100;

    ret = swr_alloc_set_opts2(&swr_ctx,
                              &out_ch_layout,
                              AV_SAMPLE_FMT_S16,
                              out_sample_rate,
                              &in_ch_layout,
                              dec_ctx->sample_fmt,
                              out_sample_rate,
                              0,
                              NULL);
    if (ret < 0 || !swr_ctx) {
        set_error(error_buf, error_buf_len, "Failed to configure audio resampler", ret);
        ret = ret < 0 ? ret : -1;
        goto cleanup;
    }

    ret = swr_init(swr_ctx);
    if (ret < 0) {
        set_error(error_buf, error_buf_len, "Failed to initialize audio resampler", ret);
        goto cleanup;
    }

    out_fp = fopen(output_path, "wb");
    if (!out_fp) {
        set_error(error_buf, error_buf_len, "Failed to create temporary WAV file", 0);
        ret = -1;
        goto cleanup;
    }

    if (write_wav_header(out_fp, (uint32_t)out_sample_rate, (uint16_t)out_channels, 0) != 0) {
        set_error(error_buf, error_buf_len, "Failed to write WAV header", 0);
        ret = -1;
        goto cleanup;
    }

    pkt = av_packet_alloc();
    frame = av_frame_alloc();
    if (!pkt || !frame) {
        set_error(error_buf, error_buf_len, "Failed to allocate packet/frame", 0);
        ret = AVERROR(ENOMEM);
        goto cleanup;
    }

    while ((ret = av_read_frame(fmt_ctx, pkt)) >= 0) {
        if (pkt->stream_index == audio_stream_idx) {
            ret = avcodec_send_packet(dec_ctx, pkt);
            if (ret < 0 && ret != AVERROR(EAGAIN)) {
                set_error(error_buf, error_buf_len, "Failed to decode WMA packet", ret);
                av_packet_unref(pkt);
                goto cleanup;
            }

            while (1) {
                ret = avcodec_receive_frame(dec_ctx, frame);
                if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) {
                    ret = 0;
                    break;
                }
                if (ret < 0) {
                    set_error(error_buf, error_buf_len, "Failed to receive decoded audio frame", ret);
                    av_packet_unref(pkt);
                    goto cleanup;
                }

                ret = drain_resampler_and_write(swr_ctx,
                                                (const uint8_t *const *)frame->extended_data,
                                                frame->nb_samples,
                                                out_channels,
                                                &out_buf,
                                                &out_buf_samples,
                                                out_fp,
                                                &total_data_bytes);
                av_frame_unref(frame);
                if (ret < 0) {
                    set_error(error_buf, error_buf_len, "Failed to resample/write audio", ret);
                    av_packet_unref(pkt);
                    goto cleanup;
                }
            }
        }
        av_packet_unref(pkt);
    }

    // Flush decoder
    if (avcodec_send_packet(dec_ctx, NULL) >= 0) {
        while (avcodec_receive_frame(dec_ctx, frame) >= 0) {
            ret = drain_resampler_and_write(swr_ctx,
                                            (const uint8_t *const *)frame->extended_data,
                                            frame->nb_samples,
                                            out_channels,
                                            &out_buf,
                                            &out_buf_samples,
                                            out_fp,
                                            &total_data_bytes);
            av_frame_unref(frame);
            if (ret < 0) {
                set_error(error_buf, error_buf_len, "Failed to flush decoded audio", ret);
                goto cleanup;
            }
        }
    }

    // Flush resampler
    ret = drain_resampler_and_write(swr_ctx,
                                    NULL,
                                    0,
                                    out_channels,
                                    &out_buf,
                                    &out_buf_samples,
                                    out_fp,
                                    &total_data_bytes);
    if (ret < 0) {
        set_error(error_buf, error_buf_len, "Failed to flush resampler", ret);
        goto cleanup;
    }

    if (total_data_bytes > UINT32_MAX - 36) {
        total_data_bytes = UINT32_MAX - 36;
    }

    if (write_wav_header(out_fp,
                         (uint32_t)out_sample_rate,
                         (uint16_t)out_channels,
                         (uint32_t)total_data_bytes) != 0) {
        set_error(error_buf, error_buf_len, "Failed to finalize WAV header", 0);
        ret = -1;
        goto cleanup;
    }

    ret = 0;

cleanup:
    if (out_fp) {
        fclose(out_fp);
        if (ret != 0) {
            remove(output_path);
        }
    }
    free(out_buf);
    av_channel_layout_uninit(&in_ch_layout);
    av_channel_layout_uninit(&out_ch_layout);
    av_frame_free(&frame);
    av_packet_free(&pkt);
    swr_free(&swr_ctx);
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&fmt_ctx);
    return ret;
}
