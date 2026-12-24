# 重建方法与证据链

## 1. 总体判断

CarMode 的代码由三部分构成，证据强度依次递减：

1. **直接复用 CarWithin v1.1.2**（证据：IPA 内 `THIRD_PARTY_NOTICES.txt` 自述、`OpenCfMotoCore` 226/226 类型重合、762 条字符串逐字命中、`CarWithin.*` 队列标签残留）
2. **改编自其他开源项目**（PlayPort 的配对/加密、OpenXPlay-Stream 的 CarLife/oxp Rust、DashCast.Ford 的 EasyConn 转码、HondaCarlifeToCarplay 的有线 CarLife 参考）
3. **CarMode 自研新增**（31 个类型：浏览器投屏、EasyConn 输出、更新检查、显示适配、诊断等）

因此「写出 CarMode 源码」的可行路径是：以 CarWithin v1.1.2 为基线原样铺底，再按二进制证据重建第 3 部分，并对第 2 部分保留上游归属。

## 2. 证据来源

| 证据 | 用途 | 位置 |
|---|---|---|
| REA 分析报告 | 模块划分、类/方法计数、协议面、在线地址 | `/workspace/CarMode-iOS16-分析报告.md` |
| CarWithin 对比报告 | 版本基线、类型/字符串重合率 | `/workspace/CarWithin-对比分析.md` |
| Swift 符号表（`llvm-nm`） | 类型名、存储属性名、方法名、嵌套类型 | `/tmp/work/syms.txt` |
| 解析后的类型清单 | 581 个类型按模块归类 | `/tmp/work/swift_types.txt` |
| `__cstring` 字符串表 | 日志文案、URL、协议常量、错误提示 | `/tmp/work/cstrings.txt` |
| 内置网页 `Browser/*` | 浏览器投屏的完整客户端协议（一手契约） | `App/Resources/Browser/` |
| Ghidra 批量反编译 | 关键函数行为（ControlCipher/PairVerify 等） | `/tmp/work/decompiled.json` |
| CarWithin 源码 | 基线实现与命名惯例 | `/tmp/cmp/cw112` |

## 3. CarMode 独有 31 个类型的状态

| 类型 | 重建文件 | 状态 | 置信度 | 说明 |
|---|---|---|---|---|
| `BrowserProjection` | `App/BrowserProjection.swift` | 已实现 | 高（协议）/ 中（状态机） | 属性名全部来自符号表；消息字段与 `projection.js` 对齐 |
| `BrowserJPEGEncoder` | `App/BrowserJPEGEncoder.swift` | 已实现 | 中高 | VT 解码 + CIImage + JPEG，限频字段 `nextImage` 来自符号 |
| `BrowserBackgroundAudio` | `App/BrowserBackgroundAudio.swift` | 已实现 | 中 | 属性名来自符号；静音循环保活为推断 |
| `EasyConnWire` | `App/EasyConnWire.swift` | 已实现 | 中 | 端口/常量有字符串证据；帧头布局为推断 |
| `EasyConnTranscoder` | `App/EasyConnTranscoder.swift` | 已实现 | 中高 | 嵌套类型与字段来自符号；源自 DashCast.Ford 思路 |
| `EasyConnOutput` | `App/EasyConnOutput.swift` | 已实现 | 中 | 属性名来自符号；握手/音乐通道按日志重建 |
| `ReleaseList` | `App/ReleaseList.swift` | 已实现 | 高（URL）/ 中（字段） | 完整接口 URL 来自字符串；响应字段宽容解码 |
| `ProjectionRoute` | `App/ProjectionSupport.swift` | 已实现 | 中 | 由 `CarMode.browser.route` 日志与路由语义重建 |
| `SessionGate` | `App/ProjectionSupport.swift` | 已实现 | 中 | 单会话闸门 + 重连窗口 |
| `ProjectionTouchRouter` | `App/ProjectionSupport.swift` | 已实现 | 中高 | 与 `touch {action,epoch,x,y}` 对齐 |
| `ProjectionOutput` | `App/VideoSize.swift` | 已实现 | 中 | 输出通道枚举 |
| `VideoSize` | `App/VideoSize.swift` | 已实现 | 高 | 符号中 `BrowserProjection.onViewport: (VideoSize)->Void` |
| `DisplayResolution` | `App/VideoSize.swift` | 已实现 | 中 | 来自日志 `DisplayInfo(widthPx=…, heightPx=…)` |
| `DisplayOrientation` | `App/VideoSize.swift` | 已实现 | 中 | 三方向枚举 |
| `DisplayFit` | `App/VideoSize.swift` | 已实现 | 中 | 对应网页「适应/拉伸」 |
| `H264AccessUnit` | `App/H264AccessUnit.swift` | 已实现 | 高 | `onVideo: (H264AccessUnit)->Void` |
| `H264DeliveryBuffer` | `App/H264AccessUnit.swift` | 已实现 | 中 | `EasyConnOutput.input` 的类型 |
| `H264Sample` | `App/H264AccessUnit.swift` | 已实现 | 中 | 编码输出样本 |
| `DiagnosticEvent` | `App/DiagnosticSupport.swift` | 已实现 | 中 | 日志脱敏正则有字符串证据 |
| `DiagnosticArchive` | `App/DiagnosticSupport.swift` | 已实现 | 中 | 归档导出 |
| `WiFiPasswordStore` | `App/DiagnosticSupport.swift` | 已实现 | 中 | Keychain 存储，配网凭据 |
| `BikeConfiguration` | `App/MotorcycleSupport.swift` | 已实现 | 中 | 摩托车连接配置 |
| `BikeEasyConnDiscovery` | `App/MotorcycleSupport.swift` | 已实现 | 中高 | 与 CarWithin `EasyConnDiscovery` 同构 + Voge TXT |
| `MotorcycleVideo` | `App/MotorcycleSupport.swift` | 已实现 | 中 | 视频参数 |
| `MotorcycleOutputAdapter` | `App/MotorcycleSupport.swift` | 已实现 | 中 | 字段名全部来自符号 |
| `AppTheme` | `App/MotorcycleSupport.swift` | 已实现 | 低 | 仅主题枚举 |
| `BikePickerView` | — | 未重建 | — | SwiftUI 视图 |
| `BikeNetworkView` | — | 未重建 | — | SwiftUI 视图 |
| `InstrumentQRScanner` | — | 未重建 | — | 相机扫码视图 |
| `ColorResource` / `ImageResource` | — | 未重建 | — | 资源封装 |
| `MotorcycleVideo` 之外的 `ProjectionOutput` 关联视图 | — | 未重建 | — | — |

