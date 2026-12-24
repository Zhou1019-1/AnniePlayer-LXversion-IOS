// Annie Player Lite - VST3 宿主实现（C++ / 非实时控制 + 实时 process）
//
// 依赖 Steinberg VST3 SDK（third_party/vst3sdk，见 scripts/build-vst3.sh）。
// 线程模型：
//   · 所有 annie_vst3_* 控制接口用 controlMutex 串行化；
//   · process() 不获取 controlMutex，不使用 new/malloc/printf/lock；
//   · 参数从控制线程写入 SPSC 原子环形队列，process 侧用固定容量数组消费；
//   · 参数变更队列、静音缓冲、ProcessData 的 bus 描述全部在 prepare 时预分配。

#include "annie_vst3.h"
#include "annie_vst3_internal.h"

#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/common/memorystream.h"
#include "public.sdk/source/vst/utility/stringconvert.h"
#include "public.sdk/source/vst/utility/uid.h"
#include "public.sdk/source/vst/utility/optional.h"

#include "pluginterfaces/base/funknown.h"
#include "pluginterfaces/base/smartpointer.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivsthostapplication.h"
#include "pluginterfaces/vst/ivstmessage.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "pluginterfaces/vst/vstspeaker.h"
#include "pluginterfaces/vst/vsttypes.h"

#include <atomic>
#include <climits>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <string>
#include <system_error>

using namespace Steinberg;
using namespace Steinberg::Vst;

namespace {

constexpr int32_t kHostChannels = 2;
constexpr int32_t kMaxPendingParams = 128;
constexpr int32_t kMaxParamQueues = 64;
constexpr int32_t kMaxParamPoints = 8;
constexpr uint32_t kStateMagic = 0x33564E41; /* "ANV3" little endian */
constexpr uint32_t kStateVersion = 1;

thread_local char tlsError[512] = {0};

void setError(const char* fmt, ...)
{
    va_list args;
    va_start(args, fmt);
    vsnprintf(tlsError, sizeof(tlsError), fmt, args);
    va_end(args);
}

void clearError()
{
    tlsError[0] = '\0';
}

void copyStr(char* dst, size_t cap, const std::string& src)
{
    if (!dst || cap == 0)
        return;
    size_t n = src.size();
    if (n >= cap)
        n = cap - 1;
    memcpy(dst, src.data(), n);
    dst[n] = '\0';
}

bool iidEquals(const TUID a, const TUID b)
{
    return memcmp(a, b, sizeof(TUID)) == 0;
}

template <typename I>
IPtr<I> queryInterface(FUnknown* obj)
{
    if (!obj)
        return nullptr;
    I* out = nullptr;
    if (obj->queryInterface(I::iid, reinterpret_cast<void**>(&out)) != kResultOk || !out)
        return nullptr;
    return owned(out);
}

// ---------------------------------------------------------------------------
// IComponentHandler：插件通知宿主参数变化 / 重启请求
// ---------------------------------------------------------------------------
class HostComponentHandler final : public IComponentHandler
{
public:
    std::atomic<uint32_t> refCount{1};
    std::atomic<uint32_t> lastParamId{static_cast<uint32_t>(-1)};
    std::atomic<double> lastParamValue{0.0};
    std::atomic<int32_t> restartRequests{0};

