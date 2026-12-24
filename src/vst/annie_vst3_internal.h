// Annie Player Lite - VST3 宿主内部接口（C++ 内部使用，不暴露给 Swift）
//
// 只给 annie_vst3_editor.mm 使用：编辑器需要在 ObjC++ 里拿到 controller / plugFrame，
// 并读写 handle 内部的编辑器状态。Swift 只应包含 annie_vst3.h。

#ifndef ANNIE_VST3_INTERNAL_H
#define ANNIE_VST3_INTERNAL_H

#include "annie_vst3.h"

#include <mutex>

namespace Steinberg {
class IPlugFrame;
class IPlugView;
namespace Vst {
class IEditController;
} // namespace Vst
} // namespace Steinberg

/* 编辑器操作与 load/destroy 共用同一把控制锁；process 不拿这把锁。 */
std::mutex& annie_vst3_internal_mutex(AnnieVST3Plugin* plugin);

Steinberg::Vst::IEditController* annie_vst3_internal_controller(AnnieVST3Plugin* plugin);
Steinberg::IPlugFrame* annie_vst3_internal_plugframe(AnnieVST3Plugin* plugin);

void annie_vst3_internal_set_editor(AnnieVST3Plugin* plugin,
                                    Steinberg::IPlugView* view,
                                    void* parent,
                                    int32_t width,
                                    int32_t height);
void annie_vst3_internal_get_editor(AnnieVST3Plugin* plugin,
                                    Steinberg::IPlugView** view,
                                    void** parent,
                                    int32_t* width,
                                    int32_t* height);
void annie_vst3_internal_clear_editor(AnnieVST3Plugin* plugin);

/** 设置线程局部错误字符串（annie_vst3_last_error 可见）。 */
void annie_vst3_internal_set_error(const char* message);

/** 在已持有控制锁的前提下销毁编辑器视图。由 annie_vst3_destroy 调用。 */
void annie_vst3_editor_teardown_locked(AnnieVST3Plugin* plugin);

#endif /* ANNIE_VST3_INTERNAL_H */
