# SideLantern 无线副屏接口

iPad 用户在选定主机后主动选择「只连主屏」「只连副屏」或「扩展模式」。打开客户端可以查询模式状态，只有用户选定模式才会请求串流。普通 Moonlight 客户端继续使用 GameStream 的应用选择流程。

- `primary` 串流 Windows 当前主显示器。
- `secondary` 串流目标副屏，允许 Windows 临时停用主屏，结束后恢复原布局。活动显示器只能包含主屏和目标副屏，目标副屏也可以在连接时才启用。
- `extend` 串流目标副屏。目标已扩展时直接使用，尚未启用时由主机启用并加入原有布局。校验原有活动显示器的设置后开始串流。

## 客户端协议

使用配对后已有的 GameStream HTTPS 端口、客户端证书和服务端证书校验。`GET /sidelantern/v1/stream-modes` 返回 GameStream XML，根节点有 `status_code="200"` 和 `version="1"`。每个 `mode` 节点有 `id`、`available`（`1` 或 `0`）、`reason` 和可选元数据 `is_virtual`（`1` 表示非加入模式下该可用目标为受管理的虚拟显示器，否则为 `0`）。当目标当前处于活动状态且上报有效桌面分辨率时，`mode` 节点额外返回 `width` 和 `height` 属性。可用时原因是空字符串。旧主机可以继续使用普通桌面串流。

开始桌面串流时，iPad 选用 `/applist` 中的 `Desktop` 条目，并在现有 `/launch` 或 `/resume` 请求的参数中追加 `sidelantern_mode=primary|secondary|extend`。主机再次检查模式和显示器状态。成功时沿用现有的 RTSP 会话地址。拒绝时 `status_code` 为非 200，`sidelantern_reason` 为稳定的原因代码。发现接口只描述当前状态，串流请求本身决定是否能够开始。

第一台设备决定采集哪块屏幕。后续设备通过 `/resume` 加入正在运行的应用，共享当前采集画面，也可使用普通 Moonlight 入口。新请求带上的选屏模式只在启动第一路串流时生效。模式发现返回 `join_current="1"` 时，客户端可显示「加入当前串流」。显式选定的显示器按稳定 ID 固定。若主机为串流临时改了显示布局，所有共享该画面的会话都会持有布局，最后一路结束后恢复。首路申请失败或协商超时也会恢复布局。

副屏模式优先使用主机明确选定的非主屏目标。没有此类配置时，通过 Windows 显示设备的硬件 ID 识别 MttVDD，自动选取唯一可用的输出。驱动已提供可用输出但输出未启用时，连接时可自动加入 Windows 扩展布局。驱动尚未提供输出时，需先在驱动控制面板启用一个。若出现多个可用虚拟输出，需在主机选定其中一个。处于镜像布局的输出需先改为独立输出。首路串流选择 `primary` 时解析当前主显示器。失败原因包括 `unknown_mode`、`primary_display_unavailable`、`secondary_display_unavailable`、`multiple_secondary_displays`、`other_displays_active`、`display_preparation_failed` 和 `unsupported_platform`。

当主机配置项 `virtual_display_sync_resolution` 为开启（默认 `true`）且客户端以有效的请求分辨率和帧率启动由虚拟显示器承载的 `secondary` 或 `extend` 串流时，主机会自动适配虚拟显示器的桌面模式，但绝不修改物理显示器的分辨率：

