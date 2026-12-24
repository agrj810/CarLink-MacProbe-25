# iOS 16.1 兼容：源码层怎么处理

CarMode 5.0 二进制的最低系统是 iOS 16.4，但门槛**不是业务代码**要求 16.4：

- Mach-O `LC_BUILD_VERSION` 写的是 `minos 16.4 / sdk 27.2`。
- 2402 个导入符号里只有 4 个是 iOS 16.4 才有的强引用，全部是 SwiftUI 的滚动回弹修饰符：

| 16.4 才有的符号 | 16.0 起就有的替代 |
| --- | --- |
| `View.scrollBounceBehavior(_:axes:)` | `View.scrollIndicators(_:axes:)` |
| 其 `QOMQ`（opaque return 元数据访问器） | 对应 `scrollIndicators` 的 `QOMQ` |
| `ScrollBounceBehavior` 元数据访问器 (`ScrollBounceBehaviorVMa`) | `ScrollIndicatorVisibilityVMa` |
| `ScrollBounceBehavior.basedOnSize` getter | `ScrollIndicatorVisibility.automatic` |

其余 16.4+ 符号都是 weak 引用或未使用；74 个 ObjC 类最高只到 iOS 16.0（`UIWindowSceneGeometryPreferencesIOS`）。

## 在还原出的源码里

CarWithin v1.1.2 本身声明支持 iOS 16.0（`Package.swift`: `.iOS(.v16)`，README: iOS 16.0+），所以**从上游拿回来的那 136 个类型不需要做任何版本降级**。

对 CarMode 自有类型（`reconstructed/` 里的声明），写实现时：

- 用 `scrollIndicators(.automatic)`，不要用 `scrollBounceBehavior(.basedOnSize)`；
- 如果非用不可，用 `if #available(iOS 16.4, *) { ... } else { ... }` 包起来，或直接删掉该修饰符（它只影响滚动回弹的手感）；
- 工程设置里把 `IPHONEOS_DEPLOYMENT_TARGET` 设为 `16.0`（或 16.1），不要跟随原 16.4。

## 如果只改二进制

那是另一个仓库 [CarMode-iOS16-Patcher](https://github.com/agrj810/CarMode-iOS16-Patcher) 做的事：把 `LC_BUILD_VERSION.minos` 与 `Info.plist` 降到 16.1，并在 chained-fixups 符号池里把上面 4 个符号重绑到替代符号（`symbol_map.json` 的 4 条映射）。源码还原后就不需要这一层补丁了。