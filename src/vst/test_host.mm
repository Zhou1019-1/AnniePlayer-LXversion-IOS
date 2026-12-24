// Annie Player Lite - VST3 宿主自测 CLI
//
// 用法：
//   ./annie-vst3-host --scan [目录...]
//   ./annie-vst3-host --plugin /path/to/plugin.vst3 [--class-id HEX]
//   ./annie-vst3-host --self-test [--plugin ...]
//
// 退出码：0 = 全部 PASS；1 = 有 FAIL；2 = 用法/加载失败。
//
// --plugin 模式会完整跑：
//   scan → load → pluginInfo → params → prepare → process(正弦) →
//   process(静音) → setParam/getParam → getState/setState → bypass → release → unload
// 如果是 Annie Test Gain，则额外校验精确增益（0.25）与 bypass 直通。

#import <Cocoa/Cocoa.h>

#include "annie_vst3.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

int gPass = 0;
int gFail = 0;

void check(bool ok, const char* what, const char* detail = nullptr)
{
    if (ok)
    {
        ++gPass;
        printf("[PASS] %s\n", what);
    }
    else
    {
        ++gFail;
        if (detail && *detail)
            printf("[FAIL] %s  (%s)\n", what, detail);
        else
            printf("[FAIL] %s\n", what);
    }
    fflush(stdout);
}

bool allFinite(const float* const* out, int channels, int frames)
{
    for (int ch = 0; ch < channels; ++ch)
        for (int i = 0; i < frames; ++i)
            if (!std::isfinite(out[ch][i]))
                return false;
    return true;
}

double rms(const float* p, int n)
{
    double sum = 0.0;
    for (int i = 0; i < n; ++i)
        sum += static_cast<double>(p[i]) * p[i];
    return std::sqrt(sum / (n > 0 ? n : 1));
}

bool isTestGain(const AnnieVST3PluginInfo& info)
{
    return std::strstr(info.name, "Annie Test Gain") != nullptr;
}

int findGainParam(AnnieVST3Plugin* plugin)
{
    int count = annie_vst3_param_count(plugin);
    for (int i = 0; i < count; ++i)
    {
        AnnieVST3ParamInfo pi{};
        if (annie_vst3_param_info(plugin, i, &pi) != kAnnieVST3OK)
            continue;
        if (pi.is_read_only)
            continue;
        if (std::strcmp(pi.title, "Gain") == 0)
            return i;
    }
    for (int i = 0; i < count; ++i)
    {
        AnnieVST3ParamInfo pi{};
        if (annie_vst3_param_info(plugin, i, &pi) == kAnnieVST3OK && !pi.is_read_only &&
            !pi.is_bypass)
            return i;
    }
    return -1;
}

void printPluginInfo(const AnnieVST3PluginInfo& info)
{
    printf("  name      : %s\n", info.name);
    printf("  vendor    : %s\n", info.vendor);
    printf("  version   : %s\n", info.version);
    printf("  category  : %s\n", info.category);
    printf("  class id  : %s\n", info.class_id);
    printf("  path      : %s\n", info.path);
    printf("  channels  : %d in / %d out\n", info.audio_inputs, info.audio_outputs);
}

void testEditor(AnnieVST3Plugin* plugin, bool expectEditor)
{
    NSView* parent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
    int32_t width = 0;
    int32_t height = 0;
    int32_t rc = annie_vst3_open_editor(plugin, (__bridge void*)parent, &width, &height);

    if (!expectEditor)
    {
        check(rc == kAnnieVST3Unsupported, "无编辑器插件 open_editor 返回 Unsupported");
        return;
    }

    check(rc == kAnnieVST3OK, "open_editor", annie_vst3_last_error());
    check(width == 320 && height == 120, "编辑器尺寸 == 320x120");
    check(parent.subviews.count == 1, "插件 NSView 已 attach 到 parent");

    int32_t w2 = 0;
    int32_t h2 = 0;
    rc = annie_vst3_open_editor(plugin, (__bridge void*)parent, &w2, &h2);
    check(rc == kAnnieVST3OK && w2 == width && h2 == height && parent.subviews.count == 1,
          "重复 open_editor 幂等");

    check(annie_vst3_close_editor(plugin) == kAnnieVST3OK, "close_editor");
    check(parent.subviews.count == 0, "close 后 NSView 已从 parent 移除");

    // 关闭后重新打开（验证 createView 可以重复创建）
    rc = annie_vst3_open_editor(plugin, (__bridge void*)parent, &w2, &h2);
    check(rc == kAnnieVST3OK && parent.subviews.count == 1, "close 后可重新 open");
    check(annie_vst3_close_editor(plugin) == kAnnieVST3OK, "再次 close_editor");
}

