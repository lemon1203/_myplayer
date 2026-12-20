# MyPlayer 源码静态审计

这四个脚本替代原先放在桌面 `test/_craft` 的临时工具，源码和规则现在随仓库保存。默认扫描 `_myplayer/MyPlayer`，不需要改硬编码路径；`--root` 可指定另一份 Swift 源码根目录。

```powershell
$py = 'C:\Users\Administrator\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe'
& $py 'G:\BAK\IOS\2-iPlayer\_myplayer\tools\dev_checks\run_all.py'
```

也可单独运行：

- `braces.py`：全部 Swift（含 vendored `KSPlayerCore`）的括号配平，以及普通/原始/多行字符串、嵌套块注释和字符串插值的词法闭合。
- `audit_compile.py`：自研 Swift 的高置信编译风险：常见框架符号缺少合理 import、模块内顶层类型重复声明、多语句 `some` 返回漏显式 `return`（SwiftUI `View.body` 与 `@ViewBuilder` 除外）。
- `audit_access.py`：自研 Swift 的跨文件访问：顶层 private/fileprivate 类型/函数、`Owner.member`/`Owner.shared.member` 形式的私有存储属性或常量。重载函数与任意实例变量的类型解析留给编译器。
- `audit_gesture_fix.py`：针对 `CapturesView.swift` 的 `ShotPreview` 做结构回归：1x 分页横滑不被 DragGesture 抢占、放大层捏合/拖动/双击还原、独立 chrome 延迟显隐。

共同限制：这些只是 Python 文本扫描，不是 Swift 类型检查器。参数标签/个数、泛型与重载解析、`@MainActor`/Sendable 隔离、隐式捕获、真实符号存在性等仍只能由 Xcode/CI 编译发现。四项全绿后仍应看 CI，再谈真机结果。
