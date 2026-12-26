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
void mhMonitorRead(CaptureQueue *, float *, int, double);
void mhMonitorGain(CaptureQueue *, float);
void mhMonitorStop(CaptureQueue *);
bool mhMonitorStopped(CaptureQueue *);
void mhMonitorFlush(CaptureQueue *);
uint64_t mhDropped(CaptureQueue *);
#ifdef __cplusplus
}
#endif
