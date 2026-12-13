// DisplayTopology.cs — 判定「内屏当前挂在哪块 GPU 上」
// 判据来自 docs/09：只看 DISPLAYCONFIG 的活动路径，不看两块适配器是否都存在。
//   内屏活动路径的 GPU = NVIDIA → Discrete（mux 切独显 / 性能模式）
//   内屏活动路径的 GPU = INTEL  → Hybrid（Optimus，NVIDIA 按需渲染）
// 内屏识别优先用 outputTechnology == 11（eDP 内嵌），EDID 名字只作兜底。

using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace AlienBridge.Bridge
{
    public enum GpuMode { Unknown, Hybrid, Discrete }

    public sealed class DisplayPath
    {
        // 用属性而不是字段：System.Text.Json 默认只序列化 public 属性
        public string Gpu { get; set; } = "?";          // NVIDIA / INTEL / ?
        public string Monitor { get; set; } = "?";      // 内屏 / 外接 / 未知
        public string MonitorPath { get; set; } = "";
        public double Hz { get; set; }
        public uint OutputTechnology { get; set; }
        public bool Internal { get; set; }
        public bool Active { get; set; }
        public override string ToString() =>
            $"{Gpu} -> {Monitor} {Hz:0.###}Hz{(Internal ? " [内屏]" : "")}{(Active ? "" : " (未激活)")}";
    }

    public static class DisplayTopology
    {
        [StructLayout(LayoutKind.Sequential)] struct LUID { public uint Low; public int High; }
        [StructLayout(LayoutKind.Sequential)] struct RATIONAL { public uint Num; public uint Den; }
        [StructLayout(LayoutKind.Sequential)]
        struct SOURCEINFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }
        [StructLayout(LayoutKind.Sequential)]
        struct TARGETINFO
        {
            public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology;
            public uint rotation; public uint scaling; public RATIONAL refresh; public uint scanLineOrdering;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct PATHINFO { public SOURCEINFO src; public TARGETINFO tgt; public uint flags; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct TARGETNAME
        {
            public uint type; public uint size; public LUID adapterId; public uint id;
            public uint flags; public uint outputTechnology; public ushort edidMfg; public ushort edidProd;
            public uint connector;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string friendly;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorPath;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct ADAPTERNAME
        {
            public uint type; public uint size; public LUID adapterId; public uint id;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string adapterPath;
        }

        [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPath, out uint numMode);
        [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint numPath, IntPtr paths, ref uint numMode, IntPtr modes, IntPtr currentTopologyId);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref TARGETNAME info);
        [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref ADAPTERNAME info);

        const uint QDC_ALL_PATHS = 2;
        const uint PATH_ACTIVE = 0x1;
        const uint OUTPUT_TECH_INTERNAL = 11;

        /// <summary>枚举全部显示路径（含未激活）。</summary>
        public static List<DisplayPath> Query()
        {
            var list = new List<DisplayPath>();
            if (GetDisplayConfigBufferSizes(QDC_ALL_PATHS, out uint np, out uint nm) != 0) return list;

            int ps = Marshal.SizeOf(typeof(PATHINFO));
            IntPtr pp = Marshal.AllocHGlobal((int)np * ps);
            IntPtr pm = Marshal.AllocHGlobal((int)nm * 64);   // modes 必须是裸内存，不能用结构数组
            try
            {
                if (QueryDisplayConfig(QDC_ALL_PATHS, ref np, pp, ref nm, pm, IntPtr.Zero) != 0) return list;

                for (int i = 0; i < np; i++)
                {
                    var pi = (PATHINFO)Marshal.PtrToStructure((IntPtr)((long)pp + i * ps), typeof(PATHINFO));

                    var tn = new TARGETNAME { type = 2, size = (uint)Marshal.SizeOf(typeof(TARGETNAME)) };
                    tn.adapterId = pi.tgt.adapterId; tn.id = pi.tgt.id;
                    DisplayConfigGetDeviceInfo(ref tn);

                    var an = new ADAPTERNAME { type = 4, size = (uint)Marshal.SizeOf(typeof(ADAPTERNAME)) };
                    an.adapterId = pi.tgt.adapterId; an.id = pi.tgt.id;
                    DisplayConfigGetDeviceInfo(ref an);

                    var d = new DisplayPath
                    {
                        Active = (pi.flags & PATH_ACTIVE) != 0,
                        OutputTechnology = pi.tgt.outputTechnology,
                        MonitorPath = tn.monitorPath ?? "",
                        Hz = pi.tgt.refresh.Den != 0 ? pi.tgt.refresh.Num / (double)pi.tgt.refresh.Den : 0
                    };
                    d.Gpu = GpuOf(an.adapterPath);
                    d.Internal = d.OutputTechnology == OUTPUT_TECH_INTERNAL
                                 || d.MonitorPath.IndexOf("AUO109D", StringComparison.OrdinalIgnoreCase) >= 0;
                    d.Monitor = d.Internal ? "内屏"
                              : d.MonitorPath.IndexOf("DELD101", StringComparison.OrdinalIgnoreCase) >= 0 ? "外接"
                              : "未知";
                    list.Add(d);
                }
            }
            finally { Marshal.FreeHGlobal(pp); Marshal.FreeHGlobal(pm); }
            return list;
        }

        static string GpuOf(string adapterPath)
        {
            if (string.IsNullOrEmpty(adapterPath)) return "?";
            if (adapterPath.IndexOf("VEN_10DE", StringComparison.OrdinalIgnoreCase) >= 0) return "NVIDIA";
            if (adapterPath.IndexOf("VEN_8086", StringComparison.OrdinalIgnoreCase) >= 0) return "INTEL";
            return "?";
        }

        /// <summary>当前模式：内屏活动路径挂在谁身上。</summary>
        public static GpuMode Detect()
        {
            string? gpu = null;
            foreach (var p in Query())
                if (p.Active && p.Internal) { gpu = p.Gpu; break; }

            if (gpu == "NVIDIA") return GpuMode.Discrete;
            if (gpu == "INTEL") return GpuMode.Hybrid;
            return GpuMode.Unknown;   // 关盖 / 屏熄灭 / 外接独占
        }

        public static GpuMode Invert(GpuMode m) =>
            m == GpuMode.Discrete ? GpuMode.Hybrid : m == GpuMode.Hybrid ? GpuMode.Discrete : GpuMode.Unknown;

        public static string Label(GpuMode m) => m switch
        {
            GpuMode.Discrete => "Discrete / 性能模式（内屏由独显直连）",
            GpuMode.Hybrid => "Hybrid / 省电模式（内屏由核显驱动，独显按需）",
            _ => "未知（内屏未在活动路径中）"
        };

        public static string Dump()
        {
            var sb = new System.Text.StringBuilder();
            foreach (var p in Query()) sb.AppendLine(p.ToString() + "  " + p.MonitorPath);
            return sb.ToString();
        }
    }
}