    tresult PLUGIN_API beginEdit(ParamID /*tag*/) SMTG_OVERRIDE { return kResultOk; }
    tresult PLUGIN_API performEdit(ParamID tag, ParamValue value) SMTG_OVERRIDE
    {
        // 插件可能在 UI / 音频线程调用，这里只做原子写，不分配、不加锁。
        lastParamValue.store(value, std::memory_order_relaxed);
        lastParamId.store(static_cast<uint32_t>(tag), std::memory_order_relaxed);
        return kResultOk;
    }
    tresult PLUGIN_API endEdit(ParamID /*tag*/) SMTG_OVERRIDE { return kResultOk; }
    tresult PLUGIN_API restartComponent(int32 flags) SMTG_OVERRIDE
    {
        (void)flags;
        restartRequests.fetch_add(1, std::memory_order_relaxed);
        return kResultOk;
    }

    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) SMTG_OVERRIDE
    {
        if (!obj)
            return kInvalidArgument;
        if (iidEquals(iid, FUnknown::iid) || iidEquals(iid, IComponentHandler::iid))
        {
            *obj = static_cast<IComponentHandler*>(this);
            addRef();
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() SMTG_OVERRIDE { return ++refCount; }
    uint32 PLUGIN_API release() SMTG_OVERRIDE
    {
        uint32 c = --refCount;
        if (c == 0)
            delete this;
        return c;
    }
};

// ---------------------------------------------------------------------------
// IPlugFrame：编辑器 resize 的最小实现（本期不打开编辑器，接口留好）
// ---------------------------------------------------------------------------
class HostPlugFrame final : public IPlugFrame
{
public:
    std::atomic<uint32_t> refCount{1};

    tresult PLUGIN_API resizeView(IPlugView* /*view*/, ViewRect* /*newSize*/) SMTG_OVERRIDE
    {
        return kResultOk;
    }
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) SMTG_OVERRIDE
    {
        if (!obj)
            return kInvalidArgument;
        if (iidEquals(iid, FUnknown::iid) || iidEquals(iid, IPlugFrame::iid))
        {
            *obj = static_cast<IPlugFrame*>(this);
            addRef();
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() SMTG_OVERRIDE { return ++refCount; }
    uint32 PLUGIN_API release() SMTG_OVERRIDE
    {
        uint32 c = --refCount;
        if (c == 0)
            delete this;
        return c;
    }
};

bool findParamById(IEditController* controller, uint32_t id, ParameterInfo* outInfo)
{
    if (!controller)
        return false;
    int32 count = controller->getParameterCount();
    for (int32 i = 0; i < count; ++i)
    {
        ParameterInfo info{};
        if (controller->getParameterInfo(i, info) == kResultOk && info.id == static_cast<ParamID>(id))
        {
            if (outInfo)
                *outInfo = info;
            return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// 实时侧固定容量参数队列（不分配内存）
// ---------------------------------------------------------------------------
struct FixedParamQueue final : IParamValueQueue
{
    ParamID paramId{kNoParamId};
    int32_t pointCount{0};
    int32_t offsets[kMaxParamPoints]{};
    ParamValue values[kMaxParamPoints]{};

    ParamID PLUGIN_API getParameterId() SMTG_OVERRIDE { return paramId; }
    int32 PLUGIN_API getPointCount() SMTG_OVERRIDE { return pointCount; }
    tresult PLUGIN_API getPoint(int32 index, int32& sampleOffset, ParamValue& value) SMTG_OVERRIDE
    {
        if (index < 0 || index >= pointCount)
            return kInvalidArgument;
        sampleOffset = offsets[index];
        value = values[index];
        return kResultOk;
    }
    tresult PLUGIN_API addPoint(int32 sampleOffset, ParamValue value, int32& index) SMTG_OVERRIDE
    {
        if (pointCount >= kMaxParamPoints)
            return kResultFalse;
        index = pointCount;
        offsets[pointCount] = sampleOffset;
        values[pointCount] = value;
        ++pointCount;
        return kResultOk;
    }

    /* 宿主内部对象，不参与引用计数 */
    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) SMTG_OVERRIDE
    {
        if (!obj)
            return kInvalidArgument;
        if (iidEquals(iid, FUnknown::iid) || iidEquals(iid, IParamValueQueue::iid))
        {
            *obj = static_cast<IParamValueQueue*>(this);
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() SMTG_OVERRIDE { return 1; }
    uint32 PLUGIN_API release() SMTG_OVERRIDE { return 1; }
};

struct FixedParameterChanges final : IParameterChanges
{
    FixedParamQueue queues[kMaxParamQueues];
    int32_t used{0};

    int32 PLUGIN_API getParameterCount() SMTG_OVERRIDE { return used; }
    IParamValueQueue* PLUGIN_API getParameterData(int32 index) SMTG_OVERRIDE
    {
        if (index < 0 || index >= used)
            return nullptr;
        return &queues[index];
    }
    IParamValueQueue* PLUGIN_API addParameterData(const ParamID& pid, int32& index) SMTG_OVERRIDE
    {
        for (int32_t i = 0; i < used; ++i)
        {
            if (queues[i].paramId == pid)
            {
                index = i;
                return &queues[i];
            }
        }
        if (used >= kMaxParamQueues)
            return nullptr;
        index = used;
        queues[used].paramId = pid;
        queues[used].pointCount = 0;
        ++used;
        return &queues[used - 1];
    }

    void clear()
    {
        used = 0;
    }

    tresult PLUGIN_API queryInterface(const TUID iid, void** obj) SMTG_OVERRIDE
    {
        if (!obj)
            return kInvalidArgument;
        if (iidEquals(iid, FUnknown::iid) || iidEquals(iid, IParameterChanges::iid))
        {
            *obj = static_cast<IParameterChanges*>(this);
            return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    uint32 PLUGIN_API addRef() SMTG_OVERRIDE { return 1; }
    uint32 PLUGIN_API release() SMTG_OVERRIDE { return 1; }
};

struct PendingParam
{
    uint32_t id{0};
    double value{0.0};
};

struct HostStateHeader
{
    uint32_t magic;
    uint32_t version;
    uint32_t componentSize;
    uint32_t controllerSize;
};

} // namespace

struct AnnieVST3Plugin
{
    VST3::Hosting::Module::Ptr module;
    IPtr<HostApplication> hostApp;
    IPtr<HostComponentHandler> componentHandler;
    IPtr<HostPlugFrame> plugFrame;

    /* 原生编辑器状态（仅主线程；view 为手动引用计数，由 annie_vst3_editor.mm 管理） */
    Steinberg::IPlugView* editorView{nullptr};
    void* editorParent{nullptr};
    int32_t editorWidth{0};
    int32_t editorHeight{0};

    IPtr<IComponent> component;
    IPtr<IAudioProcessor> processor;
    IPtr<IEditController> controller;
    IPtr<IConnectionPoint> connection;
    IPtr<IConnectionPoint> controllerConnection;
    bool controllerIsComponent{false};

    VST3::Hosting::ClassInfo classInfo;
    VST3::Hosting::FactoryInfo factoryInfo;
    std::string bundlePath;
    ParamID bypassParamId{kNoParamId};

    double sampleRate{0.0};
    int32_t maxBlock{0};
    bool prepared{false};
    bool hostBypass{false};

    /* 实时 preallocated 数据 */
    float* silenceBuffer[2]{nullptr, nullptr};
    Sample32* inputPtrs[2]{nullptr, nullptr};
    Sample32* outputPtrs[2]{nullptr, nullptr};
    AudioBusBuffers inputBus{};
    AudioBusBuffers outputBus{};
    ProcessData processData{};
    ProcessContext processContext{};
    FixedParameterChanges paramChanges;

    /* 控制线程 -> 实时线程 参数 SPSC 队列 */
    PendingParam pending[kMaxPendingParams]{};
    std::atomic<uint32_t> pendingWrite{0};
    std::atomic<uint32_t> pendingRead{0};

    std::mutex controlMutex;

    ~AnnieVST3Plugin()
    {
        destroyResources();
    }

    void destroyResources()
    {
        prepared = false;
        if (silenceBuffer[0])
            free(silenceBuffer[0]);
        if (silenceBuffer[1])
            free(silenceBuffer[1]);
        silenceBuffer[0] = silenceBuffer[1] = nullptr;
    }
};

namespace {

std::filesystem::path expandTilde(const std::string& raw)
{
    if (!raw.empty() && raw[0] == '~')
    {
        const char* home = getenv("HOME");
        if (home)
            return std::filesystem::path(home) / raw.substr(raw.size() > 1 && raw[1] == '/' ? 2 : 1);
    }
    return std::filesystem::path(raw);
}

void fillInfoFromClass(const VST3::Hosting::ClassInfo& ci,
                       const VST3::Hosting::FactoryInfo& fi,
                       const std::string& path,
                       AnnieVST3PluginInfo* out)
{
    memset(out, 0, sizeof(*out));
    copyStr(out->name, sizeof(out->name), ci.name());
    copyStr(out->vendor, sizeof(out->vendor), ci.vendor().empty() ? fi.vendor() : ci.vendor());
    copyStr(out->version, sizeof(out->version), ci.version());
    copyStr(out->category, sizeof(out->category), ci.category());
    copyStr(out->path, sizeof(out->path), path);
    copyStr(out->class_id, sizeof(out->class_id), ci.ID().toString(false));
    out->audio_inputs = -1;
    out->audio_outputs = -1;
    out->has_editor = -1;
}

void scanDirectory(const std::filesystem::path& root,
                   int depth,
                   AnnieVST3PluginInfo* out,
                   int32_t capacity,
                   int32_t* total)
{
    if (depth > 4)
        return;
    std::error_code ec;
    std::filesystem::directory_iterator it(root, std::filesystem::directory_options::skip_permission_denied, ec);
    if (ec)
        return;
    for (const auto& entry : it)
    {
        std::error_code entryEc;
        const auto& p = entry.path();
        if (entry.is_directory(entryEc) && p.extension() == ".vst3")
        {
            std::string err;
            auto mod = VST3::Hosting::Module::create(p.string(), err);
            if (!mod)
                continue;
            const auto& factory = mod->getFactory();
            const auto infos = factory.classInfos();
            const auto factoryInfo = factory.info();
            for (const auto& ci : infos)
            {
                if (ci.category() != kVstAudioEffectClass)
                    continue;
                if (out && *total < capacity)
                    fillInfoFromClass(ci, factoryInfo, p.string(), &out[*total]);
                ++(*total);
            }
            continue;
        }
        if (entry.is_directory(entryEc))
            scanDirectory(p, depth + 1, out, capacity, total);
    }
}

int32_t hexValue(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return -1;
}

bool parseClassId(const char* hex, VST3::UID& out)
{
    if (!hex)
        return false;
    size_t len = strlen(hex);
    if (len != 32)
        return false;
    VST3::UID::TUID raw{};
    for (size_t i = 0; i < 16; ++i)
    {
        int hi = hexValue(hex[i * 2]);
        int lo = hexValue(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0)
            return false;
        reinterpret_cast<uint8_t*>(raw)[i] = static_cast<uint8_t>((hi << 4) | lo);
    }
    out = VST3::UID::fromTUID(raw);
    return true;
}

std::string paramString(const TChar* s, uint32_t max)
{
    if (!s)
        return std::string();
    return VST3::StringConvert::convert(s, max);
}



} // namespace

/* ========================================================================== */
/* 扫描                                                                        */
/* ========================================================================== */

extern "C" int32_t annie_vst3_default_dirs(char* buf, int32_t cap)
{
    const char* home = getenv("HOME");
    std::string dirs = "/Library/Audio/Plug-Ins/VST3\n";
    if (home && *home)
    {
        dirs += home;
        dirs += "/Library/Audio/Plug-Ins/VST3\n";
    }
    int32_t need = static_cast<int32_t>(dirs.size());
    if (!buf || cap <= need)
    {
        setError("default dirs buffer too small: need %d", need + 1);
        return kAnnieVST3BufferTooSmall;
    }
    memcpy(buf, dirs.data(), dirs.size());
    buf[dirs.size()] = '\0';
    return need;
}

extern "C" int32_t annie_vst3_scan(const char* directory,
                                   AnnieVST3PluginInfo* out,
                                   int32_t capacity,
                                   int32_t* out_count)
{
    if (!directory || !out_count)
    {
        setError("scan: directory/out_count is null");
        return kAnnieVST3InvalidArgument;
    }
    if (capacity < 0 || (capacity > 0 && !out))
    {
        setError("scan: invalid output buffer");
        return kAnnieVST3InvalidArgument;
    }
    try
    {
        *out_count = 0;
        std::filesystem::path root = expandTilde(directory);
        std::error_code ec;
        if (!std::filesystem::is_directory(root, ec))
        {
            setError("scan: not a directory: %s", root.string().c_str());
            return kAnnieVST3NotFound;
        }
        scanDirectory(root, 0, out, capacity, out_count);
        clearError();
        return kAnnieVST3OK;
    }
    catch (const std::exception& e)
    {
        setError("scan failed: %s", e.what());
        return kAnnieVST3Error;
    }
}

/* ========================================================================== */
/* 加载 / 卸载                                                                 */
/* ========================================================================== */

extern "C" AnnieVST3Plugin* annie_vst3_load(const char* bundle_path,
                                            const char* class_id_hex,
                                            char* err,
                                            int32_t err_cap)
{
    auto fail = [&](const char* msg) -> AnnieVST3Plugin* {
        setError("%s", msg);
        if (err && err_cap > 0)
            copyStr(err, static_cast<size_t>(err_cap), msg);
        return nullptr;
    };

    if (!bundle_path || !*bundle_path)
    {
        setError("load: bundle path is empty");
        if (err && err_cap > 0)
            copyStr(err, static_cast<size_t>(err_cap), "load: bundle path is empty");
        return nullptr;
    }

    try
    {
        std::string moduleError;
        auto module = VST3::Hosting::Module::create(bundle_path, moduleError);
        if (!module)
        {
            std::string msg = "无法加载 VST3 bundle: " + moduleError;
            return fail(msg.c_str());
        }

        VST3::UID wanted;
        bool hasWanted = false;
        if (class_id_hex && *class_id_hex)
        {
            if (!parseClassId(class_id_hex, wanted))
                return fail("class id 格式错误（需要 32 位十六进制）");
            hasWanted = true;
        }

        const auto& factory = module->getFactory();
        const auto classInfos = factory.classInfos();
        const VST3::Hosting::ClassInfo* found = nullptr;
        for (const auto& ci : classInfos)
        {
            if (ci.category() != kVstAudioEffectClass)
                continue;
            if (hasWanted && !(ci.ID() == wanted))
                continue;
            found = &ci;
            break;
        }
        if (!found)
            return fail("bundle 内没有匹配的 VST3 音频效果类");

        auto plugin = new AnnieVST3Plugin();
        plugin->module = module;
        plugin->bundlePath = bundle_path;
        plugin->classInfo = *found;
        plugin->factoryInfo = factory.info();

        plugin->component = factory.createInstance<IComponent>(found->ID());
        if (!plugin->component)
        {
            delete plugin;
            return fail("createInstance(IComponent) 失败");
        }

        plugin->processor = queryInterface<IAudioProcessor>(plugin->component.get());
        if (!plugin->processor)
        {
            delete plugin;
            return fail("插件没有 IAudioProcessor（不是效果器？）");
        }

        auto sameController = queryInterface<IEditController>(plugin->component.get());
        if (sameController)
        {
            plugin->controller = sameController;
            plugin->controllerIsComponent = true;
        }
        else
        {
            TUID controllerId{};
            if (plugin->component->getControllerClassId(controllerId) != kResultOk)
            {
                delete plugin;
                return fail("插件没有 controller，且不是单组件插件");
            }
            plugin->controller = factory.createInstance<IEditController>(VST3::UID::fromTUID(controllerId));
            if (!plugin->controller)
            {
                delete plugin;
                return fail("createInstance(IEditController) 失败");
            }
        }

        plugin->hostApp = owned(new HostApplication());
        plugin->componentHandler = owned(new HostComponentHandler());
        plugin->plugFrame = owned(new HostPlugFrame());

        tresult r = plugin->component->initialize(plugin->hostApp.get());
        if (r != kResultOk && r != kResultTrue)
        {
            delete plugin;
            return fail("IComponent::initialize 失败");
        }
        if (!plugin->controllerIsComponent)
        {
            r = plugin->controller->initialize(plugin->hostApp.get());
            if (r != kResultOk && r != kResultTrue)
            {
                plugin->component->terminate();
                delete plugin;
                return fail("IEditController::initialize 失败");
            }
            plugin->connection = queryInterface<IConnectionPoint>(plugin->component.get());
            plugin->controllerConnection =
                queryInterface<IConnectionPoint>(plugin->controller.get());
            if (plugin->connection && plugin->controllerConnection)
                plugin->connection->connect(plugin->controllerConnection.get());
        }
        plugin->controller->setComponentHandler(plugin->componentHandler.get());

        // 记录 bypass 参数 id
        int32 paramCount = plugin->controller->getParameterCount();
        for (int32 i = 0; i < paramCount; ++i)
        {
            ParameterInfo info{};
            if (plugin->controller->getParameterInfo(i, info) == kResultOk &&
                (info.flags & ParameterInfo::kIsBypass) != 0)
            {
                plugin->bypassParamId = info.id;
                break;
            }
        }

        clearError();
        if (err && err_cap > 0)
            err[0] = '\0';
        return plugin;
    }
    catch (const std::exception& e)
    {
        std::string msg = std::string("加载异常: ") + e.what();
        return fail(msg.c_str());
    }
}

extern "C" int32_t annie_vst3_release(AnnieVST3Plugin* plugin)
{
    if (!plugin)
        return kAnnieVST3InvalidArgument;
    std::lock_guard<std::mutex> lock(plugin->controlMutex);
    if (plugin->prepared)
    {
        plugin->processor->setProcessing(false);
        plugin->component->setActive(false);
        plugin->prepared = false;
    }
    return kAnnieVST3OK;
}

extern "C" void annie_vst3_destroy(AnnieVST3Plugin* plugin)
{
    if (!plugin)
        return;
    {
        std::lock_guard<std::mutex> lock(plugin->controlMutex);
        if (plugin->prepared)
        {
            plugin->processor->setProcessing(false);
            plugin->component->setActive(false);
            plugin->prepared = false;
        }
        annie_vst3_editor_teardown_locked(plugin);
        if (plugin->controller && !plugin->controllerIsComponent)
            plugin->controller->setComponentHandler(nullptr);
        if (plugin->connection && plugin->controllerConnection && !plugin->controllerIsComponent)
            plugin->connection->disconnect(plugin->controllerConnection.get());
        if (plugin->controller && plugin->controllerIsComponent)
            plugin->controller->setComponentHandler(nullptr);
        if (plugin->component)
            plugin->component->terminate();
        if (plugin->controller && !plugin->controllerIsComponent)
            plugin->controller->terminate();

        plugin->connection = nullptr;
        plugin->controllerConnection = nullptr;
        plugin->processor = nullptr;
        plugin->controller = nullptr;
        plugin->component = nullptr;
        plugin->componentHandler = nullptr;
        plugin->plugFrame = nullptr;
        plugin->hostApp = nullptr;
        plugin->destroyResources();
        plugin->module.reset();
    }
    delete plugin;
}

extern "C" int32_t annie_vst3_plugin_info(const AnnieVST3Plugin* plugin,
                                          AnnieVST3PluginInfo* out_info)
{
    if (!plugin || !out_info)
        return kAnnieVST3InvalidArgument;
    fillInfoFromClass(plugin->classInfo, plugin->factoryInfo, plugin->bundlePath, out_info);

    auto comp = const_cast<AnnieVST3Plugin*>(plugin)->component;
    if (comp)
    {
        int32 ins = comp->getBusCount(kAudio, kInput);
        int32 outs = comp->getBusCount(kAudio, kOutput);
        if (ins > 0)
        {
            BusInfo bi{};
            if (comp->getBusInfo(kAudio, kInput, 0, bi) == kResultOk)
                out_info->audio_inputs = bi.channelCount;
        }
        if (outs > 0)
        {
            BusInfo bi{};
            if (comp->getBusInfo(kAudio, kOutput, 0, bi) == kResultOk)
                out_info->audio_outputs = bi.channelCount;
        }
    }
    out_info->has_editor = -1;
    return kAnnieVST3OK;
}

/* ========================================================================== */
/* prepare / process                                                           */
/* ========================================================================== */

extern "C" int32_t annie_vst3_prepare(AnnieVST3Plugin* plugin,
                                      double sample_rate,
                                      int32_t max_block)
{
    if (!plugin || !plugin->component || !plugin->processor)
        return kAnnieVST3InvalidArgument;
    if (sample_rate <= 0.0 || max_block <= 0)
    {
        setError("prepare: sampleRate/maxBlock 必须 > 0");
        return kAnnieVST3InvalidArgument;
    }

    std::lock_guard<std::mutex> lock(plugin->controlMutex);
    try
    {
        if (plugin->prepared)
        {
            plugin->processor->setProcessing(false);
            plugin->component->setActive(false);
            plugin->prepared = false;
        }

        IComponent* comp = plugin->component.get();

        // 只保留主 bus；侧链 bus 全部关闭，避免宿主没喂数据导致插件读空指针。
        int32 inBuses = comp->getBusCount(kAudio, kInput);
        int32 outBuses = comp->getBusCount(kAudio, kOutput);
        if (inBuses < 1 || outBuses < 1)
        {
            setError("prepare: 插件没有音频输入/输出 bus");
            return kAnnieVST3Unsupported;
        }
        for (int32 i = 1; i < inBuses; ++i)
            comp->activateBus(kAudio, kInput, i, false);
        for (int32 i = 1; i < outBuses; ++i)
            comp->activateBus(kAudio, kOutput, i, false);

        SpeakerArrangement inArr[1] = {SpeakerArr::kStereo};
        SpeakerArrangement outArr[1] = {SpeakerArr::kStereo};
        (void)plugin->processor->setBusArrangements(inArr, 1, outArr, 1);

        BusInfo inInfo{};
        BusInfo outInfo{};
        if (comp->getBusInfo(kAudio, kInput, 0, inInfo) != kResultOk ||
            comp->getBusInfo(kAudio, kOutput, 0, outInfo) != kResultOk)
        {
            setError("prepare: 读取 bus 信息失败");
            return kAnnieVST3Error;
        }
        if (inInfo.channelCount != kHostChannels || outInfo.channelCount != kHostChannels)
        {
            setError("prepare: 仅支持 2 in / 2 out，插件实际为 %d in / %d out",
                     (int)inInfo.channelCount, (int)outInfo.channelCount);
            return kAnnieVST3Unsupported;
        }

        ProcessSetup setup{};
        setup.processMode = kRealtime;
        setup.symbolicSampleSize = kSample32;
        setup.maxSamplesPerBlock = max_block;
        setup.sampleRate = sample_rate;
        tresult r = plugin->processor->setupProcessing(setup);
        if (r != kResultOk && r != kResultTrue)
        {
            setError("prepare: setupProcessing 失败 (0x%x)", (unsigned)r);
            return kAnnieVST3Error;
        }

        r = comp->setActive(true);
        if (r != kResultOk && r != kResultTrue)
        {
            setError("prepare: setActive(true) 失败 (0x%x)", (unsigned)r);
            return kAnnieVST3Error;
        }
        r = plugin->processor->setProcessing(true);
        if (r != kResultOk && r != kResultTrue && r != kNotImplemented)
        {
            comp->setActive(false);
            setError("prepare: setProcessing(true) 失败 (0x%x)", (unsigned)r);
            return kAnnieVST3Error;
        }

        plugin->destroyResources();
        plugin->silenceBuffer[0] = static_cast<float*>(calloc(static_cast<size_t>(max_block), sizeof(float)));
        plugin->silenceBuffer[1] = static_cast<float*>(calloc(static_cast<size_t>(max_block), sizeof(float)));
        if (!plugin->silenceBuffer[0] || !plugin->silenceBuffer[1])
        {
            plugin->processor->setProcessing(false);
            comp->setActive(false);
            plugin->destroyResources();
            setError("prepare: 静音缓冲分配失败");
            return kAnnieVST3Error;
        }

        plugin->sampleRate = sample_rate;
        plugin->maxBlock = max_block;

        plugin->inputBus = AudioBusBuffers();
        plugin->inputBus.numChannels = kHostChannels;
        plugin->inputBus.channelBuffers32 = plugin->inputPtrs;
        plugin->outputBus = AudioBusBuffers();
        plugin->outputBus.numChannels = kHostChannels;
        plugin->outputBus.channelBuffers32 = plugin->outputPtrs;

        plugin->processData = ProcessData();
        plugin->processData.processMode = kRealtime;
        plugin->processData.symbolicSampleSize = kSample32;
        plugin->processData.numInputs = 1;
        plugin->processData.inputs = &plugin->inputBus;
        plugin->processData.numOutputs = 1;
        plugin->processData.outputs = &plugin->outputBus;
        plugin->processData.inputParameterChanges = &plugin->paramChanges;
        plugin->processData.outputParameterChanges = nullptr;
        plugin->processData.inputEvents = nullptr;
        plugin->processData.outputEvents = nullptr;
        plugin->processData.processContext = &plugin->processContext;

        plugin->processContext = ProcessContext();
        plugin->processContext.state = ProcessContext::kPlaying | ProcessContext::kContTimeValid;
        plugin->processContext.sampleRate = sample_rate;
        plugin->processContext.projectTimeSamples = 0;
        plugin->processContext.continousTimeSamples = 0;

        // 不重置 pending 队列：prepare 之前 set_param 的值应该在首块送到 processor。
        plugin->hostBypass = false;

        plugin->prepared = true;
        clearError();
        return kAnnieVST3OK;
    }
    catch (const std::exception& e)
    {
        setError("prepare 异常: %s", e.what());
        return kAnnieVST3Error;
    }
}

extern "C" int32_t annie_vst3_process(AnnieVST3Plugin* plugin,
                                      const float* const* in,
                                      float* const* out,
                                      int32_t frames)
{
    if (!plugin || !out || frames < 0)
        return kAnnieVST3InvalidArgument;
    if (!plugin->prepared)
        return kAnnieVST3NotPrepared;
    if (frames > plugin->maxBlock)
        return kAnnieVST3TooManyFrames;
    if (frames == 0)
        return kAnnieVST3OK;

    try
    {
        // 宿主级旁通：插件没有 bypass 参数时直接干声直通
        if (plugin->hostBypass && plugin->bypassParamId == kNoParamId)
        {
            for (int32_t ch = 0; ch < kHostChannels; ++ch)
            {
                if (in && in[ch])
                    memmove(out[ch], in[ch], static_cast<size_t>(frames) * sizeof(float));
                else
                    memset(out[ch], 0, static_cast<size_t>(frames) * sizeof(float));
            }
            return kAnnieVST3OK;
        }

        // 消费控制线程排队的参数变更（固定容量，不分配）
        plugin->paramChanges.clear();
        uint32_t read = plugin->pendingRead.load(std::memory_order_acquire);
        uint32_t write = plugin->pendingWrite.load(std::memory_order_acquire);
        while (read != write)
        {
            const PendingParam& pp = plugin->pending[read % kMaxPendingParams];
            int32_t index = 0;
            IParamValueQueue* queue = plugin->paramChanges.addParameterData(pp.id, index);
            if (queue)
            {
                int32_t pointIndex = 0;
                queue->addPoint(0, pp.value, pointIndex);
            }
            ++read;
        }
        plugin->pendingRead.store(read, std::memory_order_release);
        plugin->processData.inputParameterChanges =
            (plugin->paramChanges.getParameterCount() > 0) ? &plugin->paramChanges : nullptr;

        if (in)
        {
            plugin->inputPtrs[0] = const_cast<Sample32*>(in[0]);
            plugin->inputPtrs[1] = const_cast<Sample32*>(in[1]);
            plugin->inputBus.silenceFlags = 0;
        }
        else
        {
            plugin->inputPtrs[0] = plugin->silenceBuffer[0];
            plugin->inputPtrs[1] = plugin->silenceBuffer[1];
            plugin->inputBus.silenceFlags = 3;
        }
        plugin->outputPtrs[0] = out[0];
        plugin->outputPtrs[1] = out[1];
        plugin->outputBus.silenceFlags = 0;

        plugin->processData.numSamples = frames;
        plugin->processContext.projectTimeSamples += frames;
        plugin->processContext.continousTimeSamples += frames;

        tresult r = plugin->processor->process(plugin->processData);
        if (r == kResultOk || r == kResultTrue)
            return kAnnieVST3OK;
        return kAnnieVST3Error;
    }
    catch (...)
    {
        // 正常路径不抛异常；真正发生内存分配失败等 EXTREME 情况时禁止异常穿透 C ABI
        return kAnnieVST3Error;
    }
}

extern "C" int32_t annie_vst3_process_stereo(AnnieVST3Plugin* plugin,
                                             const float* inL,
                                             const float* inR,
                                             float* outL,
                                             float* outR,
                                             int32_t frames)
{
    if (!outL || !outR)
        return kAnnieVST3InvalidArgument;
    float* out[2] = {outL, outR};
    if (!inL || !inR)
        return annie_vst3_process(plugin, nullptr, out, frames);
    const float* in[2] = {inL, inR};
    return annie_vst3_process(plugin, in, out, frames);
}

/* ========================================================================== */
/* 参数                                                                        */
/* ========================================================================== */

extern "C" int32_t annie_vst3_param_count(const AnnieVST3Plugin* plugin)
{
    if (!plugin || !plugin->controller)
        return kAnnieVST3InvalidArgument;
    return plugin->controller->getParameterCount();
}

extern "C" int32_t annie_vst3_param_info(const AnnieVST3Plugin* plugin,
                                         int32_t index,
                                         AnnieVST3ParamInfo* out_info)
{
    if (!plugin || !plugin->controller || !out_info || index < 0)
        return kAnnieVST3InvalidArgument;
    ParameterInfo info{};
    if (plugin->controller->getParameterInfo(index, info) != kResultOk)
        return kAnnieVST3NotFound;

    memset(out_info, 0, sizeof(*out_info));
    out_info->id = info.id;
    copyStr(out_info->title, sizeof(out_info->title), paramString(info.title, 128));
    copyStr(out_info->short_title, sizeof(out_info->short_title),
            paramString(info.shortTitle, 128));
    copyStr(out_info->units, sizeof(out_info->units), paramString(info.units, 128));
    out_info->default_normalized = info.defaultNormalizedValue;
    out_info->step_count = info.stepCount;
    out_info->flags = info.flags;
    out_info->is_bypass = (info.flags & ParameterInfo::kIsBypass) ? 1 : 0;
    out_info->is_read_only = (info.flags & ParameterInfo::kIsReadOnly) ? 1 : 0;
    return kAnnieVST3OK;
}

extern "C" double annie_vst3_get_param(const AnnieVST3Plugin* plugin, uint32_t id)
{
    if (!plugin || !plugin->controller)
        return -1.0;
    if (!findParamById(plugin->controller.get(), id, nullptr))
        return -1.0;
    return plugin->controller->getParamNormalized(static_cast<ParamID>(id));
}

extern "C" int32_t annie_vst3_set_param(AnnieVST3Plugin* plugin,
                                        uint32_t id,
                                        double normalized)
{
    if (!plugin || !plugin->controller)
        return kAnnieVST3InvalidArgument;
    if (!(normalized >= 0.0))
        normalized = 0.0;
    if (normalized > 1.0)
        normalized = 1.0;

    std::lock_guard<std::mutex> lock(plugin->controlMutex);
    if (!findParamById(plugin->controller.get(), id, nullptr))
    {
        setError("set_param: 参数 id %u 不存在", (unsigned)id);
        return kAnnieVST3NotFound;
    }
    plugin->controller->setParamNormalized(static_cast<ParamID>(id), normalized);

    uint32_t w = plugin->pendingWrite.load(std::memory_order_relaxed);
    uint32_t r = plugin->pendingRead.load(std::memory_order_acquire);
    if (w - r < static_cast<uint32_t>(kMaxPendingParams))
    {
        plugin->pending[w % kMaxPendingParams] = {id, normalized};
        plugin->pendingWrite.store(w + 1, std::memory_order_release);
    }
    else
    {
        // 实时线程没来得及消费，丢弃最旧的值：下一次 process 会读控制器里的最新值
        setError("set_param: 参数队列已满，丢弃本次变更");
        return kAnnieVST3Error;
    }
    return kAnnieVST3OK;
}

/* ========================================================================== */
/* state                                                                      */
/* ========================================================================== */

extern "C" int32_t annie_vst3_get_state(const AnnieVST3Plugin* plugin,
                                        void** data,
                                        int32_t* size)
{
    if (!plugin || !data || !size)
        return kAnnieVST3InvalidArgument;
    *data = nullptr;
    *size = 0;

    std::lock_guard<std::mutex> lock(const_cast<AnnieVST3Plugin*>(plugin)->controlMutex);
    try
    {
        MemoryStream componentStream;
        tresult r = plugin->component->getState(&componentStream);
        if (r != kResultOk && r != kResultTrue)
            return kAnnieVST3Error;

        MemoryStream controllerStream;
        if (!plugin->controllerIsComponent)
        {
            r = plugin->controller->getState(&controllerStream);
            if (r != kResultOk && r != kResultTrue)
                return kAnnieVST3Error;
        }

        uint32_t compSize = static_cast<uint32_t>(componentStream.getSize());
        uint32_t ctrlSize = static_cast<uint32_t>(controllerStream.getSize());
        HostStateHeader header{kStateMagic, kStateVersion, compSize, ctrlSize};
        size_t total = sizeof(header) + compSize + ctrlSize;
        if (total > 64u * 1024u * 1024u)
            return kAnnieVST3StateError;

        char* buf = static_cast<char*>(malloc(total));
        if (!buf)
            return kAnnieVST3Error;
        memcpy(buf, &header, sizeof(header));
        if (compSize)
            memcpy(buf + sizeof(header), componentStream.getData(), compSize);
        if (ctrlSize)
            memcpy(buf + sizeof(header) + compSize, controllerStream.getData(), ctrlSize);

        *data = buf;
        *size = static_cast<int32_t>(total);
        return kAnnieVST3OK;
    }
    catch (const std::exception& e)
    {
        setError("get_state 异常: %s", e.what());
        return kAnnieVST3StateError;
    }
}

extern "C" void annie_vst3_free(void* ptr)
{
    free(ptr);
}

extern "C" int32_t annie_vst3_set_state(AnnieVST3Plugin* plugin,
                                        const void* data,
                                        int32_t size)
{
    if (!plugin || !data || size <= 0)
        return kAnnieVST3InvalidArgument;
    if (size < static_cast<int32_t>(sizeof(HostStateHeader)))
        return kAnnieVST3StateError;

    std::lock_guard<std::mutex> lock(plugin->controlMutex);
    try
    {
        HostStateHeader header{};
        memcpy(&header, data, sizeof(header));
        if (header.magic != kStateMagic || header.version != kStateVersion)
        {
            setError("set_state: 状态格式不匹配");
            return kAnnieVST3StateError;
        }
        const int32_t expected = static_cast<int32_t>(sizeof(header)) +
                                 static_cast<int32_t>(header.componentSize) +
                                 static_cast<int32_t>(header.controllerSize);
        if (expected != size)
        {
            setError("set_state: 状态长度不匹配（header=%d, actual=%d）", expected, size);
            return kAnnieVST3StateError;
        }

        const char* p = static_cast<const char*>(data) + sizeof(header);
        if (header.componentSize)
        {
            MemoryStream stream(const_cast<char*>(p), header.componentSize);
            tresult r = plugin->component->setState(&stream);
            if (r != kResultOk && r != kResultTrue)
            {
                setError("set_state: IComponent::setState 失败");
                return kAnnieVST3StateError;
            }
            if (!plugin->controllerIsComponent)
            {
                stream.seek(0, IBStream::kIBSeekSet, nullptr);
                plugin->controller->setComponentState(&stream);
            }
        }
        if (header.controllerSize && !plugin->controllerIsComponent)
        {
            MemoryStream stream(const_cast<char*>(p + header.componentSize), header.controllerSize);
            tresult r = plugin->controller->setState(&stream);
            if (r != kResultOk && r != kResultTrue)
            {
                setError("set_state: IEditController::setState 失败");
                return kAnnieVST3StateError;
            }
        }
        clearError();
        return kAnnieVST3OK;
    }
    catch (const std::exception& e)
    {
        setError("set_state 异常: %s", e.what());
        return kAnnieVST3StateError;
    }
}

/* ========================================================================== */
/* 旁通 / 错误                                                                 */
/* ========================================================================== */

extern "C" int32_t annie_vst3_set_bypass(AnnieVST3Plugin* plugin, int32_t bypass)
{
    if (!plugin)
        return kAnnieVST3InvalidArgument;
    std::lock_guard<std::mutex> lock(plugin->controlMutex);
    if (plugin->bypassParamId != kNoParamId)
    {
        plugin->controller->setParamNormalized(plugin->bypassParamId, bypass ? 1.0 : 0.0);
        uint32_t w = plugin->pendingWrite.load(std::memory_order_relaxed);
        uint32_t r = plugin->pendingRead.load(std::memory_order_acquire);
        if (w - r < static_cast<uint32_t>(kMaxPendingParams))
        {
            plugin->pending[w % kMaxPendingParams] = {plugin->bypassParamId, bypass ? 1.0 : 0.0};
            plugin->pendingWrite.store(w + 1, std::memory_order_release);
        }
        return 1;
    }
    plugin->hostBypass = bypass != 0;
    return 0;
}

extern "C" int32_t annie_vst3_get_latency(const AnnieVST3Plugin* plugin)
{
    if (!plugin || !plugin->processor)
        return -1;
    uint32 latency = plugin->processor->getLatencySamples();
    if (latency > static_cast<uint32>(INT32_MAX))
        return INT32_MAX;
    return static_cast<int32_t>(latency);
}

/* ========================================================================== */
/* 内部访问器（annie_vst3_editor.mm 使用）                                      */
/* ========================================================================== */

std::mutex& annie_vst3_internal_mutex(AnnieVST3Plugin* plugin)
{
    return plugin->controlMutex;
}

IEditController* annie_vst3_internal_controller(AnnieVST3Plugin* plugin)
{
    return plugin ? plugin->controller.get() : nullptr;
}

IPlugFrame* annie_vst3_internal_plugframe(AnnieVST3Plugin* plugin)
{
    return plugin ? plugin->plugFrame.get() : nullptr;
}

void annie_vst3_internal_set_editor(AnnieVST3Plugin* plugin,
                                    IPlugView* view,
                                    void* parent,
                                    int32_t width,
                                    int32_t height)
{
    if (!plugin)
        return;
    plugin->editorView = view;
    plugin->editorParent = parent;
    plugin->editorWidth = width;
    plugin->editorHeight = height;
}

void annie_vst3_internal_get_editor(AnnieVST3Plugin* plugin,
                                    IPlugView** view,
                                    void** parent,
                                    int32_t* width,
                                    int32_t* height)
{
    if (view)
        *view = plugin ? plugin->editorView : nullptr;
    if (parent)
        *parent = plugin ? plugin->editorParent : nullptr;
    if (width)
        *width = plugin ? plugin->editorWidth : 0;
    if (height)
        *height = plugin ? plugin->editorHeight : 0;
}

void annie_vst3_internal_set_error(const char* message)
{
    setError("%s", message ? message : "");
}

void annie_vst3_internal_clear_editor(AnnieVST3Plugin* plugin)
{
    if (!plugin)
        return;
    plugin->editorView = nullptr;
    plugin->editorParent = nullptr;
    plugin->editorWidth = 0;
    plugin->editorHeight = 0;
}

extern "C" const char* annie_vst3_last_error(void)
{
    return tlsError;
}
