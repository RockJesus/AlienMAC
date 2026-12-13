// GfxHotkey.cs — 只监听 Fn+F7（内屏显卡切换）与 Fn+F6 的低层键盘钩子
//
// 事实（见 docs/07-fn-keys.md）：
//   Fn+F7 → vk=0xFF, scan=0x39；Fn+F6 → vk=0xFF, scan=0x43
//   钩子吞掉 scan 码无效 —— 原厂动作在 EC/固件层已经完成，钩子只能"知情"，不能"阻止"。
//   所以：装了本钩子之后，Dell 的 GSyncAlert 弹框仍然会弹。
//   要由 App 独占 F7，必须先把 AWUserAlertMessage.exe 改名（tools/alert-toggle.ps1 -Action rename），
//   否则会出现"两个确认框"。这一点在 docs/10 里写清楚了。

using System;
using System.Runtime.InteropServices;
using System.Threading;

namespace AlienBridge.Bridge
{
    public sealed class GfxHotkey : IDisposable
    {
        public const uint SCAN_F6 = 0x43;
        public const uint SCAN_F7 = 0x39;

        const int WH_KEYBOARD_LL = 13;
        const int WM_KEYDOWN = 0x0100, WM_SYSKEYDOWN = 0x0104, WM_QUIT = 0x0012;

        delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        struct KBDLLHOOKSTRUCT { public uint vkCode, scanCode, flags, time; public UIntPtr dwExtraInfo; }
        [StructLayout(LayoutKind.Sequential)]
        struct MSG { public IntPtr hwnd; public uint message; public UIntPtr wParam, lParam; public uint time; public int x, y; }

        [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookExW(int id, HookProc fn, IntPtr hMod, uint tid);
        [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr h);
        [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr h, int code, IntPtr wp, IntPtr lp);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string n);
        [DllImport("user32.dll")] static extern int GetMessageW(out MSG m, IntPtr h, uint a, uint b);
        [DllImport("user32.dll")] static extern bool TranslateMessage(ref MSG m);
        [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref MSG m);
        [DllImport("user32.dll")] static extern bool PostThreadMessageW(uint tid, uint msg, IntPtr wp, IntPtr lp);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

        /// <summary>按下 Fn+F7（内屏显卡切换）。</summary>
        public event Action F7Pressed;
        /// <summary>按下 Fn+F6（同属显卡相关，默认不做动作，留给上层）。</summary>
        public event Action F6Pressed;

        HookProc _proc;
        IntPtr _hook;
        uint _tid;
        Thread _thread;
        uint _lastScan = 0xFFFF;
        DateTime _lastAt = DateTime.MinValue;

        public void Start()
        {
            if (_thread != null) return;
            _thread = new Thread(Loop) { IsBackground = true, Name = "GfxHotkey" };
            _thread.SetApartmentState(ApartmentState.STA);
            _thread.Start();
            var spin = 0;
            while (_tid == 0 && spin++ < 200) Thread.Sleep(10);
        }

        void Loop()
        {
            _tid = GetCurrentThreadId();
            _proc = Hook;
            _hook = SetWindowsHookExW(WH_KEYBOARD_LL, _proc, GetModuleHandleW(null), 0);
            if (_hook == IntPtr.Zero) { _tid = 0; return; }   // 失败不抛，交给上层看 DidInstall
            MSG m;
            while (GetMessageW(out m, IntPtr.Zero, 0, 0) > 0) { TranslateMessage(ref m); DispatchMessageW(ref m); }
            UnhookWindowsHookEx(_hook);
        }

        public bool Running => _hook != IntPtr.Zero;

        IntPtr Hook(int code, IntPtr wp, IntPtr lp)
        {
            if (code < 0) return CallNextHookEx(IntPtr.Zero, code, wp, lp);
            int msg = (int)wp;
            if (msg != WM_KEYDOWN && msg != WM_SYSKEYDOWN) return CallNextHookEx(IntPtr.Zero, code, wp, lp);

            var k = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lp, typeof(KBDLLHOOKSTRUCT));
            if (k.vkCode != 0xFF) return CallNextHookEx(IntPtr.Zero, code, wp, lp);   // Fn 组合统一走 0xFF

            // 同一物理按键会重复上报两次，100ms 内同扫描码只算一次
            if (k.scanCode == _lastScan && (DateTime.Now - _lastAt).TotalMilliseconds < 100)
                return CallNextHookEx(IntPtr.Zero, code, wp, lp);
            _lastScan = k.scanCode; _lastAt = DateTime.Now;

            try
            {
                if (k.scanCode == SCAN_F7) F7Pressed?.Invoke();
                else if (k.scanCode == SCAN_F6) F6Pressed?.Invoke();
            }
            catch { /* 回调异常不能打断钩子链 */ }

            return CallNextHookEx(IntPtr.Zero, code, wp, lp);   // 永远不吞
        }

        public void Dispose()
        {
            if (_tid != 0) PostThreadMessageW(_tid, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
            _thread?.Join(500);
            _thread = null;
        }
    }
}