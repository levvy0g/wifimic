/* rnnoise 0.2's vec.h and vec_neon.h include "os_support.h", a libopus header that the release
   does not ship. They only use OPUS_CLEAR from it; this is libopus's definition. */
#ifndef AIRMIC_RNNOISE_OS_SUPPORT_H
#define AIRMIC_RNNOISE_OS_SUPPORT_H
#include <string.h>
#define OPUS_CLEAR(dst, n) (memset((dst), 0, (n) * sizeof(*(dst))))
#endif
