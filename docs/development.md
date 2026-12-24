# 开发说明

Muster 使用 SwiftUI / AppKit，要求 macOS 14+ 和 Swift 6 工具链。安装 Command Line Tools 即可，不必安装完整 Xcode。Yams 6.2.2 的源码及许可放在 Vendor 中，构建不需在线拉取解析器。

```bash
Scripts/test.sh --no-parallel   # 默认离屏测试：逻辑、窗口控制、命中与离屏原生视图渲染，不弹真实窗口、不激活应用
MUSTER_UI_TESTS=1 Scripts/test.sh --no-parallel   # 真窗口交互验收：会显示 NSPanel / 窗口，仅在隔离桌面或 CI 运行
Scripts/package.sh             # dist/Muster.app，默认内置仓库中的发布公钥；只构建、签名与校验，不启动应用
swift run Muster               # 开发运行；命令行构建不是可原地更新的应用安装
bash Scripts/test-update-signing.sh
python3 Scripts/test-update-installation.py  # 先运行测试，提供可测试的 debug 模块
python3 Scripts/make-icon.py    # 更新图标，需要 Pillow
```

Sources/MusterCore 保存会话扫描、清理、规则、配置和技能等逻辑；Sources/Muster 保存界面及装配。Tests 使用临时目录和可替换的系统接口，不应写真实 Agent 文件或运行第三方技能脚本。

测试默认不打扰当前桌面：`MusterTests` 为轮盘和管理窗口注入 `WindowPresentation` 离屏实现，测试宿主使用 `.prohibited` 激活策略，仍创建真实窗口、执行布局、命中测试和离屏原生视图渲染，但不 `orderFront`、不 `makeKey`、不激活 `NSApp`；外部打开透过注入的 `ExternalOpener` 换成模拟实现，剪贴板测试使用独立 pasteboard。默认模式会断言没有可见窗口、没有激活请求且激活策略为 prohibited。只有显式 `MUSTER_UI_TESTS=1 Scripts/test.sh --no-parallel`（脚本同时设置 `MUSTER_UI_TESTS_ARMED=1`，并要求串行）才切换到真实窗口的交互验收；直接 `swift test` 默认仍走离屏模式。CI 先跑默认离屏全量测试，再在隔离的 macOS runner 上单独用 `MUSTER_UI_TESTS=1` 覆盖真窗口 UI 套件，打包与签名/更新校验步骤不变。

改动应遵守现有管理范围、草稿保留及写入前检查。涉及配置、规则或技能落盘时，需要验证外部修改冲突、失败恢复和原文件保留；涉及界面时检查大小窗口、中英文、深浅色及舒适布局。

CI 会执行测试、构建包含可信更新公钥的应用、验证签名工具与发布约束，并用隔离应用验证下载、签名拒绝、替换和重启。CI 不持有生产私钥，不自动发布版本。

版本号以 Git tag 为准，格式为 X.Y.Z；打包时可以显式传入版本。正式发布的密钥、校验和上传步骤见[发布说明](releasing.md)。
