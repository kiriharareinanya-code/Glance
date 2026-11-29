# Glance · 一瞥

**Glance（一瞥）** 是一款为 Windows 桌面设计的轻量、优雅、低开销桌面组件应用。基于 **Flutter + Win32** 单进程多视图架构，常驻壁纸之上、工作窗口之下，采用 **Material Design 3 Expressive（MD3E）** 视觉语言与 **Google Pixel 同源莫奈取色**，让时钟、天气、日历、待办、歌词、硬件性能、倒数日与番茄钟自然融于桌面。

<p align="center">
  <img src="assets/previews/clock-light.png" width="160" alt="时钟磁贴">
  <img src="assets/previews/weather.png" width="160" alt="天气磁贴">
  <img src="assets/previews/calendar-light.png" width="160" alt="日历磁贴">
  <img src="assets/previews/todo-light.png" width="160" alt="待办磁贴">
  <img src="assets/previews/lyrics.png" width="160" alt="歌词磁贴">
  <img src="assets/previews/perf.png" width="160" alt="性能磁贴">
</p>

---

## 核心特性

### 1. 八大原生内置桌面组件

所有组件均采用 Dart 原生渲染，按需刷新、无重脚本运行时开销：

| 组件 | 核心能力 | 支持尺寸 |
| --- | --- | --- |
| **时钟** | 12 / 24 小时制、可选秒显示、竖排堆叠 / 横排自适应、逐位纵滚淡入动效、莫奈强调色 | `2x2` `3x2` `3x3` `4x2` |
| **天气** | 实时气象与温湿度、未来 5 日及逐时预报、IP 自动定位或手动城市配置 | `3x2` `3x3` `4x2` `4x3` |
| **日历** | 月历视图、农历与二十四节气、节假日标注、周首日切换 | `3x3` `4x3` `4x4` `5x4` `5x5` |
| **待办** | 本地轻量清单、截止日期倒计时徽章、隐藏已完成项 | `2x3` `3x3` `3x4` `4x4` |
| **歌词** | 同步系统媒体会话（SMTC）、专辑封面、进度拖拽、网易云 / QQ 音乐 / 酷狗 / LRCLIB 多源聚合与滚动歌词（含逐字/翻译/制作信息开关） | `4x2` `5x2` `6x2` `5x3` `6x3` `6x4` `7x4` `8x4` |
| **性能** | CPU / 内存 / GPU / 磁盘四分之三圆环仪表（70%/90% 负载变色与平滑过渡）、实时上下行网速胶囊与内存用量详情 | `2x2` `3x2` `4x2` `3x3` |
| **倒数日** | 倒数日（距目标天数）与纪念日（累计天数）双模式、支持每年重复（含闰年 `02-29` 兼容）与周年提示 | `2x2` `3x2` `4x2` `3x3` |
| **番茄钟** | 专注 / 短休息 / 长休息（每 4 轮触发）循环计时、暂停零后台定时器、每日完成番茄数本地统计 | `2x2` `3x2` `4x2` `3x3` |

### 2. MD3 Expressive 控制面板与 OOBE 首次引导

- **4 步 OOBE 初始化向导**：首次启动自动打开，采用 MD3E 表达性大圆角卡片与胶囊步进指示器，依次完成 **欢迎介绍 → 材质与莫奈配色 → 小组件挑选 → 自启与避让偏好**；也可在「其他 → 启动」中点击「重新体验」或通过 `--oobe` 启动参数重新打开。
- **独立无边框设置窗口**：与桌面磁贴共用同一 Flutter 引擎与状态，所有开关、滑块和主题调节实时预览并持久化；支持窗口尺寸记忆、标题栏拖动、边缘缩放与全局模糊搜索。
- **7 套面板主题配色**：默认跟随壁纸莫奈取色（`monet`），另内置 `暮雾紫`、`松烟绿`、`琥珀金`、`绯樱粉`、`青岚蓝`、`极简石墨` 六套固定方案。

### 3. Pixel 莫奈取色与纯净玻璃材质

- **Google `material_color_utilities` 管线**：直接从未模糊的原图缩略图运行 `QuantizerCelebi` 聚类与 `Score.score` HCT 评分，生成 5 组高通透玻璃染色色板（`清透主色` / `鲜活主色` / `柔和雾色` / `邻近柔彩` / `通透点缀`），卡片文字与内缩 1px 圆角边框依据实际底色亮度自动保证 WCAG 可读对比度。
- **毛玻璃（`acrylic`）与云母（`mica`）双材质**：
  - 实时壁纸模糊采样与云母褪色融合，支持自定义 **圆角（0–40px）**、**模糊强度（0–36px）** 与 **染色程度（0–100%）**。
  - **自动壁纸变更检测**：监听 Windows 系统 `SPI_SETDESKWALLPAPER` 消息与 `TranscodedWallpaper` 文件变更，更换壁纸后自动刷新模糊与取色；动态壁纸用户亦可在毛玻璃下开启定时实时采样。

