#ifndef NIXGREETING_H
#define NIXGREETING_H

#ifdef __cplusplus
extern "C" {
#endif

const char *nixgreeting_stamp(void);
int nixgreeting_zlib_roundtrip(const char *msg);

#ifdef __cplusplus
}
#endif

#endif
