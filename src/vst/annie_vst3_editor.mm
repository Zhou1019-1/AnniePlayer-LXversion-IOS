// Annie Player Lite - VST3 原生编辑器（NSView）宿主侧实现
//
// 窗口由 Swift/AppKit 创建，这里只负责：
//   controller->createView(kEditor) → setFrame → attached(parent, kPlatformTypeNSView)
// 以及 close 时的 removed / setFrame(nullptr) / release。
//
// 线程：open/close 与 annie_vst3_destroy 都必须在主线程调用（返回 kAnnieVST3WrongThread 之外
// 的情况请按主线程处理）。进程内插件崩溃仍会带走 App，这是 VST3 in-process 的固有限制。

#import <Cocoa/Cocoa.h>

#include <cstdio>

#include "annie_vst3.h"
#include "annie_vst3_internal.h"

#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"

using namespace Steinberg;
using namespace Steinberg::Vst;

namespace {

void fillSize(int32_t* w, int32_t* h, int32_t width, int32_t height)
{
    if (w)
        *w = width;
    if (h)
        *h = height;
}

void applyRequestedSize(IPlugView* view, int32_t* reqW, int32_t* reqH,
                        int32_t* outW, int32_t* outH)
{
    ViewRect current{};
    view->getSize(&current);
    int32_t width = current.getWidth();
    int32_t height = current.getHeight();

    // 调用方传入非 0 尺寸时作为期望尺寸；否则用插件默认尺寸。
    if (reqW && *reqW > 0)
        width = *reqW;
    if (reqH && *reqH > 0)
        height = *reqH;

    if (width > 0 && height > 0 && (width != current.getWidth() || height != current.getHeight()))
    {
        ViewRect target(0, 0, width, height);
        view->onSize(&target);
        view->getSize(&current);
        width = current.getWidth();
        height = current.getHeight();
    }

    if (reqW)
        *reqW = width;
    if (reqH)
        *reqH = height;
    fillSize(outW, outH, width, height);
}

} // namespace

void annie_vst3_editor_teardown_locked(AnnieVST3Plugin* plugin)
{
    if (!plugin)
        return;
    IPlugView* view = nullptr;
    annie_vst3_internal_get_editor(plugin, &view, nullptr, nullptr, nullptr);
    if (!view)
        return;
    view->removed();
    view->setFrame(nullptr);
    view->release();
    annie_vst3_internal_clear_editor(plugin);
}

extern "C" int32_t annie_vst3_open_editor(AnnieVST3Plugin* plugin,
                                          void* parent_nsview,
                                          int32_t* inout_width,
                                          int32_t* inout_height)
{
    if (!plugin || !parent_nsview)
        return kAnnieVST3InvalidArgument;
    if (![NSThread isMainThread])
    {
        annie_vst3_internal_set_error("open_editor: 必须在主线程调用");
        return kAnnieVST3WrongThread;
    }

    std::lock_guard<std::mutex> lock(annie_vst3_internal_mutex(plugin));

    IPlugView* existing = nullptr;
    void* existingParent = nullptr;
    int32_t existingW = 0;
    int32_t existingH = 0;
    annie_vst3_internal_get_editor(plugin, &existing, &existingParent, &existingW, &existingH);

    if (existing && existingParent == parent_nsview)
    {
        // 幂等：同一个 parent 再 open 只做尺寸调整。
        if ((inout_width && *inout_width > 0) || (inout_height && *inout_height > 0))
            applyRequestedSize(existing, inout_width, inout_height, &existingW, &existingH);
        fillSize(inout_width, inout_height, existingW, existingH);
        return kAnnieVST3OK;
    }
    if (existing)
        annie_vst3_editor_teardown_locked(plugin);

    IEditController* controller = annie_vst3_internal_controller(plugin);
    if (!controller)
    {
        annie_vst3_internal_set_error("open_editor: controller 不存在");
        return kAnnieVST3Error;
    }

    IPlugView* view = controller->createView(ViewType::kEditor);
    if (!view)
    {
        // 插件没有编辑器是正常情况，不算错误日志。
        return kAnnieVST3Unsupported;
    }

    if (view->isPlatformTypeSupported(kPlatformTypeNSView) != kResultTrue)
    {
        view->release();
        annie_vst3_internal_set_error("open_editor: 插件不支持 NSView 平台类型");
        return kAnnieVST3Unsupported;
    }

    view->setFrame(annie_vst3_internal_plugframe(plugin));

    NSView* parent = (__bridge NSView*)parent_nsview;
    tresult r = view->attached((__bridge void*)parent, kPlatformTypeNSView);
    if (r != kResultOk && r != kResultTrue)
    {
        view->release();
        char buffer[160];
        snprintf(buffer, sizeof(buffer), "open_editor: IPlugView::attached 失败 (0x%x)", (unsigned)r);
        annie_vst3_internal_set_error(buffer);
        return kAnnieVST3Error;
    }

    int32_t width = 0;
    int32_t height = 0;
    applyRequestedSize(view, inout_width, inout_height, &width, &height);
    if (width <= 0 || height <= 0)
    {
        width = 320;
        height = 120;
    }

    annie_vst3_internal_set_editor(plugin, view, parent_nsview, width, height);
    fillSize(inout_width, inout_height, width, height);
    return kAnnieVST3OK;
}

extern "C" int32_t annie_vst3_close_editor(AnnieVST3Plugin* plugin)
{
    if (!plugin)
        return kAnnieVST3InvalidArgument;
    if (![NSThread isMainThread])
    {
        annie_vst3_internal_set_error("close_editor: 必须在主线程调用");
        return kAnnieVST3WrongThread;
    }

    std::lock_guard<std::mutex> lock(annie_vst3_internal_mutex(plugin));
    annie_vst3_editor_teardown_locked(plugin);
    return kAnnieVST3OK;
}
