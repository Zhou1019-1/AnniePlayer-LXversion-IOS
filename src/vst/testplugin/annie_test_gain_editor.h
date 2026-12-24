// 测试插件的极简 NSView 编辑器工厂（不依赖 VSTGUI）
#ifndef ANNIE_TEST_GAIN_EDITOR_H
#define ANNIE_TEST_GAIN_EDITOR_H

namespace Steinberg {
class IPlugView;
} // namespace Steinberg

Steinberg::IPlugView* createAnnieTestGainEditor();

#endif
