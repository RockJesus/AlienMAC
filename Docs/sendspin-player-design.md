# Sendspin 客户端落地设计（AlienMAC → Music Assistant 播放器）

> 目标：把本机实现为 Music Assistant（MA）的一个 **Sendspin 播放器客户端**，在 MA / HA 中作为网络扬声器被发现、配对、推送音频播放。
> 依据规范：`github.com/Sendspin/spec`（connection.md / messaging.md / pairing.md / roles/player/v1.md）。
> 本文是首版（M1–M3）落地设计；M4 为后续扩展。

## 1. 结论与定位

- 本机扮演 **Sendspin Client / player 角色**，不是 MA Server，也不写 HA 自定义 `media_player` 集成。
- **部署形态：仅内嵌在 AlienMAC App 内**，不拆独立客户端、不单独出包。
- 现有 WebView + APlayer 的 QQ 兜底播放器**保持独立**，不与 Sendspin 音频管线耦合。Sendspin 是一条新的原生 Swift 音频通道。
- 音频解码/播放必须在原生侧完成：WebView 的 HTMLAudio 无法解析 Sendspin 的 PCM/FLAC 二进制块，也实现不了 Noise 握手、时钟同步与环形缓冲。
- **音频目标：比特完美（bit-perfect）**——渲染链不重采样、不做有损转码、不改样本位深、不插入数字处理；解码后的样本原样到达输出设备。约束见第 4 节。

## 2. 首版能力边界（M1–M3）

| 维度 | 首版实现 | 二期（M4） |
|---|---|---|
| 角色 | `player@v1` | `controller@v1`、`metadata@v1`、`artwork@v1`、`visualizer@v1`、`color@v1` |
| 连接方式 | Client-initiated：mDNS 浏览 `_sendspin-server._tcp.local.`（8927，path `/sendspin`）后主动连 WebSocket | Server-initiated：本机监听 8928 + 广播 `_sendspin._tcp.local.` |
| 配对方法 | 仅 `pairing_psk`（规范强制 client 实现） | `dynamic_pairing_code`、`static_pairing_code`（含 CPace PAKE） |
| 音频编码 | 仅 `pcm`：16/24-bit 小端有符号整数，44100/48000 Hz，1/2 声道；样本直通 | `flac` 无损裸帧流解码（解码后样本仍直通）；`opus` 有损，bit-perfect 链路不采用 |
| 同步 | TimeFilter（二维 Kalman）+ 缓冲水位 + 迟到帧丢弃；**不改样本** | 软校正/插帧删帧会改动样本，与 bit-perfect 冲突，留作非完美模式下的可选项 |
| 播放控制 | 上报 `volume`/`muted` 状态；bit-perfect 模式下数字增益固定 1.0，远程 volume 不在样本上衰减（音量交外部功放/物理旋钮） | seek、next/prev、暂停/继续（controller 角色）；远程数字音量作为独立"非直通模式"开关 |
| 输出 | **系统默认输出设备**；启动时核对设备采样率与源格式匹配，不匹配则标注非直通并提示 | 输出设备选择、AirPlay、NowPlaying/锁屏远程控制 |
| 界面 | App 内：服务器 mDNS 发现列表、连接/配对状态、配对 token 展示与复制、当前曲目/播放态 | 输出设备切换 UI、进阶音频设置 |
| 多声道 | 不支持 `multichannel_group` | 立体声组/多声道映射 |
| 源角色 | 不做 `source`（本地 Line-in/麦回传） | — |

首版 `unpaired_access` 默认关闭：必须配对后才允许 `playback`；是否放开由设置项决定。

## 3. 协议关键事实（实现必须遵守）

### 3.1 连接与握手时序
1. Client → Server：`client/init`（明文 text，JSON）
2. Server → Client：`server/init`（明文 text）
3. Server → Client：`noise/handshake` msg1（明文 text，base64url Noise 字节）
4. Client → Server：`noise/handshake` msg2（明文 text）
5. 双方切 Noise transport；此后全部为 WebSocket **binary**，首字节为消息类型。
6. Server → Client：`server/hello`（加密）
7. Client → Server：`client/hello`（加密）
8. Server → Client：`server/activate`（加密）