- **主机开关与持久化**：`GET /api/virtual-display` 额外返回布尔字段 `sync_resolution`；`POST /api/virtual-display` 支持单独或组合提交 `{"sync_resolution": true|false}`（无需同时携带 `enabled`，在虚拟显示器未启用或不可启停状态下也可切换），写入 `sunshine.conf` 的 `virtual_display_sync_resolution` 并立即生效。关闭（`false`）时，`/launch` 与 `/resume` 不会按客户端请求改写虚拟显示器分辨率或刷新率（沿用 `virtual_display_resolutions.json` 已保存偏好或当前模式，HDR、启停与拓扑恢复逻辑不变），且串流中 `manual-video` 热切仅重建编码器而不触碰虚拟显示器。
- **Windows（MttVDD）**：通过 `select_nearest_virtual_display_mode()` 在驱动实时枚举的模式中选择最佳匹配。优先精确匹配偶数归一化后的 `(width, height)` 并按「精确帧率 → 最小 `>= req_fps` → 最大 `< req_fps`」挑选刷新率；无精确分辨率时，在同方向且不小于 `640×360` 的候选中依次按宽高比误差（`< 0.03` 归入同一桶）、像素缩放误差（相等时偏好略微超采样）和刷新率接近度选取最接近的模式，避免回落到 `1366×768`。对于 `secondary` 与 `extend` 的已启用和未启用四种路径均适用；`secondary` 未启用或已启用切换时通过 `pending_single_display_mode` 传入目标分辨率提示以实现原子切换，再按实时枚举应用完整分辨率与可选刷新率（刷新率应用失败时优雅回退到仅改分辨率）。调整**已启用**的 MttVDD 时会在流退出时恢复原分辨率与刷新率，且不覆盖 `virtual_display_resolutions.json`；临时启用 MttVDD 时以实际应用的分辨率初始化变更观测，仅当用户在串流期间于 Windows「显示设置」手动修改分辨率时才写入 `virtual_display_resolutions.json`。未携带有效请求分辨率时，沿用已保存偏好（若存在）或当前模式。
- **macOS（`CGVirtualDisplay`）**：`extend` 会按客户端请求模式动态创建或调整虚拟显示器。若请求尺寸超出 `3840×2160` 上限，`sanitize_requested_mode()` 会按原始宽高比等比缩放至 `3840×2160` 以内并向下对齐为偶数尺寸，而不是直接回退到 `1920×1080`。调整已启用的虚拟显示器时，同样在流结束后恢复原模式且不覆盖已保存偏好。

## 串流中的手动画质设置

Windows 主机在模式发现结果中提供 `manual_video_version="1"` 时，能够接收这个协议。客户端须能处理串流中的新编码尺寸和关键帧，并在显式模式的 `/launch` 或 `/resume` 请求中附加 `sidelantern_manual_video=1`。实际可用性取决于会话建立时选中的编码器。

- `GET /sidelantern/v1/manual-video` 用同一配对证书查询已连接的会话，返回 XML 中的 `session_id`、`width`、`height`、`fps`、`bitrate_kbps` 和 `status`。
- `POST /sidelantern/v1/manual-video` 在查询参数中提交同一个 `session_id` 和四个整数设置。`bitrate_kbps` 是视频编码器的目标码率。若只改一项，从查询结果复制其余设置。主机的分辨率和码率上限同时适用。
- XML 中的 `status_code="202"` 表示已接收请求。随后轮询查询接口，`pending` 表示正在处理，`applied` 表示已采用返回的设置，`rejected` 表示编码器初始化失败，返回值仍是原设置。主机同一时间处理一项修改。`409` 表示该会话 ID 已过期或已有修改在处理。

更改只作用于当前会话的视频。主机保留连接、音频、编码格式、HDR 协商、采集目标和 Windows 显示布局。编码器可在同一连接中重建并输出新关键帧。当主机开启 `virtual_display_sync_resolution`（默认 `true`）、当前采集目标为受管理的虚拟显示器（Windows MttVDD 或 macOS `CGVirtualDisplay`），且此次更新改变了分辨率或帧率（纯码率调整除外）时，主机在编码器重建成功后会同步调用 `display_device::sync_active_virtual_display_mode()` 更新虚拟显示器的 OS 分辨率与刷新率；该操作不会覆盖流启动时保存的恢复目标（退出串流仍恢复至串流前模式）、不会脏写 `virtual_display_resolutions.json`、不会触碰物理显示器，且瞬态调整失败仅记录警告而不会中断当前串流。客户端按关键帧更新播放尺寸和触控坐标，网络波动不会自行切换参数。

例如，当前会话 ID 为 `42`，编码尺寸为 `1280×720`，帧率为 `60` 时，可以把视频目标码率改到 `5500 Kbps`。

```http
POST /sidelantern/v1/manual-video?session_id=42&width=1280&height=720&fps=60&bitrate_kbps=5500
```

客户端以 XML 根节点的 `status_code` 判断请求结果。`404` 表示当前没有该配对设备可调整的会话。收到 `applied` 后，以查询结果更新设置界面。尺寸变更时，在收到新关键帧和格式参数后更新播放比例与触控映射。
