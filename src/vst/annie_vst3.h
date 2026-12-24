// Annie Player Lite - VST3 宿主 C API
//
// 设计目标：
//   · 纯 C 接口，Swift 可直接通过桥接头 / 手写 modulemap 调用；
//   · 控制接口（扫描/加载/参数/state/旁通）只在非实时线程调用；
//   · annie_vst3_process() 可在实时音频线程调用：不分配内存、不加锁、不打印。
//
// 线程约定（重要）：
//   · 一个 handle 的 load/prepare/setParam/getState/setState/bypass/destroy
//     必须串行（建议主线程或专用控制线程）；
//   · process() 只能在该 handle prepare 成功之后、release/destroy 之前调用；
//   · process() 与上述控制调用可以并发，但控制调用内部可能短暂阻塞
//     （插件自身的 setParamNormalized / getState 不在实时线程执行）。
//
// 双声道约定：当前只支持 2 in / 2 out 的 float32 插件。
//   输入输出都是非交织的左右声道指针（与 AVFoundation 的 AudioBufferList 一致）。
//   单声道/多声道/乐器插件会在 load 或 prepare 阶段明确返回 kAnnieVST3Unsupported。

#ifndef ANNIE_VST3_H
#define ANNIE_VST3_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ANNIE_VST3_MAX_NAME 256
#define ANNIE_VST3_MAX_PATH 1024
#define ANNIE_VST3_MAX_CLASS_ID 33  /* 32 hex chars + NUL */
#define ANNIE_VST3_MAX_CATEGORY 128

typedef enum AnnieVST3Result {
    kAnnieVST3OK = 0,
    kAnnieVST3Error = -1,
    kAnnieVST3InvalidArgument = -2,
    kAnnieVST3NotFound = -3,
    kAnnieVST3Unsupported = -4,
    kAnnieVST3NotPrepared = -5,
    kAnnieVST3BufferTooSmall = -6,
    kAnnieVST3LoadFailed = -7,
    kAnnieVST3StateError = -8,
    kAnnieVST3TooManyFrames = -9,
    kAnnieVST3WrongThread = -10,   /* 编辑器接口只能在主线程调用 */
} AnnieVST3Result;

/** 扫描/查询得到的插件元信息。字符串一律 UTF-8、NUL 结尾。 */
typedef struct AnnieVST3PluginInfo {
    char name[ANNIE_VST3_MAX_NAME];
    char vendor[ANNIE_VST3_MAX_NAME];
    char version[64];
    char category[ANNIE_VST3_MAX_CATEGORY];
    char path[ANNIE_VST3_MAX_PATH];       /* .vst3 bundle 绝对路径 */
    char class_id[ANNIE_VST3_MAX_CLASS_ID]; /* 32 位十六进制，无分隔符 */
    int32_t audio_inputs;   /* 扫描结果为 -1（未实例化）；load 后为真实通道数 */
    int32_t audio_outputs;  /* 同上 */
    int32_t has_editor;     /* -1 未知 / 0 无 / 1 有（当前只做接口预留，不打开编辑器） */
} AnnieVST3PluginInfo;

/** 参数信息。flags 直接透传 VST3 ParameterInfo::ParameterFlags。 */
typedef struct AnnieVST3ParamInfo {
    uint32_t id;                     /* VST3 ParamID */
    char title[ANNIE_VST3_MAX_NAME];
    char short_title[64];
    char units[64];
    double default_normalized;       /* 0..1 */
    int32_t step_count;              /* 0 = 连续参数 */
    int32_t flags;
    int32_t is_bypass;               /* 1 = ParameterInfo::kIsBypass */
    int32_t is_read_only;            /* 1 = ParameterInfo::kIsReadOnly */
} AnnieVST3ParamInfo;

typedef struct AnnieVST3Plugin AnnieVST3Plugin;

/* ------------------------------------------------------------------ */
/* 扫描                                                                */
/* ------------------------------------------------------------------ */

/** 默认插件目录，按换行分隔写入 buf（形如 "/Library/.../VST3\n~/.../VST3\n"）。
 *  返回写入的字节数（不含 NUL），缓冲区不足时返回 kAnnieVST3BufferTooSmall。 */
int32_t annie_vst3_default_dirs(char* buf, int32_t cap);

/** 递归扫描目录下的 .vst3 bundle（最多 4 层子目录）。
 *  out 可为 NULL 只统计数量。总数量写入 *out_count（可能大于 capacity）。
 *  单个插件损坏不会中断扫描，只跳过。返回 kAnnieVST3OK 或错误码。 */
int32_t annie_vst3_scan(const char* directory,
                        AnnieVST3PluginInfo* out,
                        int32_t capacity,
                        int32_t* out_count);

/* ------------------------------------------------------------------ */
/* 生命周期                                                            */
/* ------------------------------------------------------------------ */

/** 加载 bundle。class_id_hex 为 NULL/空时使用 bundle 内第一个音频效果类。
 *  失败返回 NULL，并把原因写入 err（UTF-8，可为 NULL）。 */
AnnieVST3Plugin* annie_vst3_load(const char* bundle_path,
                                 const char* class_id_hex,
                                 char* err,
                                 int32_t err_cap);

/** 停止处理（setProcessing(false) / setActive(false)），可再次 prepare。
 *  与 process() 不能并发。 */
int32_t annie_vst3_release(AnnieVST3Plugin* plugin);

/** 卸载并释放 handle。会先执行 release。 */
void annie_vst3_destroy(AnnieVST3Plugin* plugin);