- 明文握手消息是 text JSON；加密通道建立后 JSON 走 binary type `0`。
- 未收到首个 `server/activate` 前，client 不发业务消息（`client/goodbye` 除外）。

### 3.2 Noise 加密
- 模式：`KKpsk2`；**Server 是 Noise initiator，Client 是 responder**（与谁先开 WebSocket 无关）。
- 套件首版只实现 `25519_ChaChaPoly_SHA256`；`25519_AESGCM_SHA256` 二期。
- 身份：Curve25519 静态公钥 base64url（无填充，43 字符）即 `client_id` / `server_id`；私钥 CSPRNG 生成、持久化。
- PSK 三类：`lt` 长期 / `pr` 配对 / `sn` Sentinel。msg1 携带 `psk_id` + `psk_category`，client 选匹配 PSK；miss 回退 Sentinel。
  - Sentinel PSK = `SHA-256("sendspin-sentinel-psk-v1")`；psk_id 为公布常量。
  - `psk_id = base64url(SHA-256("sendspin-psk-id-v1" || PSK))`。
- Prologue = 线上原始字节的 `client/init` 后接 `server/init`（按收发原始 JSON 字节哈希，不能重编码）。
- 防重放：Noise 每方向传输计数器；重复/乱序 AEAD 解密失败即静默断连。
- 重握手：server 可在当前通道内重跑 Noise 换会话密钥；连接状态、缓冲、time filter 跨重握手保留。

### 3.3 消息信封与二进制类型
- JSON 信封：`{ "type": "...", "payload": { ... } }`；未认识的字段/类型必须忽略，不报错。
- 解密后 binary 首字节为类型：
  - `0` JSON；`1` 分片重组；`4`–`7` player；`8`–`11` artwork；`12`–`15` source；`16`–`23` visualizer。
- 分片（type 1）：首片 `[1][flags][orig_type][data]`，后续片 `[1][flags][data]`；flags bit1=首片、bit0=末片；单方向同时只允许一片在途。
- 单条 Noise 传输消息上限 65535 B，扣 16 B AEAD tag + 1 B 类型字节。

### 3.4 时钟同步
- `client/time{client_transmitted}` ↔ `server/time{client_transmitted, server_received, server_transmitted}`。
- 有效 burst：≥8 条且无超时；只从有效 burst 取 `max_error>0` 中最低一条喂滤波器；相邻 burst 间隔 ≤10 s。
- 测量（T1 发、T2 收、T3 发、T4 收，µs）：
  - `measurement = ((T2-T1)+(T3-T4))/2`
  - `max_error = ((T4-T1)-(T3-T2))/2`
- 滤波器参数：`process_std_dev=0.0`、`drift_process_std_dev=1e-11`、`forget_factor=2.0`、`adaptive_cutoff=3.0`、`min_samples=100`、`drift_significance_threshold=2.0`、`max_error_scale=0.5`；状态 `offset/drift/P_oo/P_od/P_dd/last_update/count/use_drift`。
- 换算：
  - `compute_server_time(t) = t + round(offset + d*(t-last_update))`
  - `compute_client_time(t) = round((t - offset + d*last_update)/(1+d))`
- player/source 角色激活后，time filter `count≥1` 才发首个 `client/state`。
- 参考实现：`github.com/Sendspin/time-filter`（C++），按公式移植。

