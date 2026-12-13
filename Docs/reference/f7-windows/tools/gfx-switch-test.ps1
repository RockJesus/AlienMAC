# 显卡模式切换测试（EMSC ControlMethod "SWUV"）
# 默认只做自检（不写入）。加 -Apply 才真正下发命令。
param([switch]$Apply, [int]$Argument = 0, [switch]$Reboot)

$ErrorActionPreference = 'Stop'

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
        var p = new CPL { M0 = b[0], M1 = b[1], M2 = b[2], M3 = b[3], Arg = arg, Ret = 0 };
        return p;
    }
}
'@

"=== 自检 ==="
"EMSC.dll 加载: OK"
$ready = [Emsc]::IsLoadEMSCDriverState()
"驱动就绪(IsLoadEMSCDriverState): $ready"
$null = 0
$p = [Emsc]::Make('SWUV', $Argument)
"将发送结构体: MethodName='SWUV' Argument=$($p.Arg) ReturnData=$($p.Ret)  大小=$([System.Runtime.InteropServices.Marshal]::SizeOf([type][Emsc+CPL])) 字节"

if (-not $Apply) {
    ""
    "（只自检，未写入。要真正下发请加 -Apply）"
    return
}

"=== 下发 ControlMethod('SWUV', $Argument) ==="
$ret = [Emsc]::ControlMethod([ref]$p)
"驱动返回码: $ret"
"固件回填 ReturnData: $($p.Ret)"

if ($Reboot) {
    "5 秒后重启…"
    Start-Sleep -Seconds 5
    shutdown /r /t 0
} else {
    ""
    "命令已下发。重启后生效（本脚本未自动重启，加 -Reboot 可自动重启）。"
}