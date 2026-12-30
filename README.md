# EchoVault

<p align="center">
  <strong>专为 Apple Silicon Mac 打造的原生双轨会议录音、分级归档与工作流联动菜单栏应用</strong>
</p>

<p align="center">
  简体中文 | <a href="README_EN.md">English</a>
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2027.0%2B%20(Apple%20Silicon)-111111?logo=apple">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-5.9%2B%20%7C%20Zero%20Dependencies-F05138?logo=swift&logoColor=white">
  <img alt="Version" src="https://img.shields.io/badge/version-2.10.0-2563EB">
  <img alt="License" src="https://img.shields.io/badge/license-Apache%202.0-16A34A">
</p>

EchoVault 是一款纯原生 Swift / SwiftUI / AppKit / Core Audio 开发的 macOS 菜单栏录音工具，**零第三方依赖、完全本地运行、无任何遥测上报**。它可以同时稳定捕获**本地麦克风**与**全局系统播放音频**，支持蓝牙耳机/外放热切换、刘海灵动岛、隐私模式、触控 ID 防误删、异常断电/强退恢复、分级永久归档、收件箱自动预处理切片，以及配套 CLI 工具 `echovault-ctl` 实现转写后反向整理。

> 注意：系统音频为全局采集，会议之外其他应用正在播放的声音也可能进入录音。

<p align="center">
  <img src="docs/screenshots/hero-showcase.png" alt="EchoVault 总览：硬件刘海灵动岛、菜单栏控制面板与快速命名归档" width="100%">
</p>

---

## 核心特性

- **原生双轨音频引擎**：基于 Core Audio Process Tap（系统输出）+ `AVCaptureSession`（麦克风），以主机单调时钟对齐采样轴，内置 350 ms 设备变更合并窗口与回声感知人声均衡（`VoiceLevelBalancer`），蓝牙/外放热切换不中断录制。
- **macOS 27 原生交互与刘海灵动岛**：控制中心风格菜单栏面板、硬件刘海灵动岛（支持跨全屏空间独立覆盖层，非刘海或外接屏自动降级为顶部胶囊）、双轨实时镜像波形，以及 3 秒防误触通话检测提醒（支持飞书、微信、腾讯会议、钉钉、Zoom、FaceTime、Teams 及浏览器通话）。
- **静默隐私模式**：面向投屏演示与面对面沟通；开启后自动隐藏灵动岛、悬浮胶囊、状态栏红点/计时、提示音、震动与自动弹窗，仅以低调静态变色菜单栏图标（青绿 / 湖蓝 / 琥珀 / 薰紫）提示录音状态。
- **分级归档 + 随手存 + 收件箱联动**：
  - 常规存档自动按 `年份/年-月/分类/[客户]/录音.m4a` 分层永久留存；命名窗支持纯键盘操作与无交互自动倒计时保存。
  - **随手存**一键平铺直存至指定目录，绕过分类历史与收件箱投递。
  - 可选**知识库收件箱投递**，支持后台流式预处理为 24 kHz / 64 kbps 单声道并按 25 分钟自动分片，全部校验后原子发布并写入整批完成清单（`.echovault_complete_<任务ID>.json`）。
- **高可靠录音保护与恢复**：实时 AAC 恢复流、约 4 秒积压自动分段暂存（`Backlog/`）、每路最多约 120 秒应急内存缓冲、约 576 KiB 逐块校验循环三声道末段备份（支持强退后重叠核对自动拼接或极短录音重建），以及基于 `LocalAuthenticationEmbeddedUI` 的内嵌式触控 ID 丢弃保护。
- **统一录音台账与 `echovault-ctl` CLI**：以 UUID 贯穿恢复会话、永久原件、收件箱分片与最近录音，支持 AI 转写后按分片名或 UUID 反查并自动重命名、重新归类，同时实时/离线同步回主应用。
- **灵活启动方式**：支持自定义全局组合快捷键（默认 `⌥R`）与可选单键长按 / 三击启动（内置按键测试模式）。

---

## 界面预览

### 菜单栏控制中心与内嵌触控 ID 防误删

<table>
  <tr>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/popover-idle-light.png" alt="菜单栏主面板（待机 · 浅色）" width="100%"><br>
      <sub><b>待机态（浅色毛玻璃）</b><br>实时展示麦克风 / 系统音频设备与一键开始</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/popover-recording-dark.png" alt="菜单栏主面板（录音中 · 深色）" width="100%"><br>
      <sub><b>录音态（深色毛玻璃）</b><br>双轨实时镜像波形、丢弃 / 结束存储 / 随手存</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/popover-touchid-dark.png" alt="菜单栏内嵌触控 ID 丢弃保护" width="100%"><br>
      <sub><b>内嵌触控 ID 丢弃保护</b><br>原位验证身份，鉴权期间后台录音不中断</sub>
    </td>
  </tr>
