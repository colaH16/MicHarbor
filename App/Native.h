#pragma once
#include <stdint.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct CaptureQueue CaptureQueue;
CaptureQueue *mhCreate(void);
void mhDestroy(CaptureQueue *);
void mhPush(CaptureQueue *, const float *, int, double);
bool mhPull(CaptureQueue *, float *, int);
double mhAge(CaptureQueue *);
uint64_t mhDropped(CaptureQueue *);
#ifdef __cplusplus
}
#endif