### 4. 精准桌面交互与多屏适配

- **Win32 区域点击穿透**：覆盖全虚拟屏幕的置顶底层窗口按所有卡片的精确圆角矩形并集设置 `SetWindowRgn`，卡片以外的鼠标点击完整落回桌面与其它应用。
- **桌面图标避让与网格对齐**：读取桌面图标网格布局，添加或整理卡片时自动避让已有桌面图标，并支持网格吸附与边界引导线。
- **多显示器位置记忆**：同步记录屏幕标识与相对位置，显示器热插拔、分辨率或 DPI 缩放（如 150%）变更后自动还原卡片布局。

---

## 日常使用与启动参数

- **托盘左键**：打开 / 呼出设置窗口。
- **托盘右键**：快速切换「编辑布局 / 锁定」、刷新壁纸模糊、打开日志或退出程序。
- **卡片右键**：直接跳转到控制面板对应卡片的设置与尺寸调整。

程序需放置在具有写入权限的目录（如用户目录）。支持以下命令行参数：

```powershell
# 启动后立即弹出控制面板
.\glance.exe --panel

# 强制进入 OOBE 首次使用引导
.\glance.exe --oobe

# 禁用本次运行的 Sentry 错误上报
.\glance.exe --no-sentry

# 开启详细调试日志与帧耗时探针（写入 userdata/logs/）
.\glance.exe --verbose

# 发送一条测试事件以验证 Sentry 上报链路
.\glance.exe --test-sentry
```

---

## 运行与构建

### 开发环境要求

- **操作系统**：Windows 10 / Windows 11 (x64)
- **Flutter / Dart**：Dart SDK 需满足 [pubspec.yaml](pubspec.yaml) 中的 `^3.12.2`（当前验证环境为 Flutter 3.44.9 / Dart 3.12.2）
- **C++ 工具链**：Visual Studio 2022（「使用 C++ 的桌面开发」工作负载与 Windows SDK；已启用 `/MP` 多核并行编译）
- **安装包工具**（可选）：打包便携自解压安装包时需安装 Inno Setup 6

### 本地构建命令

在项目根目录执行：

```powershell
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
flutter build windows --release --no-pub
```

> 说明：`--no-pub` 会复用 `flutter pub get` 生成的依赖解析结果；修改依赖或迁移目录后请先重新执行 `flutter pub get`。

构建产物位于 `build\windows\x64\runner\Release\`。分发或运行时需保留整个目录（包含 `.dll` 与 `data\`），不可单独复制 `glance.exe`。

---

## 打包与本机部署

### 生成便携版自解压包

```powershell
# 编译 Release 并生成便携包
.\tool\build_release.bat

# 跳过编译，直接打包已有的 Release 目录
.\tool\build_release.bat --skip
```

产物输出为 `installer\out\Glance-<四段版本号>-portable.exe`。版本号统一由 [pubspec.yaml](pubspec.yaml) 的 `version: A.B.C+D` 派生为 Windows 四段版本号 `A.B.C.D`。

### 开发期本机部署脚本（`tool/deploy_dev.py`）

用于增量构建并同步覆盖本地调试目录（如 `C:\Users\<用户名>\Glance`），**默认跳过 `userdata`** 避免丢失个人配置：

```powershell
# 编译 Release 并部署到调试目录，但不自动启动 glance.exe
python tool/deploy_dev.py --build --no-launch

# 仅同步已编译产物并启动；或部署 Debug 版本
python tool/deploy_dev.py
python tool/deploy_dev.py --build --debug --no-launch
```

---

## 数据目录与备份

所有用户配置、组件状态与日志均存放在 **`glance.exe` 同级目录的 `userdata\`** 下，完全绿色便携：

```text
userdata/
  config.json                  全局外观设置与卡片布局
  wallpaper_color.json         壁纸莫奈取色像素指纹缓存
  plugindata/<组件标识>.json    待办清单、番茄统计、天气等组件本地数据
  plugindata/<组件标识>/        组件缓存目录（如使用）
  logs/                        按天滚动的运行日志（最近 7 天，默认关闭写入）
