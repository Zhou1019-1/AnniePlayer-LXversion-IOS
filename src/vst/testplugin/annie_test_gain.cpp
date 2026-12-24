// Annie Player Lite - 本机测试用 VST3 插件（不依赖 VSTGUI）
//
// 用途：在没有任何第三方 VST3 插件的机器上验证宿主链路：
//   scan → load → prepare → process（正弦/静音）→ 参数读写 → state 保存/恢复
//   → bypass → unload。
//
// 行为完全确定：
//   · Gain 参数（id=0，归一化 0..1）直接作为线性增益；
//   · Bypass 参数（id=1，0/1）为 1 时输出等于输入；
//   · getState/setState 写入 gain + bypass；
//   · 无编辑器。
//
// 该文件基于 SDK 的 SingleComponentEffect 模板，编译进本仓库自己的测试插件，
// 不修改 SDK 源码。

#include "public.sdk/source/vst/vstsinglecomponenteffect.h"
#include "public.sdk/source/main/pluginfactory.h"

#include "annie_test_gain_editor.h"

#include "base/source/fstreamer.h"
#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/base/ustring.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/vst/vstpresetkeys.h"

#include <cstring>

namespace Steinberg {
namespace Vst {

static const ParamID kGainId = 0;
static const ParamID kBypassId = 1;

// 固定的 class id（不要与真实插件冲突）
static const FUID kAnnieTestGainCID(0x416E6E69, 0x65546573, 0x74476169, 0x6E303031);

class AnnieTestGain : public SingleComponentEffect
{
public:
    AnnieTestGain() = default;
    ~AnnieTestGain() override = default;

    static FUnknown* createInstance(void* /*context*/)
    {
        return static_cast<IComponent*>(new AnnieTestGain());
    }

    tresult PLUGIN_API initialize(FUnknown* context) SMTG_OVERRIDE
    {
        tresult r = SingleComponentEffect::initialize(context);
        if (r != kResultOk)
            return r;

        addAudioInput(STR16("Stereo In"), SpeakerArr::kStereo);
        addAudioOutput(STR16("Stereo Out"), SpeakerArr::kStereo);

        parameters.addParameter(STR16("Gain"), nullptr, 0, 1.0,
                                ParameterInfo::kCanAutomate, kGainId);
        parameters.addParameter(STR16("Bypass"), nullptr, 1, 0.0,
                                ParameterInfo::kCanAutomate | ParameterInfo::kIsBypass,
                                kBypassId);
        return kResultOk;
    }

    tresult PLUGIN_API setBusArrangements(SpeakerArrangement* inputs, int32 numIns,
                                          SpeakerArrangement* outputs,
                                          int32 numOuts) SMTG_OVERRIDE
    {
        if (numIns == 1 && numOuts == 1 && inputs[0] == SpeakerArr::kStereo &&
            outputs[0] == SpeakerArr::kStereo)
            return kResultOk;
        return kResultFalse;
    }

    tresult PLUGIN_API process(ProcessData& data) SMTG_OVERRIDE
    {
        if (data.inputParameterChanges)
        {
            int32 paramCount = data.inputParameterChanges->getParameterCount();
            for (int32 i = 0; i < paramCount; ++i)
            {
                IParamValueQueue* queue = data.inputParameterChanges->getParameterData(i);
                if (!queue)
                    continue;
                int32 pointCount = queue->getPointCount();
                for (int32 j = 0; j < pointCount; ++j)
                {
                    int32 sampleOffset = 0;
                    ParamValue value = 0.0;
                    if (queue->getPoint(j, sampleOffset, value) == kResultOk)
                        setParamNormalized(queue->getParameterId(), value);
                }
            }
        }

        if (data.numSamples == 0)
            return kResultOk;
        if (data.numInputs < 1 || data.numOutputs < 1)
            return kResultOk;

        float gain = static_cast<float>(parameters.getParameter(kGainId)->getNormalized());
        bool bypass = parameters.getParameter(kBypassId)->getNormalized() >= 0.5;

        int32 channels = data.inputs[0].numChannels;
        if (data.outputs[0].numChannels < channels)
            channels = data.outputs[0].numChannels;

        for (int32 ch = 0; ch < channels; ++ch)
        {
            const Sample32* src = data.inputs[0].channelBuffers32[ch];
            Sample32* dst = data.outputs[0].channelBuffers32[ch];
            if (!dst)
                continue;
            if (!src)
            {
                memset(dst, 0, static_cast<size_t>(data.numSamples) * sizeof(Sample32));
                continue;
            }
            if (bypass)
            {
                if (src != dst)
                    memmove(dst, src, static_cast<size_t>(data.numSamples) * sizeof(Sample32));
                continue;
            }
            for (int32 i = 0; i < data.numSamples; ++i)
                dst[i] = src[i] * gain;
        }
        return kResultOk;
    }

    tresult PLUGIN_API getState(IBStream* state) SMTG_OVERRIDE
    {
        if (!state)
            return kInvalidArgument;
        IBStreamer streamer(state, kLittleEndian);
        if (!streamer.writeFloat(static_cast<float>(parameters.getParameter(kGainId)->getNormalized())))
            return kResultFalse;
        if (!streamer.writeFloat(static_cast<float>(parameters.getParameter(kBypassId)->getNormalized())))
            return kResultFalse;
        return kResultOk;
    }

    tresult PLUGIN_API setState(IBStream* state) SMTG_OVERRIDE
    {
        if (!state)
            return kInvalidArgument;
        IBStreamer streamer(state, kLittleEndian);
        float gain = 1.0f;
        float bypass = 0.0f;
        if (!streamer.readFloat(gain))
            return kResultFalse;
        if (!streamer.readFloat(bypass))
            return kResultFalse;
        setParamNormalized(kGainId, gain);
        setParamNormalized(kBypassId, bypass);
        return kResultOk;
    }

    IPlugView* PLUGIN_API createView(const char* /*name*/) SMTG_OVERRIDE
    {
        return createAnnieTestGainEditor();
    }

    OBJ_METHODS(AnnieTestGain, SingleComponentEffect)
    REFCOUNT_METHODS(SingleComponentEffect)
};

} // namespace Vst
} // namespace Steinberg

//------------------------------------------------------------------------
// 插件入口
//------------------------------------------------------------------------
bool InitModule()
{
    return true;
}

bool DeinitModule()
{
    return true;
}

BEGIN_FACTORY_DEF("Annie Player Lite", "https://example.invalid/annie", "devnull@example.invalid")

DEF_CLASS2(INLINE_UID_FROM_FUID(Steinberg::Vst::kAnnieTestGainCID),
           Steinberg::PClassInfo::kManyInstances,
           kVstAudioEffectClass,
           "Annie Test Gain",
           Steinberg::Vst::kSimpleModeSupported,
           "Fx",
           "1.0.0",
           kVstVersionString,
           Steinberg::Vst::AnnieTestGain::createInstance)

END_FACTORY