int scanDirs(const std::vector<std::string>& dirs)
{
    int total = 0;
    for (const auto& dir : dirs)
    {
        int32_t count = 0;
        int32_t rc = annie_vst3_scan(dir.c_str(), nullptr, 0, &count);
        if (rc != kAnnieVST3OK)
        {
            printf("[skip] %s: %s\n", dir.c_str(), annie_vst3_last_error());
            continue;
        }
        std::vector<AnnieVST3PluginInfo> infos(static_cast<size_t>(count));
        rc = annie_vst3_scan(dir.c_str(), infos.data(), count, &count);
        if (rc != kAnnieVST3OK)
        {
            printf("[skip] %s: %s\n", dir.c_str(), annie_vst3_last_error());
            continue;
        }
        printf("\n扫描 %s：%d 个插件\n", dir.c_str(), count);
        for (int32_t i = 0; i < count; ++i)
        {
            printf("  [%d] %s  |  %s  |  %s\n", i + 1, infos[static_cast<size_t>(i)].name,
                   infos[static_cast<size_t>(i)].vendor,
                   infos[static_cast<size_t>(i)].path);
            printf("      class=%s\n", infos[static_cast<size_t>(i)].class_id);
        }
        total += count;
    }
    printf("\n共找到 %d 个 VST3 音频效果类\n", total);
    return total;
}