### 3.5 Player 音频块（binary type 4）
- 字节布局：`[0]=4`；`[1..8]` timestamp（BE int64，µs，server 时钟首样本应播放时刻）；`[9..12]` send_ahead（BE uint32，µs）；其余为编码音频。短于 13 B 即协议错误。
- 播放时刻换算：server timestamp → 本地时钟（TimeFilter），再减 `output_delay_ms`；`send_ahead` 仅用于估算到达延迟，不参与调度。
- PCM：小端有符号整数（补码），24-bit 为每样本 3 B；交错声道。
- FLAC：每块一或多完整帧，`codec_header`（标准 Base64，含 `fLaC` 标记 + STREAMINFO）；Opus：每块恰好一个 RFC6716 包。
- 音量：`amplitude = (volume/100)^1.5`，改动走短 ramp 避免爆音；volume 与 mute 独立。
- 缓冲记账：只计每块 13 B 头 + 编码载荷；`buffer_capacity` 为在途字节硬上限。

### 3.6 流生命周期
- `stream/start`：启动/更新流配置；`stream/clear`：清缓冲（seek/跳曲），可带 `from_timestamp` 只清其后；`stream/end`：结束流、停输出清缓冲。
- 自然换曲不发 `stream/end`（保 gapless/交叉淡化）；暂停才结束 player 流，恢复时重新 `stream/start`。
- `group/update{playback_state, group_id, group_name}`；暂停组上报 `stopped`。

### 3.7 配对（pairing_psk 流程）
- 强制 client 支持；配对 PSK 为长期、CSPRNG、可与多台 server 配对，不被单次配对消耗。
- 时序：Noise 以 pairing PSK 完成 → `server/activate{activities:['pairing'], pairing:{method:'pairing_psk'}}` → `client/pair-init` → `client/pair-finalize{long_term_psk}`（直传，非 wrap）→ `server/pair-finalize` → 落库记录。
- 落库：long-term PSK + `server_id`，至少 5 条 LRU；不可淘汰当前在连记录。
- Pairing token（版本 0）：`payload = client_key(32B) || pairing_psk(32B)`，`SP:0` + base32（去 padding、`2→9` 转写）；操作员把 token 录入 MA。
- `pairing_index`：自上次 Noise 握手以来收到的 pairing `server/activate` 序号；`client/pair-init`/`pair-pending` 必须携带。

## 4. Bit-perfect 音频管线约束

目标：解码后的样本**原样到达输出设备**，渲染链不引入重采样、有损转码、位深变换、数字增益或样本增删。

### 4.1 节点链路
- **绕开 `mainMixerNode`**：`AVAudioMixerNode` 会做采样率转换与声道上下混，破坏直通；管线为「源缓冲 → 输出节点」直连，不挂主混音器。
- 连接格式显式指定为当前流的 PCM 格式（采样率、声道、位深、交错方式），不依赖引擎默认转换。
- 链路上不挂 EQ、增益、均衡、空间音频、混响等任何处理节点；不加 `AVAudioConverter` 做格式转换。

### 4.2 采样率与位深匹配
- 启动/换流时查询输出设备当前采样率；与源格式一致才直通播放。
- 设备不支持源采样率时：不静默重采样；在界面/日志标注「当前链路非 bit-perfect」，并优先提示切换到支持该采样率的输出设备（首版系统默认设备，二期可手动选设备）。
- 位深按源格式直通；不把 16/24-bit 上混到 32-bit 浮点再下发，避免不必要的量化变换。

### 4.3 音量与静音
- bit-perfect 模式下数字增益固定 `1.0`：远程 `volume` 命令只更新上报状态，**不衰减样本**；响度控制交给外部功放 / 物理旋钮。
- `mute` 作为硬静音（停止向设备提交样本或提交全零帧），与直通模式隔离；后续如需数字音量，做成独立「非直通模式」开关，默认关闭。

### 4.4 同步与缓冲不改样本
- 时钟偏差只用调度时刻（何时提交缓冲）来对齐，**不做插帧/删帧/变调/变速**；迟到帧直接丢弃。
- 缓冲水位、underrun 恢复只调整提交时机，不改写已入队样本。
- 稳态 ±1 ms 精校所需的样本级软校正归入非完美模式，首版不实现。

