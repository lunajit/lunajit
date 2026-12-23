/* miniaudio with only the parts for playing WAV files. */
#define MA_NO_ENCODING
#define MA_NO_GENERATION
#define MA_NO_MP3
#define MA_NO_FLAC
#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS
#define MA_ENABLE_WEBAUDIO
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"
size_t audio_enginesize(void) { return sizeof(ma_engine); }