## 4. 关键推断说明

### 4.1 浏览器投屏二进制帧头

`projection.js` 的 `onmessage` 只判断首字节：`1` → `videoFrame`（交给 JMuxer，`bytes.subarray(1)`）、`2` → `playPCM`、`3` → `paintJPEG`。因此：

- 视频帧 = `0x01` + Annex B 访问单元（JMuxer 接受 Annex B）
- 音频帧 = `0x02` + 16 字节头：`[1]=channels`，`getUint32(4)=rate`，`getUint32(8)`/`getUint32(12)` 组成流 ID，之后为 S16LE PCM
- JPEG 帧 = `0x03` + JPEG 字节流

这三条是**契约级证据**，不是猜测。

### 4.2 `/connection.json`

`projection.js` 读取 `info.generation` 和 `info.port`，并用 `ws://location.hostname:info.port` 建连。重建实现中 HTTP 与 WS 使用不同监听器；原实现可能是同一监听器多路复用，但对外字段一致。

### 4.3 重连与 grant

网页把 `grant` 存 `sessionStorage`，断线重连时在 `claim` 中带回；`end {released:true}` 时清除。重建实现据此实现「首次 claim 发 grant，后续凭 grant 或重连窗口放行」。

## 5. 与 CarMode 原始实现的已知差异

1. **`NativeReceiver` / `EylinkOutput` / `CarLifeOutput` 等基线文件**使用的是 CarWithin v1.1.2 原文，未包含 CarMode 的增量修改（例如 CarMode 的 `NativeReceiver` 有 112 个方法，基线版本可能略少）。
2. **CarModeSession 编排层**：符号表显示有 `CarMode.browser.route`、`CarMode.EasyConn.video` 等日志与 `_browserViewport`/`_output` 发布属性，说明存在一个统一的会话编排类，但本次未重建该类；各模块通过回调衔接。
3. **Rust 组件**（oxp-core / oxp-media / oxp-clink）未包含，CarLife/CarLink 直连路径需从 OpenXPlay-Stream 对应提交构建。
4. **资源文件**：`Assets.car`（图标）、`Localization`、`Identity/` 未包含。

## 6. 如何把重建推进到逐函数一致

1. 用 REA 常驻 MCP 会话加载主二进制（`open_binary`，约 9 分钟一次）。
2. 对每个待校准类型，用符号表拿到地址后 `batch_decompile`。
3. 用 `search_strings` / `search_procedures` 交叉定位日志与调用点。
4. 把反编译结果回填到对应重建文件的 `// TODO(rea)` 位置，并在本表更新置信度。

当前工程里所有推断点都用 `// 重建文件` 头注释和行内说明标出，便于逐项替换。