</table>

### 硬件刘海灵动岛（六态自适应）

<p align="center">
  <img src="docs/screenshots/notch-island-states.png" alt="EchoVault 硬件刘海灵动岛 6 种交互状态" width="100%">
</p>

### 快速命名与分级归档面板

<table>
  <tr>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/save-sheet-light.png" alt="存储录音面板（浅色）" width="100%"><br>
      <sub><b>浅色外观</b><br>主题/客户芯片、分类胶囊、倒计时自动保存</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/save-sheet-dark.png" alt="存储录音面板（深色）" width="100%"><br>
      <sub><b>深色外观</b><br>实时预览归档路径与收件箱投递勾选</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/save-touchid-dark.png" alt="存储面板内嵌触控 ID 永久丢弃保护" width="100%"><br>
      <sub><b>永久丢弃防误删</b><br>触控 ID / Apple Watch / 登录密码原位鉴权</sub>
    </td>
  </tr>
</table>

### 来电自动提醒与非刘海悬浮胶囊

<p align="center">
  <img src="docs/screenshots/hud-call-and-pill.png" alt="通话自动检测横幅与外接屏悬浮胶囊" width="100%">
</p>

### 原生 macOS 27 偏好设置与首启引导

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-recording-dark.png" alt="偏好设置：录音、隐私模式与触控 ID 防误删" width="100%"><br>
      <sub><b>录音与隐私设置</b> · 格式切换、AGC、蓝牙保真、隐私模式 4 色图标、触控 ID</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-storage-light.png" alt="偏好设置：存储、知识库收件箱联动与随手存" width="100%"><br>
      <sub><b>存储与知识库联动</b> · 永久目录、收件箱预处理切片、随手存与断电保护</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-shortcuts-dark.png" alt="偏好设置：全局快捷键与单键长按三击启动" width="100%"><br>
      <sub><b>快捷键与单键启动</b> · 全局组合键、右修饰键长按 / 三击与独立按键测试</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-general-light.png" alt="偏好设置：通用与菜单栏图标样式" width="100%"><br>
      <sub><b>通用设置</b> · 4 种线性菜单栏图标、悬停展开延时与系统兼容模式</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-categories-light.png" alt="偏好设置：分类排序与常用客户管理" width="100%"><br>
      <sub><b>分类与客户管理</b> · 拖动排序、内联重命名与常用客户沉淀</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/onboarding-light.png" alt="首次启动三步引导页" width="100%"><br>
      <sub><b>首启三步引导</b> · 录音格式说明、系统权限与存储目录确认</sub>
    </td>
  </tr>
</table>

---

## 系统要求

| 项目 | 要求 |
|---|---|
| 硬件架构 | Apple Silicon Mac（`arm64`） |
| 系统版本 | macOS 27.0 或以上 |
| 源码构建（可选） | Xcode 27.0+，推荐安装 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`） |

---

## 安装与升级

### 方式一：下载预编译安装包（推荐）

1. 前往 [GitHub Releases](https://github.com/aibinzhang712/MacOS-EchoVault/releases) 下载最新版本的 `EchoVault-<版本>-arm64.dmg`（当前版本 `2.10.0`，构建号 `35`）。
2. 如为升级安装，请先结束当前录音、完成保存并退出旧版本 EchoVault。
3. 挂载 DMG，将 `EchoVault.app` 拖入「应用程序」文件夹。

> **关于本地签名与 Gatekeeper**：开源发布的安装包采用 Ad-hoc 本地临时签名，未做 Apple Developer 公证。首次打开如系统提示无法验证开发者，可在终端执行以下命令移除隔离属性后再启动，或在「系统设置 → 隐私与安全性」中点击「仍要打开」：
> ```bash
> xattr -cr /Applications/EchoVault.app
> ```
> 覆盖升级后，系统可能要求重新授予麦克风或系统音频权限。

### 方式二：从源码构建

```bash
git clone https://github.com/aibinzhang712/MacOS-EchoVault.git
cd MacOS-EchoVault

# 可选：如修改了 project.yml，建议先安装 XcodeGen
brew install xcodegen

