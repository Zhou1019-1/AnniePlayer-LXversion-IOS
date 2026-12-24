// Annie Player Lite - 测试插件的最简 NSView 编辑器
//
// 目的：不引入 VSTGUI，验证宿主 open/close 编辑器链路：
//   createView → setFrame → attached(NSView) → getSize/onSize → removed
// 编辑器只显示一个标签；尺寸固定 320x120，不可缩放。

#import <Cocoa/Cocoa.h>

#include <atomic>
#include <cstring>

#include "annie_test_gain_editor.h"

#include "pluginterfaces/base/funknown.h"
#include "pluginterfaces/gui/iplugview.h"

using namespace Steinberg;

namespace {

constexpr int32_t kEditorWidth = 320;
constexpr int32_t kEditorHeight = 120;

class AnnieTestGainView final : public IPlugView
{
public:
    tresult PLUGIN_API isPlatformTypeSupported(FIDString type) SMTG_OVERRIDE
    {
        if (!type)
            return kInvalidArgument;
        return std::strcmp(type, kPlatformTypeNSView) == 0 ? kResultTrue : kResultFalse;
    }

    tresult PLUGIN_API attached(void* parent, FIDString type) SMTG_OVERRIDE
    {
        if (!parent || !type || std::strcmp(type, kPlatformTypeNSView) != 0)
            return kResultFalse;
        if (![NSThread isMainThread])
            return kResultFalse;

        if (!view_)
            view_ = makeView();

        NSView* parentView = (__bridge NSView*)parent;
        [parentView addSubview:view_];
        return kResultOk;
    }

    tresult PLUGIN_API removed() SMTG_OVERRIDE
    {
        if (view_)
            [view_ removeFromSuperview];
        return kResultOk;
    }

    tresult PLUGIN_API onWheel(float /*distance*/) SMTG_OVERRIDE { return kResultFalse; }
    tresult PLUGIN_API onKeyDown(char16 /*key*/, int16 /*keyCode*/, int16 /*modifiers*/) SMTG_OVERRIDE
    {
        return kResultFalse;
    }
    tresult PLUGIN_API onKeyUp(char16 /*key*/, int16 /*keyCode*/, int16 /*modifiers*/) SMTG_OVERRIDE
    {
        return kResultFalse;
    }

    tresult PLUGIN_API getSize(ViewRect* size) SMTG_OVERRIDE
    {
        if (!size)
            return kInvalidArgument;
        size->left = 0;
        size->top = 0;
        size->right = kEditorWidth;
        size->bottom = kEditorHeight;
        return kResultOk;
    }

    tresult PLUGIN_API onSize(ViewRect* newSize) SMTG_OVERRIDE
    {
        if (!newSize)
            return kInvalidArgument;
        if (view_)
        {
            [view_ setFrameSize:NSMakeSize(newSize->getWidth(), newSize->getHeight())];
            if (label_)
                [label_ setFrame:NSMakeRect(12, 48, newSize->getWidth() - 24, 24)];
        }
        return kResultOk;
    }

    tresult PLUGIN_API onFocus(TBool /*state*/) SMTG_OVERRIDE { return kResultOk; }
    tresult PLUGIN_API setFrame(IPlugFrame* frame) SMTG_OVERRIDE
    {
        frame_ = frame;
        return kResultOk;
    }
    tresult PLUGIN_API canResize() SMTG_OVERRIDE { return kResultFalse; }
    tresult PLUGIN_API checkSizeConstraint(ViewRect* rect) SMTG_OVERRIDE
    {
        (void)rect;
        return kResultOk;
    }

    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) SMTG_OVERRIDE
    {
        if (!obj)
            return kInvalidArgument;
        if (std::memcmp(iid, FUnknown::iid, sizeof(TUID)) == 0 ||
            std::memcmp(iid, IPlugView::iid, sizeof(TUID)) == 0)
        {
            *obj = static_cast<IPlugView*>(this);
            addRef();
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() SMTG_OVERRIDE { return ++refCount_; }
    uint32 PLUGIN_API release() SMTG_OVERRIDE
    {
        uint32 count = --refCount_;
        if (count == 0)
            delete this;
        return count;
    }

private:
    ~AnnieTestGainView() = default;

    NSView* makeView()
    {
        NSView* container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kEditorWidth, kEditorHeight)];

        label_ = [NSTextField labelWithString:@"Annie Test Gain · NSView editor"];
        [label_ setFrame:NSMakeRect(12, 48, kEditorWidth - 24, 24)];
        [label_ setTextColor:[NSColor labelColor]];
        [container addSubview:label_];
        return container;
    }

    std::atomic<uint32_t> refCount_{1};
    NSView* view_ = nil;
    NSTextField* label_ = nil;
    IPlugFrame* frame_ = nullptr;
};

} // namespace

Steinberg::IPlugView* createAnnieTestGainEditor()
{
    return new AnnieTestGainView();
}
