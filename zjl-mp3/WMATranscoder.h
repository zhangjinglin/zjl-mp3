#ifndef WMATranscoder_h
#define WMATranscoder_h

#ifdef __cplusplus
extern "C" {
#endif

/// Transcodes a WMA (ASF) audio file to a 16-bit PCM WAV file.
/// Returns 0 on success, or a non-zero error code on failure.
int wma_transcode_to_wav(const char *input_path,
                         const char *output_path,
                         char *error_buf,
                         int error_buf_len);

#ifdef __cplusplus
}
#endif

#endif /* WMATranscoder_h */