### 4.5 系统侧注意事项
- 关注 macOS 输出设备的音频增强、音量平衡、EQ 等全局开关；bit-perfect 链路不主动启用任何系统音效处理。
- 采样率变化（换曲 44.1k ↔ 48k）若需切换设备格式，走引擎重配置，并在日志记录链路是否保持直通。

## 5. Swift 模块清单（新目录 `Sources/Sendspin/`）

> 工程为 XcodeGen，`Sources` 目录递归编入，新增文件无需改 `project.yml`。部署目标 macOS 12，Swift 5.9，arm64 + x86_64。

| 文件 | 职责 | 关键类型/接口 |
|---|---|---|
| `SendspinIdentity.swift` | 身份与凭据：X25519 静态密钥对、pairing PSK、LT PSK 记录；client_id 派生；Sentinel 常量；psk_id 计算 | `SendspinIdentity`、`PairingRecord`、`CredentialStore` 接入 KeychainStore |
| `NoiseCipherState.swift` | 单方向 AEAD 加解密 + 计数器防重放；HKDF 派生密钥 | `CipherState`（ChaChaPoly） |
| `NoiseHandshake.swift` | KKpsk2 握手状态机（responder）：mixHash/mixKey、读 msg1 选 PSK、输出 msg2 `{}`、转 transport；prologue 绑定 | `HandshakeState`、`NoiseSuite` |
| `SendspinTransport.swift` | WebSocket 连接；text/binary 分流；Noise 加解密封装；分片重组；mDNS 浏览 server | `SendspinTransport`、`ServiceBrowser`(NWBrowser) |
| `SendspinMessages.swift` | 信封与全部核心/pairing 消息模型编解码；binary 类型分发；音频块头解析 | 消息 struct、`MessageCodec` |
| `TimeFilter.swift` | 二维 Kalman 时钟滤波器；burst 收集；server↔client 时钟换算 | `TimeFilter` |
| `PlayerPipeline.swift` | 音频块队列与缓冲记账；PCM 帧组装；迟到帧丢弃；水位/underrun 恢复；不改写样本 | `AudioChunkQueue` |
| `AudioEngine.swift` | bit-perfect 直通输出：绕开 mainMixerNode、源格式直连 outputNode；无重采样/无转换器；增益固定 1.0；mute 硬静音；采样率匹配核对与非直通标注；格式协商（首版仅 PCM）；输出延迟上报 | `SendspinAudioEngine` |
| `PairingManager.swift` | pairing_psk 状态机；pairing_index；token 生成与展示；abort 理由；记录落库/淘汰 | `PairingManager` |
| `SendspinClient.swift` | 顶层编排状态机：发现→连接→Noise→hello→activate→ready/streaming；activities/角色仲裁；available 上报；重连 backoff；对外发布播放状态（ObservableObject 或 Combine 回调） | `SendspinClient`（单例） |
| `Views/SendspinPanel.swift` | App 内面板：mDNS 发现的 server 列表、选中连接、配对/播放状态、配对 token（SP:0）展示与复制、当前曲目/封面占位、直通状态标注 | `SendspinPanel`（SwiftUI） |
| `ViewModels/SendspinViewModel.swift` | 桥接 `SendspinClient` 状态到 SwiftUI：服务器列表、连接态、配对态、曲目元数据、错误提示；供面板观察 | `SendspinViewModel`（ObservableObject） |

### 持久化映射（复用现有组件）
- `KeychainStore`：身份私钥、pairing PSK、long-term PSK 记录（敏感材料）。
- `SettingsStore`：设备名、音量、muted、`output_delay_ms`、last-playback `server_id`、`unpaired_access` 开关、偏好格式。
- 新增链接框架：`AVFoundation`、`AudioToolbox`（在 `OTHER_LDFLAGS` 补 `-framework AVFoundation -framework AudioToolbox`）；`CryptoKit` 为系统框架直接 import。

## 6. 与现有 App / 播放器的关系