int runPluginTest(const std::string& path, const char* classId)
{
    const int frames = 512;
    const int channels = 2;
    const double sampleRate = 48000.0;

    printf("\n=== 测试插件 ===\n  %s\n", path.c_str());

    // 1) 扫描（取同一目录）并确认 scan→load 的 class id 可用
    std::string dir = path;
    size_t slash = dir.find_last_of('/');
    if (slash != std::string::npos)
        dir = dir.substr(0, slash);
    else
        dir = ".";

    int32_t scannedCount = 0;
    bool foundInScan = false;
    std::string scannedClassId;
    if (annie_vst3_scan(dir.c_str(), nullptr, 0, &scannedCount) == kAnnieVST3OK)
    {
        std::vector<AnnieVST3PluginInfo> infos(static_cast<size_t>(scannedCount));
        int32_t count = scannedCount;
        if (annie_vst3_scan(dir.c_str(), infos.data(), scannedCount, &count) == kAnnieVST3OK)
        {
            for (int32_t i = 0; i < count; ++i)
            {
                if (path == infos[static_cast<size_t>(i)].path)
                {
                    foundInScan = true;
                    scannedClassId = infos[static_cast<size_t>(i)].class_id;
                    break;
                }
            }
        }
    }
    check(foundInScan, "scan 能找到目标 bundle（class id 可用于 load）");

    const char* useClassId = classId;
    if ((!useClassId || !*useClassId) && !scannedClassId.empty())
        useClassId = scannedClassId.c_str();

    // 2) load
    char err[512] = {0};
    AnnieVST3Plugin* plugin = annie_vst3_load(path.c_str(), useClassId, err, sizeof(err));
    check(plugin != nullptr, "load .vst3 bundle", err);
    if (!plugin)
        return 2;

    AnnieVST3PluginInfo info{};
    int32_t rc = annie_vst3_plugin_info(plugin, &info);
    check(rc == kAnnieVST3OK, "pluginInfo 可读");
    printPluginInfo(info);
    check(info.audio_inputs == 2 && info.audio_outputs == 2, "插件为 2 in / 2 out");
    const bool testGain = isTestGain(info);

    // 编辑器 open/close（主线程；CLI main 即主线程）
    testEditor(plugin, testGain);

    // 3) 参数列表
    int paramCount = annie_vst3_param_count(plugin);
    printf("\n参数数量：%d\n", paramCount);
    check(paramCount > 0, "参数数量 > 0");
    if (paramCount > 0)
    {
        for (int i = 0; i < paramCount && i < 16; ++i)
        {
            AnnieVST3ParamInfo pi{};
            if (annie_vst3_param_info(plugin, i, &pi) == kAnnieVST3OK)
                printf("  id=%-4u %-24s default=%.3f steps=%d bypass=%d readonly=%d\n",
                       (unsigned)pi.id, pi.title, pi.default_normalized, pi.step_count,
                       pi.is_bypass, pi.is_read_only);
        }
    }
    int gainIndex = findGainParam(plugin);
    check(gainIndex >= 0, "存在可写参数");
    AnnieVST3ParamInfo gainParam{};
    if (gainIndex >= 0)
        annie_vst3_param_info(plugin, gainIndex, &gainParam);

    // 4) prepare
    rc = annie_vst3_prepare(plugin, sampleRate, frames);
    check(rc == kAnnieVST3OK, "prepare(48000, 512)", annie_vst3_last_error());

    if (rc == kAnnieVST3OK)
    {
        int32_t latency = annie_vst3_get_latency(plugin);
        check(latency >= 0, "get_latency 返回非负采样数");
        if (testGain)
            check(latency == 0, "测试插件延迟为 0");
        printf("插件延迟：%d samples\n", latency);

        // 5) 正弦输入
        std::vector<float> inL(frames), inR(frames), outL(frames, 0.f), outR(frames, 0.f);
        for (int i = 0; i < frames; ++i)
        {
            float v = 0.5f * std::sin(2.0f * 3.14159265358979f * 440.0f * i / 48000.0f);
            inL[i] = v;
            inR[i] = -v;
        }
        const float* in[2] = {inL.data(), inR.data()};
        float* out[2] = {outL.data(), outR.data()};

        rc = annie_vst3_process(plugin, in, out, frames);
        check(rc == kAnnieVST3OK, "process(正弦 512 frames)");
        check(allFinite(in, channels, frames) && allFinite(out, channels, frames),
              "输出全部为有限值");
        check(rms(outL.data(), frames) > 0.01, "输出非静音");

        if (testGain)
        {
            // 默认 gain=1：输出应逐样本等于输入
            double maxDiff = 0.0;
            for (int i = 0; i < frames; ++i)
                maxDiff = std::max(maxDiff, std::fabs((double)outL[i] - inL[i]));
            check(maxDiff < 1e-5, "默认增益 1.0 时输出 == 输入", nullptr);
            // 静音输入
            std::fill(outL.begin(), outL.end(), 1.f);
            std::fill(outR.begin(), outR.end(), 1.f);
            rc = annie_vst3_process(plugin, nullptr, out, frames);
            double maxOut = 0.0;
            for (int i = 0; i < frames; ++i)
                maxOut = std::max(maxOut, (double)std::fabs(outL[i]));
            check(rc == kAnnieVST3OK && maxOut < 1e-9, "静音输入（in=NULL）输出为 0");
        }
        else
        {
            rc = annie_vst3_process(plugin, nullptr, out, frames);
            check(rc == kAnnieVST3OK && allFinite(out, channels, frames),
                  "静音输入（in=NULL）可处理");
        }

        // 5b) Swift 友好便捷入口
        std::fill(outL.begin(), outL.end(), 0.f);
        std::fill(outR.begin(), outR.end(), 0.f);
        rc = annie_vst3_process_stereo(plugin, inL.data(), inR.data(),
                                       outL.data(), outR.data(), frames);
        double maxDiff2 = 0.0;
        for (int i = 0; i < frames; ++i)
            maxDiff2 = std::max(maxDiff2, std::fabs((double)outL[i] - inL[i]));
        check(rc == kAnnieVST3OK && maxDiff2 < 1e-5, "process_stereo 便捷入口输出正确");

        // 6) 参数读写 + 精确增益
        if (gainIndex >= 0)
        {
            double oldValue = annie_vst3_get_param(plugin, gainParam.id);
            rc = annie_vst3_set_param(plugin, gainParam.id, 0.25);
            check(rc == kAnnieVST3OK, "setParam(0.25)");
            double now = annie_vst3_get_param(plugin, gainParam.id);
            check(std::fabs(now - 0.25) < 1e-6, "getParam 读回 0.25");

            if (testGain)
            {
                std::fill(outL.begin(), outL.end(), 0.f);
                std::fill(outR.begin(), outR.end(), 0.f);
                rc = annie_vst3_process(plugin, in, out, frames);
                double maxDiff = 0.0;
                for (int i = 0; i < frames; ++i)
                    maxDiff = std::max(maxDiff, std::fabs((double)outL[i] - inL[i] * 0.25));
                check(rc == kAnnieVST3OK && maxDiff < 1e-5, "增益 0.25 时输出 == 输入 * 0.25");
            }

            // 7) state 保存 / 修改 / 恢复
            void* state = nullptr;
            int32_t stateSize = 0;
            rc = annie_vst3_get_state(plugin, &state, &stateSize);
            check(rc == kAnnieVST3OK && stateSize > 0, "getState 返回非空状态");
            check(annie_vst3_set_param(plugin, gainParam.id, 0.9) == kAnnieVST3OK,
                  "改参数到 0.9（准备验证恢复）");
            rc = annie_vst3_set_state(plugin, state, stateSize);
            check(rc == kAnnieVST3OK, "setState 恢复状态", annie_vst3_last_error());
            double restored = annie_vst3_get_param(plugin, gainParam.id);
            check(std::fabs(restored - 0.25) < 1e-6, "setState 后参数恢复为 0.25");
            annie_vst3_free(state);

            (void)oldValue;
        }

        // 8) bypass
        int bypassRc = annie_vst3_set_bypass(plugin, 1);
        check(bypassRc >= 0, "set_bypass(1) 可调用");
        if (testGain)
        {
            check(bypassRc == 1, "测试插件自带 bypass 参数（返回 1）");
            std::fill(outL.begin(), outL.end(), 0.f);
            std::fill(outR.begin(), outR.end(), 0.f);
            rc = annie_vst3_process(plugin, in, out, frames);
            double maxDiff = 0.0;
            for (int i = 0; i < frames; ++i)
                maxDiff = std::max(maxDiff, std::fabs((double)outL[i] - inL[i]));
            check(rc == kAnnieVST3OK && maxDiff < 1e-5, "bypass 后输出 == 输入（插件内旁通）");
        }
        check(annie_vst3_set_bypass(plugin, 0) >= 0, "set_bypass(0) 恢复");

        // 9) 连续块压力（只测是否稳定，不作为实时性证明）
        std::vector<float> blockL(frames, 0.f), blockR(frames, 0.f);
        float* blockOut[2] = {blockL.data(), blockR.data()};
        const float* blockIn[2] = {inL.data(), inR.data()};
        auto t0 = std::chrono::steady_clock::now();
        const int blocks = 200;
        bool ok = true;
        for (int i = 0; i < blocks; ++i)
            ok = ok && annie_vst3_process(plugin, blockIn, blockOut, frames) == kAnnieVST3OK;
        auto t1 = std::chrono::steady_clock::now();
        double us = std::chrono::duration<double, std::micro>(t1 - t0).count() / blocks;
        printf("\n连续 %d 块：%s，平均 %.1f µs/块（512 frames @48k，仅参考）\n", blocks,
               ok ? "OK" : "有错误", us);
        check(ok, "连续 200 块处理不报错");
    }

    // 10) release / unload
    check(annie_vst3_release(plugin) == kAnnieVST3OK, "release 成功");

    // destroy 时编辑器仍打开：宿主要自动 teardown，不能崩/泄漏视图
    NSView* stillOpenParent = nil;
    if (testGain)
    {
        stillOpenParent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
        int32_t ew = 0;
        int32_t eh = 0;
        check(annie_vst3_open_editor(plugin, (__bridge void*)stillOpenParent, &ew, &eh) ==
                  kAnnieVST3OK,
              "destroy 前保持编辑器打开");
    }
    annie_vst3_destroy(plugin);
    if (stillOpenParent)
        check(stillOpenParent.subviews.count == 0, "destroy 自动移除编辑器 NSView");
    check(true, "destroy / unload 无崩溃");

    return gFail == 0 ? 0 : 1;
}

