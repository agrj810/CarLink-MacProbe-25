# CarMode CarLink-only（iOS 16 / TrollStore）

面向吉利星愿车机互联的 iPhone 端 CarLink 单模实现。通过本机 CarPlay 会话接入车机，再把 CarPlay 编码画面原帧经 CarLink（OpenXPlay-Stream oxp-clink）推送到车机，并回传触控、音乐、双路语音与车机麦克风。

## 当前特性
- iOS 16.0+，arm64，TrollStore 直装；内置 MFi 身份资源。
- CarLink Wi-Fi 无感组网：走原版无线 CarPlay iAP2 `0x5703` 配置通道（30 秒等待、自动重发与超时重试一次），不调用 `NEHotspotConfigurationManager.apply`。
- 首页首次输入 6 位配对码，配对成功后显示「已配对」；内置 8 节点连接进度状态胶囊。
- CarLink-only 不渲染本机可见视频预览，画中画使用静态保活卡片以降低发热；保留原帧直传与正常音频链路。
- CarPlay 默认车辆按钮为吉利车标，设置内可自定义照片/恢复默认。

## 编译
CI 脚本：`bash ci/build.sh`（编译 `Native/CarLinkDirect` Rust 静态库 → XcodeGen 生成工程 → `xcodebuild` → `ci/package.sh` ldid 签名打包）。

## 许可与开源致谢
见 App 内「设置 → 关于 → 开源项目致谢」，以及根目录 `THIRD_PARTY_NOTICES-CarMode.txt`、`NOTICE.md`、`LICENSE` 与 `AGPL-3.0.txt`。
