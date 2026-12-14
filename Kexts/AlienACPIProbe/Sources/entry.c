/*
 * AlienACPIProbe — 现代 kext 契约入口。
 *
 * 类的 OSMetaClass 注册由探针 cpp 内的静态构造函数（__mod_init_func）完成，
 * 由内核加载 kext 时自动遍历执行。本文件只提供满足 kmod_info 的空
 * start/stop 函数，不做任何初始化工作（对齐 Xcode Generic Kernel Extension 模板）。
 *
 * 同时保留老式 kmod 符号 _start/_stop 与模板 MODULE_START/MODULE_STOP 具名
 * 函数两套入口，均为空实现，以兼容自动生成的 kmod_info 引用。
 */

#include <mach/mach_types.h>

static kern_return_t
probe_noop(kmod_info_t *ki, void *d)
{
#pragma unused(ki, d)
    return KERN_SUCCESS;
}

/* 老式 kmod 契约符号（对应 kmod_info.start/stop 槽位）。 */
kern_return_t _start(kmod_info_t *ki, void *d) { return probe_noop(ki, d); }
kern_return_t _stop(kmod_info_t *ki, void *d) { return probe_noop(ki, d); }

/* MODULE_START / MODULE_STOP 具名入口。 */
kern_return_t AlienACPIProbe_start(kmod_info_t *ki, void *d) { return probe_noop(ki, d); }
kern_return_t AlienACPIProbe_stop(kmod_info_t *ki, void *d) { return probe_noop(ki, d); }