void usage(const char* argv0)
{
    fprintf(stderr,
            "用法:\n"
            "  %s --scan [目录...]\n"
            "  %s --plugin <bundle.vst3> [--class-id HEX]\n"
            "  %s --self-test [--plugin <bundle.vst3>]\n"
            "  %s --dirs\n",
            argv0, argv0, argv0, argv0);
}

} // namespace

int main(int argc, char** argv)
{
    std::vector<std::string> scanDirsList;
    std::string pluginPath;
    std::string classId;
    bool doScan = false;
    bool doSelfTest = false;

    for (int i = 1; i < argc; ++i)
    {
        std::string arg = argv[i];
        if (arg == "--scan")
            doScan = true;
        else if (arg == "--self-test")
            doSelfTest = true;
        else if (arg == "--plugin" && i + 1 < argc)
            pluginPath = argv[++i];
        else if (arg == "--class-id" && i + 1 < argc)
            classId = argv[++i];
        else if (arg == "--dirs")
        {
            char buf[2048] = {0};
            int32_t n = annie_vst3_default_dirs(buf, sizeof(buf));
            if (n < 0)
            {
                fprintf(stderr, "读取默认目录失败: %s\n", annie_vst3_last_error());
                return 2;
            }
            printf("%s", buf);
            return 0;
        }
        else if (!arg.empty() && arg[0] == '-')
        {
            usage(argv[0]);
            return 2;
        }
        else
            scanDirsList.push_back(arg);
    }

    if (doScan && scanDirsList.empty())
    {
        char buf[2048] = {0};
        if (annie_vst3_default_dirs(buf, sizeof(buf)) >= 0)
        {
            std::string all = buf;
            size_t start = 0;
            while (start < all.size())
            {
                size_t nl = all.find('\n', start);
                if (nl == std::string::npos)
                    nl = all.size();
                if (nl > start)
                    scanDirsList.push_back(all.substr(start, nl - start));
                start = nl + 1;
            }
        }
    }

    if (doScan)
    {
        int n = scanDirs(scanDirsList);
        return n >= 0 ? 0 : 2;
    }

    if (doSelfTest || !pluginPath.empty())
    {
        if (pluginPath.empty())
        {
            fprintf(stderr, "需要 --plugin <bundle.vst3>\n");
            return 2;
        }
        return runPluginTest(pluginPath, classId.empty() ? nullptr : classId.c_str());
    }

    usage(argv[0]);
    return 2;
}
