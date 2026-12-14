/*
 * AlienACPIProbe — AW17R4 EMSC / CPL0004 ACPI 探针。
 *
 * 两条能力，刻意分开：
 *   1. 只读：start() 内调用固件只读方法 GOPS(0) 读 CDSP 位图，回写 registry 供 ioreg 核对；
 *   2. toggle：经自定义 IOUserClient 接收用户态显式命令，在内核内 evaluateObject("SWUV")
 *      触发固件 mux toggle（等价 Windows 点 Restart Now，仍需重启后由新配置引导）。
 *
 * 边界（务必先读 Docs/17r4-acpi-emsc.md 第六节风险）：
 *   - SWUV 是 toggle，方向由固件按 SGMD 自判；本 kext 不选方向、不补 N 卡驱动。
 *   - 未接到命令绝不主动调 SWUV；同一时刻加 5s 防连发闸。
 *   - 独显 GTX1060 在 macOS 26 无 Pascal 驱动，即便 toggle 到独显侧内屏仍点不亮。
 *
 * 背景与方法清单见 Docs/17r4-acpi-emsc.md，原始侦察见
 * Docs/reference/acpi/CPL0004-ACPI-侦察报告.md。
 */

#include <IOKit/IOService.h>
#include <IOKit/IOLib.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOExternalMethod.h>
#include <libkern/c++/OSObject.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <libkern/c++/OSSymbol.h>
#include <mach/mach_types.h>
#include <mach/mach_time.h>

#define APP_PROBE_PREFIX "AlienACPIProbe: "

// UserClient selector 编号（与 helper 侧 AcpiCtl 约定一致）。
enum {
    kSelectorGops  = 0,  // 只读 GOPS(0)，回写 CDSP 位图
    kSelectorSwuv  = 1,  // toggle mux：evaluateObject("SWUV")
};

// SWUV 防连发最小间隔（纳秒）。SMM 切换后需重启生效，连发既无意义又放大风险。
static const UInt64 kSwuvMinIntervalNs = 5ULL * 1000ULL * 1000ULL * 1000ULL;

// 加载即执行的静态构造（进 __mod_init_func），用于内核侧确认 loader 是否真正跑了构造链。
__attribute__((constructor))
static void
AlienACPIProbeModInitProbe(void)
{
    IOLog(APP_PROBE_PREFIX "mod_init 静态构造已执行\n");
}

class AlienACPIProbe;

/* -------------------------------------------------------------------------- */
/* UserClient：把内核内的固件方法调用暴露给 root 用户态 helper                    */
/* -------------------------------------------------------------------------- */

class AlienACPIProbeUserClient : public IOUserClient
{
    OSDeclareDefaultStructors(AlienACPIProbeUserClient)

public:
    bool initWithTask(task_t owningTask, void *securityID, UInt32 type, IOUserClient *securityExtId);
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *arguments,
                            IOExternalMethodDispatch *dispatch, void *target,
                            IOOptionBits options) override;
    void setOwner(AlienACPIProbe *owner) { fOwner = owner; }

private:
    AlienACPIProbe *fOwner;
};

OSDefineMetaClassAndStructors(AlienACPIProbeUserClient, IOUserClient)

/* -------------------------------------------------------------------------- */
/* 主服务：匹配 EMSC / CPL0004，持有 ACPI provider                              */
/* -------------------------------------------------------------------------- */

class AlienACPIProbe : public IOService
{
    OSDeclareDefaultStructors(AlienACPIProbe)

public:
    virtual bool start(IOService *provider) override;
    virtual void stop(IOService *provider) override;
    virtual IOReturn newUserClient(task_t task, void *security, IOOptionBits type,
                                   IOUserClient **handler) override;

    // 供 UserClient 调用。
    UInt32 readGopsCdsp(void);
    IOReturn invokeSwuv(UInt32 *outCount);

private:
    IOACPIPlatformDevice *fProvider;

    void recordProviderName(IOService *provider);
    void readGops(void);

    UInt32  fSwuvCount;
    UInt64  fLastSwuvTick;
};

OSDefineMetaClassAndStructors(AlienACPIProbe, IOService)

/* -------------------------------------------------------------------------- */
/* 主服务实现                                                                  */
/* -------------------------------------------------------------------------- */

