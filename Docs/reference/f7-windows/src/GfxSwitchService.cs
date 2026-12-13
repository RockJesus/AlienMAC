// GfxSwitchService.cs — 显卡切换的「流程层」：下发 → 重启 → 开机自检 → 失败回滚
//
// 为什么需要状态文件：
//   EMSC 的 ControlMethod 只是把固件标记翻一下，返回码 rc=1 只代表 IOCTL 送达（实测 ZZZZ/@AAA 也是 1），
//   真正的结果只有在重启后用 DISPLAYCONFIG 看内屏挂在谁身上才知道。
//   所以切换前先落盘「我想从 A 切到 B」，重启后服务启动时读回来自检。
//
// 状态文件：%ProgramData%\AlienBridge\gfx-pending.json
// 日志：    %ProgramData%\AlienBridge\gfx-switch.log

using System;
using System.IO;
using System.Text.Json;

namespace AlienBridge.Bridge
{
    public enum GfxVerifyResult { None, Applied, NotApplied, GaveUp, NoDriver }

    public sealed class GfxSwitchService
    {
        sealed class PendingRecord
        {
            public DateTime RequestedAtUtc { get; set; }
            public string From { get; set; } = "";
            public string To { get; set; } = "";
            public int Attempt { get; set; }
        }

        readonly string _dir;
        string PendingPath => Path.Combine(_dir, "gfx-pending.json");
        string LogPath => Path.Combine(_dir, "gfx-switch.log");

        static readonly object _gate = new object();

        /// <summary>App 内嵌确认条的触发标志（由 F7 钩子或界面按钮置位，页面轮询后显示）。</summary>
        public bool UiRequestPending { get; set; }

        /// <summary>最近一次自检结论，供界面显示。</summary>
        public GfxVerifyResult LastResult { get; private set; } = GfxVerifyResult.None;
        public string LastMessage { get; private set; } = "";

        public GfxSwitchService(string? dataDir = null)
        {
            _dir = dataDir ?? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "AlienBridge");
            Directory.CreateDirectory(_dir);
        }

        public GpuMode Current => DisplayTopology.Detect();

        /// <summary>下发切换（自动取反）。成功只代表命令送达，仍需重启。</summary>
        public bool RequestSwitch(out string error)
        {
            error = "";
            lock (_gate)
            {
                if (!GfxMode.DriverReady()) { error = "emsc-not-ready"; return false; }

                var from = DisplayTopology.Detect();
                if (from == GpuMode.Unknown) { error = "mode-unknown"; return false; }

                var to = DisplayTopology.Invert(from);
                var rec = new PendingRecord
                {
                    RequestedAtUtc = DateTime.UtcNow,
                    From = from.ToString(),
                    To = to.ToString(),
                    Attempt = 1
                };
                File.WriteAllText(PendingPath, JsonSerializer.Serialize(rec));

                int rc = GfxMode.Send("SWUV", 0);   // 唯一命令字，toggle 语义（已验证双向）
                if (GfxMode.LastReturnCode == 0)
                {
                    try { File.Delete(PendingPath); } catch { }
                    error = "ioctl-failed";
                    Log($"下发失败 from={from} to={to} rc={GfxMode.LastReturnCode}");
                    return false;
                }

                UiRequestPending = false;
                Log($"已下发 from={from} to={to} rc={GfxMode.LastReturnCode} returnData={rc}，等待重启");
                return true;
            }
        }

        /// <summary>开机后调用一次：判定上一次切换是否真的生效。</summary>
        public GfxVerifyResult ResolvePending()
        {
            lock (_gate)
            {
                if (!File.Exists(PendingPath))
                {
                    // 没有待验证记录，但仍然刷新一次当前状态
                    LastResult = GfxVerifyResult.None;
                    LastMessage = DisplayTopology.Label(Current);
                    return LastResult;
                }

                PendingRecord? rec;
                try { rec = JsonSerializer.Deserialize<PendingRecord>(File.ReadAllText(PendingPath)); }
                catch { rec = null; }

                if (rec == null)
                {
                    try { File.Delete(PendingPath); } catch { }
                    LastResult = GfxVerifyResult.GaveUp;
                    LastMessage = "待验证记录损坏，已清除";
                    Log(LastMessage);
                    return LastResult;
                }

                var now = DisplayTopology.Detect();
                Log($"开机自检: 期望={rec.To} 实际={now} (请求于 {rec.RequestedAtUtc:u})");

                if (now.ToString() == rec.To)
                {
                    try { File.Delete(PendingPath); } catch { }
                    LastResult = GfxVerifyResult.Applied;
                    LastMessage = $"上一次切换已生效：{DisplayTopology.Label(now)}";
                    Log(LastMessage);
                    return LastResult;
                }

                // 没切过去：可能是固件没执行（例如又按了原厂弹框）、也可能只切了一半
                if (rec.Attempt >= 2)
                {
                    try { File.Delete(PendingPath); } catch { }
                    LastResult = GfxVerifyResult.GaveUp;
                    LastMessage = $"连续两次切换未生效，已停止重试（当前 {now}）";
                    Log(LastMessage);
                    return LastResult;
                }

                LastResult = GfxVerifyResult.NotApplied;
                LastMessage = $"切换未生效（期望 {rec.To}，实际 {now}）";
                Log(LastMessage);
                return LastResult;
            }
        }

        /// <summary>确认未生效后，允许用户「再试一次」：直接重新下发并递增尝试次数。</summary>
        public bool RetrySwitch(out string error)
        {
            error = "";
            lock (_gate)
            {
                PendingRecord? rec = null;
                if (File.Exists(PendingPath))
                {
                    try { rec = JsonSerializer.Deserialize<PendingRecord>(File.ReadAllText(PendingPath)); } catch { }
                }
                int attempt = (rec?.Attempt ?? 0) + 1;

                if (!GfxMode.DriverReady()) { error = "emsc-not-ready"; return false; }
                var from = DisplayTopology.Detect();
                if (from == GpuMode.Unknown) { error = "mode-unknown"; return false; }

                rec = new PendingRecord
                {
                    RequestedAtUtc = DateTime.UtcNow,
                    From = from.ToString(),
                    To = DisplayTopology.Invert(from).ToString(),
                    Attempt = attempt
                };
                File.WriteAllText(PendingPath, JsonSerializer.Serialize(rec));

                GfxMode.Send("SWUV", 0);
                if (GfxMode.LastReturnCode == 0) { error = "ioctl-failed"; return false; }

                Log($"重试 #{attempt} from={from} to={rec.To}");
                return true;
            }
        }

        public object Status() => new
        {
            mode = Current.ToString(),
            label = DisplayTopology.Label(Current),
            driverReady = GfxMode.DriverReady(),
            pendingVerify = File.Exists(PendingPath),
            lastResult = LastResult.ToString(),
            lastMessage = LastMessage,
            uiRequestPending = UiRequestPending,
            paths = DisplayTopology.Query()
        };

        void Log(string msg)
        {
            try { File.AppendAllText(LogPath, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss}  {msg}{Environment.NewLine}"); }
            catch { }
        }
    }
}