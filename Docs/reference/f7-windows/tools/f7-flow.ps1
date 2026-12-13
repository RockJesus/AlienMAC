# f7-flow.ps1 — Fn+F7 内屏显卡切换：命令行版全流程（与 App 内实现一一对应）
#
#   -Action status   默认。显示当前模式 + 上一次切换到底生效没有（读状态文件 + DISPLAYCONFIG）
#   -Action switch   下发 EMSC "SWUV"（toggle 语义，双向都靠这一条），落盘待验证记录
#   -Action watch    常驻监听 Fn+F7，命中后提示确认再下发；配合 -Auto 直接下发
#
# 必须管理员运行（EMSC 的 DeviceIoControl 需要提权）。重启后请再跑一次 -Action status 复核。
# 注意：Dell 的 GSyncAlert 弹框与本脚本可以同时存在，两者都会 toggle，别在两个地方连点。

param(
    [ValidateSet('status', 'switch', 'watch')] [string]$Action = 'status',
    [switch]$Auto,
    [int]$Seconds = 0
)

$ErrorActionPreference = 'Stop'
$stateDir = Join-Path $env:ProgramData 'AlienBridge'
$pendingFile = Join-Path $stateDir 'gfx-pending.json'
$logFile = Join-Path $stateDir 'gfx-switch.log'
$null = New-Item -ItemType Directory -Path $stateDir -Force

function Write-Log([string]$m) {
    $line = ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m)
    Add-Content -LiteralPath $logFile -Value $line -Encoding utf8
}