// 诊断版：不按 HID 拦截，把实际匹配到的 provider 标识写回 registry，便于二分。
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

    fSwuvCount = 0;
    fLastSwuvTick = 0;

    // 用户态经 IOClass 名匹配本服务；同时留一个布尔属性便于 property match。
    setProperty("AlienACPIProbeService", kOSBooleanTrue);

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

// UserClient 只读入口：返回当前 CDSP（失败返回 0）。
UInt32
AlienACPIProbe::readGopsCdsp(void)
{
    if (fProvider == nullptr) { return 0; }
    OSNumber *argZero = OSNumber::withNumber((unsigned long long)0, 32);
    OSObject *params[1] = { argZero };
    UInt32 cdsp = 0;
    IOReturn rc = fProvider->evaluateInteger("GOPS", &cdsp, params, 1);
    if (argZero != nullptr) { argZero->release(); }
    return rc == kIOReturnSuccess ? cdsp : 0;
}

// UserClient toggle 入口：投一次 SWUV。带防连发闸，全程回写 registry 供 ioreg 核对。
IOReturn
AlienACPIProbe::invokeSwuv(UInt32 *outCount)
{
    if (fProvider == nullptr) { return kIOReturnNoDevice; }

    UInt64 now = mach_absolute_time();
    if (fLastSwuvTick != 0) {
        mach_timebase_info_data_t tb = { 0, 0 };
        mach_timebase_info(&tb);
        UInt64 elapsedNs = (now - fLastSwuvTick) * tb.numer / tb.denom;
        if (elapsedNs < kSwuvMinIntervalNs) {
            IOLog(APP_PROBE_PREFIX "SWUV 防连发拦截：距上次不足 5s\n");
            return kIOReturnBusy;
        }
    }

    // SWUV 为 0 参数方法；无返回值。AML 解释器内部完成 OSMI 的 SMI 信箱投递。
    IOReturn rc = fProvider->evaluateObject("SWUV", nullptr, nullptr, 0);

    fLastSwuvTick = now;
    fSwuvCount += 1;
    setProperty("SwuvCount", fSwuvCount, 32);
    setProperty("SwuvLastRc", (UInt32)rc, 32);
    IOLog(APP_PROBE_PREFIX "SWUV 已投递，rc=0x%x，累计 %u 次\n", rc, fSwuvCount);

    if (outCount != nullptr) { *outCount = fSwuvCount; }
    return rc;
}

IOReturn
AlienACPIProbe::newUserClient(task_t task, void *security, IOOptionBits type,
                              IOUserClient **handler)
{
    if (handler == nullptr) { return kIOReturnBadArgument; }

    AlienACPIProbeUserClient *client = new AlienACPIProbeUserClient();
    if (client == nullptr) { return kIOReturnNoMemory; }

    if (!client->initWithTask(task, security, type, nullptr)) {
        client->release();
        return kIOReturnError;
    }
    client->setOwner(this);
    *handler = client;
    return kIOReturnSuccess;
}

void
AlienACPIProbe::stop(IOService *provider)
{
    fProvider = nullptr;
    IOService::stop(provider);
}

/* -------------------------------------------------------------------------- */
/* UserClient 实现                                                             */
/* -------------------------------------------------------------------------- */

bool
AlienACPIProbeUserClient::initWithTask(task_t owningTask, void *securityID,
                                       UInt32 type, IOUserClient *securityExtId)
{
    if (!IOUserClient::initWithTask(owningTask, securityID, type, securityExtId)) {
        return false;
    }
    fOwner = nullptr;
    return true;
}

IOReturn
AlienACPIProbeUserClient::externalMethod(uint32_t selector,
                                         IOExternalMethodArguments *arguments,
                                         IOExternalMethodDispatch *dispatch,
                                         void *target, IOOptionBits options)
{
#pragma unused(dispatch, target, options)
    if (fOwner == nullptr) { return kIOReturnNotAttached; }
    if (arguments == nullptr) { return kIOReturnBadArgument; }

    switch (selector) {
    case kSelectorGops: {
        UInt32 cdsp = fOwner->readGopsCdsp();
        arguments->scalarOutput[0] = cdsp;
        arguments->scalarOutputCount = 1;
        return kIOReturnSuccess;
    }
    case kSelectorSwuv: {
        UInt32 count = 0;
        IOReturn rc = fOwner->invokeSwuv(&count);
        arguments->scalarOutput[0] = (UInt64)rc;
        arguments->scalarOutputCount = 1;
        return rc;
    }
    default:
        return kIOReturnUnsupported;
    }
}
