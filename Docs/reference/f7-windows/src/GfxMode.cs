// GfxMode.cs — 通过 EMSC（Alienware Embedded System Control）切换显卡模式
// 逆向自 C:\Program Files (x86)\Alienware On-Screen Display\AWUserAlertMessage.exe
//   GSyncMsg::YesButton_Click → 构造 CPL_ControlMethod{ "SWUV", 0, 0 } → EMSC.dll!ControlMethod → DoExitWin(1)
// 结构体来自托管类型 .CPL_ControlMethod：
//   MethodName  byte[4]   [MarshalAs(FixedArray, SizeConst=4)]   → 内联 4 字节
//   argument    int32
//   returnData  int32
// 合计 12 字节，无填充。
//
// ⚠ 风险：这是固件级标记，写入后需要重启才生效；反向命令尚未验证（见 docs/09）。

using System;
using System.Runtime.InteropServices;

namespace AlienBridge.Bridge
{
    public static class GfxMode
    {
        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        public struct CPL_ControlMethod
        {
            public byte M0, M1, M2, M3;   // MethodName[4]
            public int Argument;
            public int ReturnData;

            public static CPL_ControlMethod FromName(string name, int argument = 0)
            {
                if (name == null || name.Length != 4)
                    throw new ArgumentException("EMSC 方法名必须是 4 个 ASCII 字符");
                var b = System.Text.Encoding.ASCII.GetBytes(name);
                return new CPL_ControlMethod { M0 = b[0], M1 = b[1], M2 = b[2], M3 = b[3], Argument = argument };
            }
        }

        // 导出为 cdecl（x86 版本函数尾部是 ret，无立即数）
        [DllImport("EMSC.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int ControlMethod(ref CPL_ControlMethod p);

        [DllImport("EMSC.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int IsLoadEMSCDriverState();

        /// <summary>EMSC 驱动是否就绪（1 = 已加载）</summary>
        public static bool DriverReady()
        {
            try { return IsLoadEMSCDriverState() == 1; }
            catch (DllNotFoundException) { return false; }
            catch (EntryPointNotFoundException) { return false; }
        }

        /// <summary>发送任意 4 字符 EMSC 方法。返回驱动给的 ReturnData。</summary>
        public static int Send(string methodName, int argument = 0)
        {
            var p = CPL_ControlMethod.FromName(methodName, argument);
            int rc = ControlMethod(ref p);
            // rc 为驱动返回码（0 通常表示成功），ReturnData 是固件回填值
            LastReturnCode = rc;
            LastReturnData = p.ReturnData;
            return p.ReturnData;
        }

        public static int LastReturnCode { get; private set; }
        public static int LastReturnData { get; private set; }

        /// <summary>切到性能模式（独显常开）。与 Dell 弹框点 Restart Now 等效，需重启生效。</summary>
        public static int SwitchToDiscrete() => Send("SWUV", 0);
    }
}