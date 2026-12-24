# NOTICE — 署名与许可（CarLink-only 版本）

当前工程为面向吉利星愿车机互联的 **CarLink-only** 单模版本，已移除早期多模式重建工程中的摩托车仪表、BMS 电池、CarLife、浏览器网页接收以及对应第三方依赖。目前实际保留/参考的上游与开源组件如下：

| 上游项目 | 当前版本保留/参考的部分 | 许可 |
| --- | --- | --- |
| [xmz28/CarWithin](https://github.com/xmz28/CarWithin) | CarPlay 接收端核心、配置与设置框架基础（原始署名记录保留于 `CarWithin-NOTICES.txt`） | AGPL-3.0 |
| [youcci/playport](https://github.com/youcci/playport)、[shihabal3amri/DiPlay](https://github.com/shihabal3amri/DiPlay)、[shilapi/xcertplay](https://github.com/shilapi/xcertplay) | MFiSAP、PairSetup、PairVerify、ControlCipher、ScreenStream、AudioStream 等 CarPlay 接收端协议 | GPL-3.0 / GPL-3.0-or-later |
| [OpenXPlay/OpenXPlay-Stream](https://github.com/OpenXPlay/OpenXPlay-Stream) | oxp-core / oxp-media / oxp-clink（以 Rust 静态库形式嵌入，另有 `carmode_link` crate） | AGPL-3.0-only |
| [CabinPlay](https://github.com/agrj810/Cabinplay_ios16) | 吉利车标资源（`VehicleIcons/geely.png`）、CarLink IDR 预滚与静态画中画方案参考 | AGPL-3.0-only |
| [attaswift/BigInt](https://github.com/attaswift/BigInt) v5.4.0 | PairSetup 的 SRP-6a 大整数运算 | MIT |

- 聚合版本对应声明见 `THIRD_PARTY_NOTICES-CarMode.txt`。
- 仓库许可证文件保留于根目录 `LICENSE`（GPL-3.0）与 `AGPL-3.0.txt`。
- 吉利（Geely）车标商标权利归吉利汽车相关权利人所有，仅用于车机互联品牌标识显示。
