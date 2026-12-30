#include "nixgreeting.h"
#include "bazel_stamp.h"
#include <zlib.h>
#include <string.h>

const char *nixgreeting_stamp(void) {
    return BAZEL_STAMP_MESSAGE;
}

int nixgreeting_zlib_roundtrip(const char *msg) {
    uLong src_len = (uLong)strlen(msg) + 1;
    uLong comp_len = compressBound(src_len);
    Bytef comp[512];
    Bytef decomp[512];
    if (comp_len > sizeof(comp) || src_len > sizeof(decomp)) {
        return -1;
    }
    if (compress(comp, &comp_len, (const Bytef *)msg, src_len) != Z_OK) {
        return -2;
    }
    uLong decomp_len = sizeof(decomp);
    if (uncompress(decomp, &decomp_len, comp, comp_len) != Z_OK) {
        return -3;
    }
    if (decomp_len != src_len || memcmp(decomp, msg, src_len) != 0) {
        return -4;
    }
    return 0;
}