```

- **备份与恢复**：可在控制面板「其他 → 配置备份」中一键导出/导入 JSON 备份；或退出程序后直接复制整个 `userdata` 目录。
- **注意事项**：从构建目录直接启动时，数据会写进 `build\...\Release\userdata\`；执行 `flutter clean` 前请先备份其中的重要数据。

---

## 联网行为与隐私说明

- **完全本地运行**：时钟、日历、待办、倒数日、番茄钟与硬件性能监视全部在本地完成，不发起网络请求。
- **天气组件**：访问气象、城市检索、地理编码与定位接口；详见 [weather.dart](lib/widgets/builtin/weather.dart)。
- **歌词组件**：按「歌词来源」设置访问网易云音乐、QQ 音乐、酷狗音乐或 LRCLIB（自动模式并行聚合前三者候选，未命中时回退 LRCLIB），热词现搜现用。
- **异常上报**：默认启用 Sentry 错误上报并关闭个人身份信息（PII）收集；启动传入 `--no-sentry` 可完全禁用上报。分享 `userdata/logs/` 排查文件前请注意检查内容。

> 外部音乐与天气接口可能存在上游变动、限流或网络波动，单元测试通过不代表公网接口在所有网络环境下均立即可用。

---

## 开发校验与测试

```powershell
# 1. 静态分析、仓库契约校验与版本号一致性检查
flutter analyze --no-pub
python tool/check_contracts.py
python tool/check_version_display.py

# 2. 常规单元与 Widget 测试（不含联网 live 与截图生成 gen 套件）
flutter test --no-pub

# 3. 手动生成组件库深浅色概览图 / Logo 素材（会覆盖 assets/previews/）
flutter test --no-pub --tags gen --run-skipped

# 4. 手动验证真实外部歌词接口（需联网）
flutter test --no-pub --tags live --run-skipped
```

---

## 源码导航

| 路径 | 职责 |
| --- | --- |
| `lib/main.dart` | 应用启动引导、多视图创建（桌面图层 + 独立设置/OOBE 视图） |
| `lib/ui/app_root.dart` | 桌面磁贴根容器、Win32 区域同步、壁纸监听、多屏布局与图标避让 |
| `lib/ui/card_view.dart` | 卡片毛玻璃 / 云母渲染、自定义背景与内缩抗锯齿莫奈边框 |
| `lib/ui/monet.dart` | Pixel `material_color_utilities` 壁纸聚类评分与玻璃染色色板 |
| `lib/ui/panel.dart` / `panel_app.dart` / `panel_theme.dart` | MD3E 控制面板、搜索、动态主题方案与通用组件库 |
| `lib/ui/oobe.dart` | 4 步 MD3E 首次使用引导向导 |
| `lib/widgets/` | 内置组件规格（`spec.dart`）、工厂（`catalog.dart`）、纵滚过渡与 8 个内置组件实现 |
| `lib/store/` | `config.json` 与 `plugindata` 持久化及旧版迁移 |
| `lib/native/` | Dart 与 Win32 原生能力桥接及次级窗口生命周期控制 |
| `lib/lyrics/` | 歌词模型、多源搜索器、LRC/QRC/KRC/TTML 解析与移植逻辑 |
| `windows/runner/` | Win32 无边框次级窗口、DPI 转发、桌面捕获、桌面图标网格探测、SMTC 与性能采样 |
| `test/` | 单元与组件回归测试 |
| `tool/`、`installer/` | 契约检查、版本校验、本机部署与 Inno Setup 打包脚本 |

更多设计文档：

- [架构与维护约定](docs/architecture.md)
- [性能设计与验证](docs/performance.md)
- [本轮重构与目录迁移记录](docs/refactor-notes.md)
- [当前歌词链路](docs/lyrics-pipeline.md)
- [Lyricify 移植记录与许可约定](docs/lyricify-port.md)

---

## 来源与许可声明

- Glance 从 [Vectra](https://github.com/MacroSTAR-Org/Vectra) 分支发展而来，当前使用 Flutter 原生内置组件架构。
- 源码目录名为 `glance`，产品与可执行文件名为 Glance / `glance.exe`；内部 Dart 包名与原生通道名分别保留 `vectra` 与 `vectra/native`，用于维持既有导入与跨端协议兼容。
- 歌词模块包含从 [Lyricify-Lyrics-Helper](https://github.com/WXRIW/Lyricify-Lyrics-Helper) 移植的代码，相关许可与修改声明详见 [LICENSE](lib/lyrics/LICENSE) 和 [NOTICE](lib/lyrics/NOTICE)，修改移植文件时请保留出处注释与许可文件。