# 生成工程、执行 Release 构建并打包到 dist/（不会自动启动应用）
./scripts/setup_and_build.sh
```

若仅编译 `.app` 而跳过 DMG 打包：

```bash
SKIP_DMG=1 ./scripts/setup_and_build.sh
```

### 首次启动与权限说明

首次使用时引导页会确认录音存储目录（默认 `~/Documents/MeetingAudioArchive`）；全新安装默认关闭收件箱投递，可在设置中自行指定收件箱目录后开启。升级安装保留原有偏好配置。

| 权限 | 用途 | 是否必需 |
|---|---|---|
| 麦克风 | 采集本地麦克风发言 | 必需 |
| 仅系统音频录制 | 通过 Core Audio Process Tap 采集系统输出声音 | 必需 |
| 输入监控 | 仅在开启「单键长按 / 三击启动」时需要；只检测按键动作，不记录输入内容 | 可选 |

---

## 录音规格与使用说明

### 音频输出规格

| 输出规格 | 参数 | 声道内容 |
|---|---|---|
| 立体声混音（默认） | 48 kHz、128 kbps AAC | 保留系统左右声道，麦克风居中混入双声道 |
| 左右分轨 | 48 kHz、96 kbps AAC | 左声道为麦克风，右声道为系统声混音 |
| 单声道混音 | 24 kHz、64 kbps AAC | 麦克风与系统声合为单声道 |

- 需要按声道区分说话人来源时，建议选择**左右分轨**并关闭收件箱预处理以保留双声道副本。
- 收件箱预处理默认使用原生 `AVAudioConverter` 将副本流式转换为 **24 kHz 单声道、64 kbps**，每段最长约 **25 分钟**（原始永久存档不受影响）。如需使用自定义 Python 预处理脚本，可放置于 `~/Library/Application Support/EchoVault/scripts/prep_audio.py`。

### 日常操作要点

- **启动与快捷键**：默认组合键为 `⌥R`；单键长按（默认右 `⌥` 1.5s）和三击（默认右 `⌘`）可分别在「设置 → 快捷键」中开启，仅用于开始录音。快捷键页实时展示注册状态；测试按键时监听中断不会误触发正式录音。
- **状态确认**：等待「启动中」变为录音态后再开始重要谈话。两路中至少一路接收到有效音频帧即开始计时，单路故障会提示并按退避策略自动重试恢复；计时持续不代表两路始终健康。
- **通话提醒与隐私模式**：通话检测按本次活动识别，持续约 3 秒后复核提示，「忽略」仅作用于本次通话。开启隐私模式后会收起自动提示和常规命名窗，可从菜单栏「待处理」主动进入命名与保存；隐私模式只影响界面与声音提示，保存和投递仍按设定执行（系统级橙色麦克风指示点由 macOS 控制，应用无法隐藏）。
- **保存与丢弃**：常规存档路径为 `年份/年-月/分类/[客户]/录音.m4a`。命名窗无交互时默认倒计时自动保存，编辑、异常或目录变更会自动暂停；单次修改投递勾选不会改写全局开关。随手存平铺在自定义目录且不投递。开启触控 ID 保护时，明确丢弃需通过鉴权且不会保留救援文件。

---

## 转写后整理原件

从 `2.10.0` 起，恢复会话、永久存档、投递任务与最近录音共享同一个 UUID。直投文件与每个预处理分片均记录在本地台账 `~/Library/Application Support/EchoVault/RecordingCatalog.json` 中，即使收件箱已被下游工作流清空，仍可通过原分片文件名反查对应原件。

应用内置命令行工具 `echovault-ctl`（位于应用包内，可在 EchoVault 运行或退出时使用）。下面演示先预演（`--dry-run`）再正式整理的完整流程：

```bash
ctl="/Applications/EchoVault.app/Contents/MacOS/echovault-ctl"

# 查看现有分类与仍使用默认标题的近期录音
"$ctl" categories --json
"$ctl" list --unlabeled --limit 20 --json

# 按收件箱分片文件名反查原件（同名多条时先核对返回的 ID 与录制时间，再改用 --id）
part="20260209_0807_日常沟通_part01_00m-25m_64k_mono.m4a"
"$ctl" lookup --inbox "$part" --json

# 预演改名与重新归类（不移动文件、不写台账）
"$ctl" retitle --inbox "$part" \
  --topic "首批门店上线安排" \
  --category "项目评审" \
  --customer "示例客户" \
  --dry-run --json

# 正式执行整理并写入审计历史
"$ctl" retitle --inbox "$part" \
  --topic "首批门店上线安排" \
  --category "项目评审" \
  --customer "示例客户" \
  --actor "转写助手" \
  --note "已核对录音" \
  --json