- 现有 `Resources/player`（APlayer + WebView）QQ 兜底线不动；Sendspin 状态（曲名/封面/播放态）后续可桥给它显示，但音频不走 HTMLAudio。
- 复用经验：LanBeacon/LanPeerService 的 Network 浏览与广播、日志惯例、设置/密钥存储。
- 不引入 WebView 承载 Sendspin 协议；协议层与 UI 解耦，便于单测。

## 7. 风险与难点

1. **Noise KKpsk2 手写状态机（最高风险）**：CryptoKit 只提供 X25519 / ChaChaPoly / AES-GCM / SHA256 / HKDF 原语，无现成 Noise 框架；需自己实现 SymmetricState/HandshakeState。参考 `swift-libp2p` 的 `P2PSecurityNoise` 状态机拆分（其为 XX 模式，需改 KKpsk2 + psk2）。先隔离 Noise 层写单测，再与真实 MA server 联调。
2. **FLAC 裸帧流解码**：CoreAudio `AudioConverter` 不吃裸 FLAC 帧；首版只协商 PCM 规避。二期若上 FLAC，需评估 libFLAC 流式解码或容器封装方案。
3. **Opus**：macOS 无系统 Opus 解码器；二期需带第三方解码库并评估专利风险。
4. **时钟同步精度**：首版按 spec 公式移植 Kalman；稳态 ±1 ms 软校正留二期（软校正需改样本，与 bit-perfect 冲突，归入非完美模式）。
5. **重连/多 server 仲裁**：首版单 server；多 server activities 优先级仲裁（playback > pairing）按 connection.md 规则二期补。
6. **bit-perfect 受输出设备约束**：源采样率/位深若输出设备不支持，CoreAudio 会重采样破坏直通；引擎必须核对设备格式并显式标注非直通，不能静默转换。
7. **macOS 全局音频处理**：系统 EQ、音量平衡、空间音频等可能旁路不掉；需在界面/文档提示用户关闭，链路本身不主动启用任何音效处理。

## 8. 阶段计划

- **M1 协议骨架**：身份、Noise、传输、消息编解码、TimeFilter；完成握手与 hello/activate，连上 MA 但不激活 player。单测覆盖 Noise 向量与消息编解码。
- **M2 player 出声（直通）**：PCM 直通管线（绕开 mixer、源格式直连 output）、缓冲水位、状态上报；MA 推歌本机 bit-perfect 播放，音量不做数字衰减。
- **M3 配对闭环**：pairing_psk 全流程、记录持久化与淘汰、token 展示、unpaired 开关、断线重连 backoff。
- **M4 扩展**：FLAC 无损直通、controller 控制、metadata/artwork/visualizer/color 角色、非完美模式下的软校正多房间对齐、锁屏媒体控制、输出设备选择、server-initiated 连接。

## 9. 已确认决策

1. **MA Sendspin player provider 已开启**；server 地址由 mDNS 自动发现，无需手填。
2. **输出设备用系统默认**；不固定 DAC。直通可行性以默认设备当前采样率/位深为准，不匹配时界面标注非直通。
3. **App 内提供 UI**：服务器发现列表、连接/配对状态、配对 token 展示与复制、播放状态；不做纯日志/配置文件驱动。
4. 仅内嵌 AlienMAC App，不拆独立客户端。

### 接入现有界面
- 面板 `SendspinPanel` 挂进主界面导航（参照 `LanPanel` 的 PillSegmented / 卡片风格与 `PanelMetrics` 间距）；状态经 `SendspinViewModel` 桥接 `SendspinClient`。
- 发现走 `NWBrowser` 浏览 `_sendspin-server._tcp.local.`，列表展示 name / 地址 / path；手动刷新与自动发现并列。
- 配对 token（`SP:0...`）在面板内等宽字体展示 + 一键复制；已配对 server 显示已连接/曲目，未配对显示配对入口。

### 开工备注
- 联调时以局域网内实际 MA server 为准；Noise 握手与音频块先在本机单测覆盖，再对真实 server 验证。
- 首版不接现有 WebView 播放器的界面元素；Sendspin 状态独立展示。