# ───────────────── 判定：内屏挂在谁身上 ─────────────────
if (-not ('DispCfg7' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class DispCfg7
{
    [StructLayout(LayoutKind.Sequential)] struct LUID { public uint Low; public int High; }
    [StructLayout(LayoutKind.Sequential)] struct RATIONAL { public uint Num; public uint Den; }
    [StructLayout(LayoutKind.Sequential)] struct SOURCEINFO { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint statusFlags; }
    [StructLayout(LayoutKind.Sequential)] struct TARGETINFO
    { public LUID adapterId; public uint id; public uint modeInfoIdx; public uint outputTechnology;
      public uint rotation; public uint scaling; public RATIONAL refresh; public uint scanLineOrdering; }
    [StructLayout(LayoutKind.Sequential)] struct PATHINFO { public SOURCEINFO src; public TARGETINFO tgt; public uint flags; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct TARGETNAME
    { public uint type; public uint size; public LUID adapterId; public uint id; public uint flags;
      public uint outputTechnology; public ushort edidMfg; public ushort edidProd; public uint connector;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string friendly;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorPath; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct ADAPTERNAME
    { public uint type; public uint size; public LUID adapterId; public uint id;
      [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string adapterPath; }

    [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint f, out uint p, out uint m);
    [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint f, ref uint p, IntPtr paths, ref uint m, IntPtr modes, IntPtr t);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref TARGETNAME i);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref ADAPTERNAME i);

    // 返回 "NVIDIA|内屏|60.002" 这样的行，只含活动路径
    public static string Dump()
    {
        uint np, nm;
        if (GetDisplayConfigBufferSizes(2, out np, out nm) != 0) return "ERR";
        int ps = Marshal.SizeOf(typeof(PATHINFO));
        IntPtr pp = Marshal.AllocHGlobal((int)np * ps), pm = Marshal.AllocHGlobal((int)nm * 64);
        var sb = new System.Text.StringBuilder();
        try
        {
            if (QueryDisplayConfig(2, ref np, pp, ref nm, pm, IntPtr.Zero) != 0) return "ERR";
            for (int i = 0; i < np; i++)
            {
                var pi = (PATHINFO)Marshal.PtrToStructure((IntPtr)((long)pp + i * ps), typeof(PATHINFO));
                if ((pi.flags & 1) == 0) continue;
                var tn = new TARGETNAME(); tn.type = 2; tn.size = (uint)Marshal.SizeOf(typeof(TARGETNAME));
                tn.adapterId = pi.tgt.adapterId; tn.id = pi.tgt.id; DisplayConfigGetDeviceInfo(ref tn);
                var an = new ADAPTERNAME(); an.type = 4; an.size = (uint)Marshal.SizeOf(typeof(ADAPTERNAME));
                an.adapterId = pi.tgt.adapterId; an.id = pi.tgt.id; DisplayConfigGetDeviceInfo(ref an);
                string gpu = an.adapterPath == null ? "?" :
                    an.adapterPath.IndexOf("VEN_10DE", StringComparison.OrdinalIgnoreCase) >= 0 ? "NVIDIA" :
                    an.adapterPath.IndexOf("VEN_8086", StringComparison.OrdinalIgnoreCase) >= 0 ? "INTEL" : "?";
                string mon = tn.monitorPath ?? "";
                string who = (pi.tgt.outputTechnology == 11 || mon.IndexOf("AUO109D", StringComparison.OrdinalIgnoreCase) >= 0) ? "内屏"
                           : mon.IndexOf("DELD101", StringComparison.OrdinalIgnoreCase) >= 0 ? "外接" : "未知";
                string fr = pi.tgt.refresh.Den != 0 ? (pi.tgt.refresh.Num / (double)pi.tgt.refresh.Den).ToString("0.###") : "-";
                sb.AppendLine(gpu + "|" + who + "|" + fr);
            }
        }
        finally { Marshal.FreeHGlobal(pp); Marshal.FreeHGlobal(pm); }
        return sb.ToString();
    }

    // "Discrete" / "Hybrid" / "Unknown"
    public static string Mode()
    {
        foreach (var l in Dump().Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
        {
            var p = l.Split('|');
            if (p.Length >= 2 && p[1] == "内屏")
                return p[0] == "NVIDIA" ? "Discrete" : p[0] == "INTEL" ? "Hybrid" : "Unknown";
        }
        return "Unknown";
    }
}
'@
}

function Get-Mode { [DispCfg7]::Mode() }
function Get-ModeLabel([string]$m) {
    switch ($m) {
        'Discrete' { 'Discrete / 性能模式（内屏由独显直连）' }
        'Hybrid'   { 'Hybrid / 省电模式（内屏由核显驱动，独显按需）' }
        default    { 'Unknown（内屏未在活动路径中，可能关盖/熄灭）' }
    }
}

# ───────────────── EMSC 通道 ─────────────────
if (-not ('Emsc' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Emsc
{
    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct CPL { public byte M0, M1, M2, M3; public int Arg; public int Ret; }

    [DllImport("EMSC.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int ControlMethod(ref CPL p);

    [DllImport("EMSC.dll", CallingConvention = CallingConvention.Cdecl)]
    public static extern int IsLoadEMSCDriverState();

    public static CPL Make(string name, int arg)
    {
        var b = System.Text.Encoding.ASCII.GetBytes(name);
        return new CPL { M0 = b[0], M1 = b[1], M2 = b[2], M3 = b[3], Arg = arg, Ret = 0 };
    }
}
'@
}

function Send-Swuv {
    $p = [Emsc]::Make('SWUV', 0)
    $rc = [Emsc]::ControlMethod([ref]$p)
    Write-Log "下发 SWUV rc=$rc returnData=$($p.Ret)"
    return $rc
}

# ───────────────── 状态文件 ─────────────────
function Save-Pending([string]$from, [string]$to, [int]$attempt) {
    [pscustomobject]@{
        requestedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
        from           = $from
        to             = $to
        attempt        = $attempt
    } | ConvertTo-Json | Set-Content -LiteralPath $pendingFile -Encoding utf8
}
function Read-Pending {
    if (-not (Test-Path -LiteralPath $pendingFile)) { return $null }
    try { Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json } catch { return $null }
}

# ───────────────── status ─────────────────
function Show-Status {
    $cur = Get-Mode
    "当前模式 : $cur  —— $(Get-ModeLabel $cur)"
    "活动路径 :"
    foreach ($l in ([DispCfg7]::Dump() -split "`r?`n" | Where-Object { $_ })) {
        $p = $l -split '\|'
        "   {0,-7} -> {1,-4} {2}" -f $p[0], $p[1], $p[2]
    }

    $pend = Read-Pending
    if ($pend) {
        ""
        "有未闭环的切换请求：$($pend.from) -> $($pend.to)（第 $($pend.attempt) 次，$($pend.requestedAtUtc)）"
        if ($cur -eq $pend.to) {
            "  ✅ 已生效。清除记录。"
            Remove-Item -LiteralPath $pendingFile -Force
            Write-Log "自检通过 期望=$($pend.to) 实际=$cur"
        } elseif ($cur -eq $pend.from) {
            "  ❌ 未生效（还是原模式）。可以 -Action switch 重试，或再跑一次 -Action status 复核。"
            Write-Log "自检未生效 期望=$($pend.to) 实际=$cur"
        } else {
            "  ⚠ 状态既不是 from 也不是 to（$cur），可能被原厂弹框又 toggle 了一次。"
        }
    } else {
        ""
        "没有待验证的切换请求（说明上次切换已闭环，或从未发起）。"
    }

    ""
    $ready = $null
    try { $ready = [Emsc]::IsLoadEMSCDriverState() } catch { $ready = 'EMSC.dll 未加载' }
    "EMSC 驱动就绪: $ready    （1 = 就绪）"
}

# ───────────────── switch ─────────────────
function Do-Switch {
    $cur = Get-Mode
    if ($cur -eq 'Unknown') { "内屏不在活动路径里，无法判定方向，已中止。"; return }
    $to = if ($cur -eq 'Discrete') { 'Hybrid' } else { 'Discrete' }
    "即将下发：$cur -> $to   （SWUV 是 toggle，同一个命令双向用）"

    Save-Pending $cur $to 1
    $rc = Send-Swuv
    if ($rc -eq 0) {
        Remove-Item -LiteralPath $pendingFile -Force
        "❌ DeviceIoControl 失败（rc=0），命令没送到驱动。确认 EMSC 驱动在跑、且本窗口是管理员。"
        return
    }
    "✅ 已送到驱动（rc=$rc）。重启后生效。"
    "重启完请跑：  .\f7-flow.ps1 -Action status"
}

# ───────────────── watch（F7 钩子） ─────────────────
if ($Action -eq 'watch') {
    if (-not ('GfxWatch' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
public static class GfxWatch
{
    public static volatile bool F7Hit;
    delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential)] struct KBD { public uint vk, scan, flags, time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct MSG { public IntPtr hwnd; public uint message; public UIntPtr w, l; public uint time; public int x, y; }

    [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookExW(int id, HookProc fn, IntPtr hMod, uint tid);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr h, int code, IntPtr wp, IntPtr lp);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandleW(string n);
    [DllImport("user32.dll")] static extern int GetMessageW(out MSG m, IntPtr h, uint a, uint b);
    [DllImport("user32.dll")] static extern bool TranslateMessage(ref MSG m);
    [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref MSG m);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

    static HookProc _proc; static IntPtr _hook; static uint _last; static DateTime _at = DateTime.MinValue;

    public static bool Start()
    {
        var t = new Thread(() =>
        {
            _proc = Hook;
            _hook = SetWindowsHookExW(13, _proc, GetModuleHandleW(null), 0);
            if (_hook == IntPtr.Zero) return;
            MSG m;
            while (GetMessageW(out m, IntPtr.Zero, 0, 0) > 0) { TranslateMessage(ref m); DispatchMessageW(ref m); }
        }) { IsBackground = true, Name = "GfxWatch" };
        t.SetApartmentState(ApartmentState.STA);
        t.Start();
        Thread.Sleep(300);
        return _hook != IntPtr.Zero;
    }

    static IntPtr Hook(int code, IntPtr wp, IntPtr lp)
    {
        if (code >= 0)
        {
            int msg = (int)wp;
            if (msg == 0x0100 || msg == 0x0104)
            {
                var k = (KBD)Marshal.PtrToStructure(lp, typeof(KBD));
                if (k.vk == 0xFF)
                {
                    if (k.scan == _last && (DateTime.Now - _at).TotalMilliseconds < 100) return CallNextHookEx(IntPtr.Zero, code, wp, lp);
                    _last = k.scan; _at = DateTime.Now;
                    if (k.scan == 0x39) F7Hit = true;     // Fn+F7
                }
            }
        }
        return CallNextHookEx(IntPtr.Zero, code, wp, lp);
    }
}
'@
    }

    if (-not [GfxWatch]::Start()) { "❌ 键盘钩子安装失败。"; return }
    "已开始监听 Fn+F7（Ctrl+C 退出）。当前模式：$(Get-Mode)"
    if (-not $Auto) { "命中后会在这里询问确认；加 -Auto 则不询问。" }
    $deadline = if ($Seconds -gt 0) { (Get-Date).AddSeconds($Seconds) } else { [datetime]::MaxValue }

    while ((Get-Date) -lt $deadline) {
        if ([GfxWatch]::F7Hit) {
            [GfxWatch]::F7Hit = $false
            $cur = Get-Mode
            $to = if ($cur -eq 'Discrete') { 'Hybrid' } else { 'Discrete' }
            ""
            "[F7] $cur -> $to"
            if (-not $Auto) {
                $ans = Read-Host "确认切换？输入 y 下发，其它键跳过"
                if ($ans -ne 'y') { "已跳过。"; continue }
            }
            Do-Switch
            ""
            "继续监听…"
        }
        Start-Sleep -Milliseconds 80
    }
    return
}

switch ($Action) {
    'status' { Show-Status }
    'switch' { Do-Switch }
}