/** 读取已加载插件的信息（音频通道数、has_editor=-1 等为真实值）。 */
int32_t annie_vst3_plugin_info(const AnnieVST3Plugin* plugin,
                               AnnieVST3PluginInfo* out_info);

/* ------------------------------------------------------------------ */
/* 处理                                                                */
/* ------------------------------------------------------------------ */

/** 配置采样率/块大小并激活插件。sample_rate 必须 > 0，max_block > 0。
 *  调用前若已 prepare，会先 release。 */
int32_t annie_vst3_prepare(AnnieVST3Plugin* plugin,
                           double sample_rate,
                           int32_t max_block);

/** 实时处理一个 block。
 *  in/out 均为 2 个非交织 float32 声道指针；in 为 NULL 表示静音输入。
 *  out 必须非 NULL。frames 必须 <= prepare 时的 max_block。
 *  返回 kAnnieVST3OK / kAnnieVST3NotPrepared / kAnnieVST3TooManyFrames 等。
 *  保证：不 malloc、不 new、不加锁、不 printf、不抛异常（SDK 异常会转成错误码）。 */
int32_t annie_vst3_process(AnnieVST3Plugin* plugin,
                           const float* const* in,
                           float* const* out,
                           int32_t frames);

/** Swift 友好的双声道便捷版本：直接传 4 个声道指针。
 *  inL/inR 为 NULL 表示静音输入（两个都应为 NULL；只传一个时按静音处理）。
 *  内部不做任何分配，等价于 annie_vst3_process(plugin, {inL,inR}, {outL,outR}, frames)。 */
int32_t annie_vst3_process_stereo(AnnieVST3Plugin* plugin,
                                  const float* inL,
                                  const float* inR,
                                  float* outL,
                                  float* outR,
                                  int32_t frames);

/* ------------------------------------------------------------------ */
/* 参数                                                                */
/* ------------------------------------------------------------------ */

int32_t annie_vst3_param_count(const AnnieVST3Plugin* plugin);

/** 按索引取参数信息，index 越界返回 kAnnieVST3NotFound。 */
int32_t annie_vst3_param_info(const AnnieVST3Plugin* plugin,
                              int32_t index,
                              AnnieVST3ParamInfo* out_info);

/** 按参数 id 取当前归一化值（0..1）；id 不存在返回 -1.0。 */
double annie_vst3_get_param(const AnnieVST3Plugin* plugin, uint32_t id);

/** 按参数 id 写归一化值（0..1）。同时排入下一块 process 的参数变更队列
 *  （非实时线程调用；实时线程只消费预先分配的队列）。
 *  id 不存在返回 kAnnieVST3NotFound；值会被夹到 [0,1]。 */
int32_t annie_vst3_set_param(AnnieVST3Plugin* plugin,
                             uint32_t id,
                             double normalized);

/* ------------------------------------------------------------------ */
/* 状态（参数 + 插件自定义数据）                                        */
/* ------------------------------------------------------------------ */

/** 取插件状态，成功时 *data 为 malloc 出来的缓冲区，用 annie_vst3_free 释放。
 *  *size 为字节数。无状态（插件返回 kNotImplemented）时返回 size=0 的 OK。 */
int32_t annie_vst3_get_state(const AnnieVST3Plugin* plugin,
                             void** data,
                             int32_t* size);

void annie_vst3_free(void* ptr);

/** 恢复状态。data 必须来自同一插件/同一版本。 */
int32_t annie_vst3_set_state(AnnieVST3Plugin* plugin,
                             const void* data,
                             int32_t size);

/* ------------------------------------------------------------------ */
/* 旁通 / 错误                                                          */
/* ------------------------------------------------------------------ */

/** 插件延迟（采样数，getLatencySamples）。>=0 为有效值；<0 表示错误（-1 handle 无效，-2 插件不支持）。 */
int32_t annie_vst3_get_latency(const AnnieVST3Plugin* plugin);

/* ------------------------------------------------------------------ */
/* 原生编辑器（NSView）                                                */
/* ------------------------------------------------------------------ */

/** 在调用方提供的 NSView 里创建并 attach 插件编辑器。
 *  只允许主线程调用；窗口/尺寸由 Swift 侧决定（parentNSView 必须非 NULL）。
 *  inout_width / inout_height：输入可为 0 表示用插件 getSize 的尺寸；
 *  非 0 时会调用 IPlugView::onSize 请求该尺寸。返回实际尺寸。
 *  插件没有编辑器时返回 kAnnieVST3Unsupported；重复 open 是幂等的。 */
int32_t annie_vst3_open_editor(AnnieVST3Plugin* plugin,
                               void* parent_nsview,
                               int32_t* inout_width,
                               int32_t* inout_height);

/** 关闭编辑器（主线程）。未打开时返回 kAnnieVST3OK。 */
int32_t annie_vst3_close_editor(AnnieVST3Plugin* plugin);

/** 旁通。返回 1 = 已通过插件自带的 kIsBypass 参数实现；
 *  0 = 插件没有旁通参数，宿主在 process 里做干声直通（插件仍会被调用）；
 *  负数 = 错误。 */
int32_t annie_vst3_set_bypass(AnnieVST3Plugin* plugin, int32_t bypass);

/** 最近一次控制调用失败的原因（线程局部，UTF-8，无需释放）。 */
const char* annie_vst3_last_error(void);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* ANNIE_VST3_H */
