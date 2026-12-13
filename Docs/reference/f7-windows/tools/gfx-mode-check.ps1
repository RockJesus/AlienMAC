# 显卡模式判定：看【内屏实际挂在哪块 GPU 上】（DISPLAYCONFIG 实时数据）
# 判据：活动路径里的内屏（AUO109D）由 NVIDIA 驱动 = Discrete；由 Intel 驱动 = Hybrid
$ErrorActionPreference = 'SilentlyContinue'

if (-not ('DispCfg5' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class DispCfg5
{
    [StructLayout(LayoutKind.Sequential)] public struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] public struct RATIONAL { public uint Num; public uint Den; }
    [StructLayout(LayoutKind.Sequential)] public struct SOURCEINFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }
    [StructLayout(LayoutKind.Sequential)] public struct TARGETINFO
    { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology; public uint rotation; public uint scaling; public RATIONAL refresh; public uint scanLineOrdering; }
    [StructLayout(LayoutKind.Sequential)] public struct PATHINFO { public SOURCEINFO src; public TARGETINFO tgt; public uint flags; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct TARGETNAME
    {
        public uint type; public uint size; public LUID adapterId; public uint id;
        public uint flags; public uint outputTechnology; public ushort edidMfg; public ushort edidProd; public uint connector;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string friendly;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorPath;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct ADAPTERNAME
    { public uint type; public uint size; public LUID adapterId; public uint id; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string adapterPath; }

    [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint f, out uint p, out uint m);
    [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint f, ref uint p, IntPtr paths, ref uint m, IntPtr modes, IntPtr t);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref TARGETNAME i);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref ADAPTERNAME i);

    public static string Run()
    {
        var sb = new StringBuilder();
        uint np, nm;
        if (GetDisplayConfigBufferSizes(2, out np, out nm) != 0) return "查询失败";
        int ps = Marshal.SizeOf(typeof(PATHINFO));
        IntPtr pp = Marshal.AllocHGlobal((int)np * ps), pm = Marshal.AllocHGlobal((int)nm * 64);
        try
        {
            if (QueryDisplayConfig(2, ref np, pp, ref nm, pm, IntPtr.Zero) != 0) return "查询失败";
            for (int i = 0; i < np; i++)
            {
                var pi = (PATHINFO)Marshal.PtrToStructure((IntPtr)((long)pp + i * ps), typeof(PATHINFO));
                var tn = new TARGETNAME();
                tn.type = 2; tn.size = (uint)Marshal.SizeOf(typeof(TARGETNAME));
                tn.adapterId = pi.tgt.adapterId; tn.id = pi.tgt.id;
                DisplayConfigGetDeviceInfo(ref tn);
                var an = new ADAPTERNAME();
                an.type = 4; an.size = (uint)Marshal.SizeOf(typeof(ADAPTERNAME));
                an.adapterId = pi.tgt.adapterId; an.id = pi.tgt.id;
                DisplayConfigGetDeviceInfo(ref an);
                string gpu = an.adapterPath == null ? "?" :
                    an.adapterPath.IndexOf("VEN_10DE", StringComparison.OrdinalIgnoreCase) >= 0 ? "NVIDIA" :
                    an.adapterPath.IndexOf("VEN_8086", StringComparison.OrdinalIgnoreCase) >= 0 ? "INTEL" : "?";
                string mon = tn.monitorPath ?? "";
                string who = mon.IndexOf("AUO109D", StringComparison.OrdinalIgnoreCase) >= 0 ? "内屏(AUO109D)"
                           : mon.IndexOf("DELD101", StringComparison.OrdinalIgnoreCase) >= 0 ? "外接(DELL P2720D)"
                           : "未知";
                string fr = pi.tgt.refresh.Den != 0 ? (pi.tgt.refresh.Num / (double)pi.tgt.refresh.Den).ToString("0.###") + "Hz" : "-";
                sb.AppendLine(gpu + "|" + who + "|" + fr + "|" + mon);
            }
        }
        finally { Marshal.FreeHGlobal(pp); Marshal.FreeHGlobal(pm); }
        return sb.ToString();
    }
}
'@
}

"=== 活动显示路径（GPU | 显示器 | 刷新率） ==="
$lines = ([DispCfg5]::Run()) -split "`r?`n" | Where-Object { $_ }
$internalGpu = $null
foreach ($l in $lines) {
    $p = $l -split '\|'
    "  {0,-7} -> {1,-16} {2}" -f $p[0], $p[1], $p[2]
    if ($p[1] -like '内屏*') { $internalGpu = $p[0] }
}

""
"=== 判定 ==="
switch ($internalGpu) {
    'NVIDIA' { "  Discrete / 性能模式：内屏由 GTX 1060 直接驱动（mux 已切到独显）" }
    'INTEL'  { "  Hybrid / Optimus：内屏由 Intel HD 630 驱动，NVIDIA 按需参与渲染" }
    default  { "  内屏未在活动路径中（可能关盖/熄灭），无法判定" }
}