```

关键行为说明：

- `lookup` 与 `retitle` 均支持 `--id`、`--inbox` 或 `--vault` 三种定位方式；升级前的历史录音可用 `--vault <原件路径>` 在首次实际整理时自动登记（必要时可用 `--vault-root <根目录>` 指定旧库）；库外文件按随手存处理，只在原目录改标题。
- 常规存档整理时会保留原录制年月目录、时间前缀与扩展名；省略 `--category` / `--customer` 则沿用原值，传 `--clear-customer` 或 `--customer ""` 清空客户；新建分类须显式加 `--allow-new-category`。原件缺失、已被替换或仍有未完成投递时会自动拦截；重名自动追加序号，历史变更可通过 `lookup --json` 查看。
- 主应用运行中收到轻量通知（仅传 UUID）后即时刷新最近录音、上次保存位置、分类与客户建议；离线整理则在下次启动时自动同步。可使用 `--app-support <目录>` 或环境变量 `ECHOVAULT_APP_SUPPORT_DIR` 隔离测试目录。

---

## 异常处理与录音保护

点击菜单栏的「待处理」可集中查看待命名、待恢复与待投递项，支持重新定位、查看原件、单独改选目标目录、重试或取消投递。

- **恢复目录**：位于 `~/Library/Application Support/EchoVault/Recovery/`。录制中或待确认文件保留在独立会话目录，异常录音另存后原件保存在「原始录音保留」中，核对前请勿手动删除。
- **积压暂存与应急内存**：常规录音仅使用少量内存页；任一路写入落后约 4 秒时，后台将早期采样分段写入会话目录 `Backlog/`，校验读回后再释放缓冲（双路持续积压每分钟约需 33 MiB，磁盘剩余空间 ≤ 128 MiB 时停止新增暂存）。暂存不可用时，内存最多容纳每路约 120 秒未写入数据。启动时会尽力预留应急磁盘空间（常规 36 MiB，空间不足 128 MiB 时降至 8 MiB，≤ 16 MiB 时跳过）。
- **强退末段备份与自动拼接**：录制时以约 576 KiB 循环文件分块校验写入 16 位三声道末段备份（逐块选择 LZ4、无损差分或原始 PCM）。强制退出后重启时，如时间戳、录音标识与重叠区声音全部验证通过，将自动拼接或对极短录音直接重建并放入「待处理」等候确认；无法可靠确认衔接位置时拒绝盲拼，完整保留主 AAC 与三声道 CAF 供人工核对（三声道顺序：麦克风、系统左、系统右）。
- **可靠边界**：硬件停止提供音频、进程被强杀前尚未入队的瞬时采样、物理断电或介质不可写仍可能造成缺段。目录中的音频文件、分片或完成清单均不能单独证明整场会议声音无缺失。

---

## 项目结构与开发测试

```text
MacOS-EchoVault/
├── project.yml                  # XcodeGen 工程描述
├── Sources/
│   ├── App/                     # 入口、全局状态、权限与调试预览框架
│   ├── CoreAudio/               # Process Tap、麦克风采集、环形缓冲、设备监听与人声均衡
│   ├── Recorder/                # 录音协调、原子归档、恢复拼接、投递队列、预处理与台账
│   ├── UI/                      # 设计系统、菜单栏面板、刘海灵动岛、命名窗、来电 HUD、设置与引导
│   └── Resources/               # 应用与菜单栏图标资源
├── CLI/                         # echovault-ctl 命令行工具
├── scripts/                     # 构建打包脚本与离线自动化回归测试套件
└── docs/                        # 历史版本记录、修复清单与实测报告
```

### 架构要点

- 采集端使用主机单调时钟与双声道共用读写游标；设备通知合并窗口 350 ms。
- 后台写入队列约每 50 ms 消费一次并写入 AAC 恢复流，约每秒请求一次磁盘同步；停录、睡眠与退出共用异步排空封装链路。
- 投递任务持久化于 `~/Library/Application Support/EchoVault/DeliveryJobs/`，开启预处理时所有分片校验通过并发布后写入 `.echovault_complete_<任务ID>.json`；要求整批消费的下游程序应等待该清单并忽略隐藏目录。

### 打包与离线回归测试

```bash
# 重新构建 Release 并打包 DMG 与校验记录（dist/EchoVault-<版本>-arm64.dmg.build.txt）
VERIFY_SIGNATURE=1 ./scripts/package_dmg.sh

# 运行离线回归测试（使用合成音频与隔离临时目录，不干扰已安装应用和真实录音）
./scripts/test_offline.sh
```

---

## 相关文档

- [现行产品需求（PRD）](EchoVault%20PRD%20文档.md)
- [2.9.3 完整应用资源实测](docs/2.9.3-完整应用资源实测.md)
- [2.9.2 录音与资源测试](docs/2.9.2-录音与资源测试.md)
- [2.9.1 全面测试报告](docs/2.9.1-全面测试报告.md)
- [2.9.0 34 项修复清单](docs/2.9.0-修复清单.md)
- [历史版本记录](docs/历史版本记录.md)
- [参与贡献指南](CONTRIBUTING.md)

---

## 致谢与开源协议

- 硬件刘海灵动岛几何轮廓与窗口布局改编自「用量助手」`NotchUsage.swift`（Apache-2.0），详见 [NOTICE](NOTICE)。
- 本项目基于 [Apache License 2.0](LICENSE) 开源发布。
