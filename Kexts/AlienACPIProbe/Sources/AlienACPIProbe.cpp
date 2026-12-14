/*
 * AlienACPIProbe — AW17R4 EMSC / CPL0004 ACPI 只读探针（第 1 步）。
 *
 * 范围（刻意收窄）：
 *   - 只在 start() 内调用固件只读方法 GOPS(0)，读取 CDSP 输出位图；
 *   - 结果作为 registry property 回写，供 ioreg 只读核对；
 *   - 不暴露 IOUserClient、不接 App、不调用 SWUV()。
 *
 * 背景与方法清单见 Docs/17r4-acpi-emsc.md，原始侦察见
 * Docs/reference/acpi/CPL0004-ACPI-侦察报告.md。
 */

#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <libkern/c++/OSObject.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <libkern/c++/OSSymbol.h>

#define APP_PROBE_PREFIX "AlienACPIProbe: "

// 加载即执行的静态构造（进 __mod_init_func），用于内核侧确认 loader 是否真正跑了构造链。
__attribute__((constructor))
static void
AlienACPIProbeModInitProbe(void)
{
    IOLog(APP_PROBE_PREFIX "mod_init 静态构造已执行\n");
}

class AlienACPIProbe : public IOService
{
    OSDeclareDefaultStructors(AlienACPIProbe)

public:
    virtual bool start(IOService *provider) override;
    virtual void stop(IOService *provider) override;

private:
    IOACPIPlatformDevice *fProvider;

    void readGops(void);
    void recordProviderName(IOService *provider);
};

OSDefineMetaClassAndStructors(AlienACPIProbe, IOService)

// 诊断版：不按 HID 拦截，把实际匹配到的 provider 标识写回 registry，便于二分
// 「链路是否能实例化」与「EMSC/_STA 是否开放匹配」。
void
AlienACPIProbe::recordProviderName(IOService *provider)
{
    if (provider == nullptr) { return; }
    OSObject *hid = provider->getProperty("name");
    const char *value = nullptr;
    if (OSSymbol *sym = OSDynamicCast(OSSymbol, hid)) {
        value = sym->getCStringNoCopy();
    } else if (OSString *str = OSDynamicCast(OSString, hid)) {
        value = str->getCStringNoCopy();
    }
    if (value != nullptr) {
        setProperty("ProviderName", OSString::withCString(value));
    }
}

bool
AlienACPIProbe::start(IOService *provider)
{
    fProvider = OSDynamicCast(IOACPIPlatformDevice, provider);
    if (fProvider == nullptr) {
        IOLog(APP_PROBE_PREFIX "provider 不是 IOACPIPlatformDevice，跳过\n");
        return false;
    }
    recordProviderName(provider);
    if (!IOService::start(provider)) {
        return false;
    }

    readGops();
    registerService();
    return true;
}

void
AlienACPIProbe::readGops(void)
{
    IOReturn rc = fProvider->validateObject("GOPS");
    if (rc != kIOReturnSuccess) {
        setProperty("ProbeStatus", "GOPS 方法不可见");
        IOLog(APP_PROBE_PREFIX "validateObject GOPS rc=0x%x\n", rc);
        return;
    }

    // GOPS 声明 1 个形参但忽略；按侦察报告传 0。
    OSNumber *argZero = OSNumber::withNumber((unsigned long long)0, 32);
    OSObject *params[1] = { argZero };

    // 先取原始返回对象，回写类型与原始值，排除 evaluateInteger 截断。
    OSObject *raw = nullptr;
    IOReturn rcObj = fProvider->evaluateObject("GOPS", &raw, params, 1);
    if (rcObj == kIOReturnSuccess && raw != nullptr) {
        const char *cls = raw->getMetaClass()->getClassName();
        setProperty("RawType", OSString::withCString(cls));
        if (OSNumber *num = OSDynamicCast(OSNumber, raw)) {
            setProperty("RawValue", num->unsigned64BitValue(), 64);
        }
        raw->release();
    } else {
        setProperty("RawType", OSString::withCString("evaluateObject 失败"));
        IOLog(APP_PROBE_PREFIX "evaluateObject GOPS rc=0x%x\n", rcObj);
    }

    UInt32 cdsp = 0;
    rc = fProvider->evaluateInteger("GOPS", &cdsp, params, 1);
    if (argZero != nullptr) { argZero->release(); }

    if (rc != kIOReturnSuccess) {
        setProperty("ProbeStatus", "GOPS 求值失败");
        IOLog(APP_PROBE_PREFIX "evaluateInteger GOPS rc=0x%x\n", rc);
        return;
    }

    // CDSP 位图：bit1 0x02 PEG/独显；bit2 0x04 IGD/DP；bit0 0x01 HDMI；bit3 0x08 内屏 LCD。
    setProperty("CDSP", cdsp, 32);
    setProperty("ProbeStatus", "ok");
    IOLog(APP_PROBE_PREFIX "GOPS CDSP=0x%02x\n", cdsp);
}

void
AlienACPIProbe::stop(IOService *provider)
{
    fProvider = nullptr;
    IOService::stop(provider);
}
