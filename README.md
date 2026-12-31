# PadLink

> **Mac ↔ Xiaomi Pad 8 Pro (macOS) 有线键鼠共享 + 平板触控虚拟键盘一体化工具**
>
> A unified macOS utility for **Xiaomi Pad 8 Pro (`piano`)** running macOS (e.g. `xiaomipad-8pro-macos-linux` v2.4.0+), providing **low-latency wired USB-NCM KVM (keyboard/mouse/trackpad gesture sharing)** from a Mac host and an **auto-popup touch virtual keyboard** on the tablet.

---

## 项目用途

在小米平板 8 Pro 上运行原生 macOS（如 `counhopig/xiaomipad-8pro-macos-linux`）时，日常联动 MacBook 使用有两大核心痛点：

1. **跨设备键鼠与触控板共享**：平板通过单根 Type-C 线接入 Mac 后（`sm8750-usb-net=1` USB-NCM 有线网卡，无需 Wi-Fi 局域网，且不受 Clash/VPN TUN 影响），希望像通用控制一样直接把 Mac 的光标滑到平板上，同时完整保留 MacBook 触控板的平滑滚动、多指手势与中英文输入法切换。
2. **平板触屏输入体验**：在没有键盘、或者**即便磁吸键盘/Mac 键鼠当前在线，用户仍直接伸手触摸屏幕输入框**的场景下，希望手指点任意输入框（包括 Chrome 网页内输入框如 B 站搜索框、地址栏、终端、密码框、聊天框等）都能自动弹出好用的虚拟键盘，而用鼠标点击时不误弹。

**PadLink** 采用**单 App 双端自适应架构**：同一个 `PadLink.app` 放在 Mac 和平板上会自动识别运行环境：
- **Mac 端（`MacHost` 模式）**：提供菜单栏图标与控制面板，负责采集并有线转发键鼠、触控板手势、输入法切换与剪贴板。
- **平板端（`Pad` 模式）**：自动通过 `kern.piano_cpu.mode` / `kern.piano_bootargs` / `PianoTouchScreen` 识别平板硬件，常驻后台接收 Mac 共享输入并管理原生触控软键盘。

---

## 核心特性

### 1. 有线 USB-NCM 低延迟键鼠共享（Mac → 平板）
- **120Hz 零拍频直通指针**：有线 USB-NCM UDP 直通转发（无独立定时器拍频抖动），平板端高频专用队列（`QOS_CLASS_USER_INTERACTIVE`）直接注入事件，平均单帧注入耗时约 `0.06 ms`，并自动合并积压移动包防止 WindowServer 掉帧。
- **防代理/ARP 劫持**：对 `169.254.x.x` USB-NCM 链路本地地址使用 `sendmsg` + `IP_PKTINFO` 逐包绑定有线网卡接口，开启 Clash TUN / VPN 或 ARP 过期后依然保持 100% 走有线 USB，不漂移到 Wi-Fi。
- **边缘自适应无缝切屏**：支持**自适应（左/右/下边缘自动感知）**、单侧边缘或纯手动模式；切入平板时精准按比例对齐边缘坐标，支持多显示器 Mac；也兼容旧版 USB HID 串口模式。
- **原生多指触控板手势透传**：
  - 完整透传连续双指平滑滚动、惯性滚动与滚动阶段边界（`MayBegin`/`Began`/`Changed`/`Ended`）。
  - 透传旋转、捏合缩放、智能缩放、双/三指导航轻扫，以及三/四指切换桌面与调度中心（`DockSwipe` 投递至 `kCGSessionEventTap`）。
  - 精准过滤 MacBook 触控板单指移动时产生的 240Hz `hidType=0` 噪声包，兼顾手势完整与光标丝滑。
- **输入法瞬切与双端隔离**：控制平板时按 Mac 的 **`中/英`（CapsLock）**、**`🌐`（Fn）** 或 **`Ctrl+Space`**，通过平板端直调 `TISSelectInputSource` 实现 `< 15 ms` 瞬切中英文，同时自动保持并恢复 Mac 本机的输入法与 CapsLock 指示灯状态，互不串扰。
- **双向剪贴板同步**：切入/切回时自动通过独立控制包同步文本剪贴板。
- **触控笔友好**：检测到平板端触控笔落下时自动礼让并把远程鼠标焦点交还给 Mac。

### 2. 平板原生触控虚拟键盘
- **非抢焦悬浮软键盘**：支持字母 / 数字 / 符号三页切换、按键上划快速输入符号、中文拼音输入时顶部直接提供 1–9 候选词提示、地球键直调 TIS 瞬切中英文、拖动调整位置与双击居中。
- **手指触摸强制唤起（外设/键鼠在线也能用）**：
  - 接入 macOS 27.3 原生后台触控监听 `+[NSEvent addBackgroundTouchMonitorWithHandler:]`，并结合 `machdep.piano_touch_native` 内核触摸计数（`downs`/`ups`）做双保险。
  - 精准区分**手指触屏**与**鼠标/触控板点击**：即使磁吸键盘已连接或 Mac 键鼠正在控制平板，**手指点输入框仍会立刻弹出虚拟键盘**，而鼠标点击不会误弹。
  - 点击空白非编辑区、按单行框回车或点隐藏键时自动收起。
- **全场景输入框识别**：
  - 覆盖原生输入框、密码框、搜索框、下拉组合框、多行文本域、终端（Terminal / iTerm2 / Warp / Ghostty 等）。
  - 自动对 Google Chrome / Chromium / Edge / Electron / 微信 / QQ / 编辑器等开启 Web/App 无障碍树（`AXEnhancedUserInterface` + `AXManualAccessibility`，Safari 保持原生不干预以保流畅），深度回溯 6 层父节点并带延迟聚焦补查，支持 B 站顶部搜索框等各类网页 `<input>` / `<textarea>` / `contenteditable`。

---

## 目录结构

```text
.
├── PadLinkApp.m                     # 双端自适应主控：Mac 控制面板/菜单栏 + 平板触控键盘调度与输入框识别
├── PadTouchKeyboard.h / .m          # 平板悬浮触控软键盘 UI、布局、上划符号与按键注入
├── PadUSBShare.h / .m               # 有线 USB-NCM / USB HID 协议、120Hz 指针、手势透传与瞬切输入法
├── build.sh                         # 一键编译、打包并签名生成 PadLink.app（支持 SSH 部署到平板）
├── assets/
│   ├── Info.plist                   # macOS App Bundle 配置
│   ├── AppIcon.icns                 # 应用图标
│   └── com.rikkacode.padlink.plist  # 平板端 LaunchAgent 开机自启模板
├── LICENSE                          # MIT License
└── README.md
```

### 通信协议（UDP `49271`）

| 包头 / 消息 | 方向 | 作用 |
| --- | --- | --- |
| `PADLINK_PING` / `PADLINK_PONG` | 双向 | 自动发现对端（优先锁定 `169.254.x.x` 有线 USB-NCM）并同步平板分辨率 |
| `PADLINK_ENTER` / `PADLINK_LEAVE` / `PADLINK_LIN` | 双向 | 切入/退出控制、边缘坐标对齐、平板线性指针模式握手 |
| `PADLINK_CLIP` | 双向 | 独立文本剪贴板同步（避免超出 MTU 影响切入握手） |
| `PADLINK_BORDERS` / `PADLINK_PEN_YIELD` | Pad → Mac | 实时回传平板边缘触碰状态与触控笔礼让通知 |
| `PLMV` (16B) | Mac → Pad | 亚像素指针增量（`dx100`/`dy100`）、按键掩码与离散滚轮 |
| `PLMB` (16B) | Mac → Pad | 鼠标按键按下/抬起、连击计数与修饰键状态 |
| `PLKB` (16B) | Mac → Pad | 键盘按键、修饰键、瞬切输入法（`kind=4`）与全键释放（`kind=5`） |
| `PLGE` | Mac → Pad | 序列化原生 `CGEvent`（连续滚动、惯性、多指手势） |

---

## 环境要求

- **Mac 端**：Apple Silicon Mac，macOS 14+，已安装 Xcode Command Line Tools（`clang`、`codesign`）。
- **平板端**：Xiaomi Pad 8 Pro 运行 macOS（推荐 `counhopig/xiaomipad-8pro-macos-linux` v2.4.0+，已启用 `sm8750-usb-net=1` 与原生触屏 `machdep.piano_touch_native`）。
- **连接方式**：一根支持数据传输的 Type-C 线直连 Mac 与平板（自动协商 `169.254.x.x` USB-NCM 有线网卡；也可在同一局域网下工作）。

---

## 编译与部署

### 1. 编译打包

```bash
chmod +x build.sh
./build.sh
```

> **签名提示（强烈推荐）**：每次重编如果使用临时 ad-hoc 签名（`-`），macOS 会重置「辅助功能」和「输入监控」TCC 授权。建议在 Mac 钥匙串中自建一个代码签名证书（例如 `PadLink CodeSign`），然后指定证书签名：
>
> ```bash
> CODESIGN_IDENTITY="PadLink CodeSign" ./build.sh
> ```
>
> 脚本默认会优先检测本机证书，也可直接通过 `CODESIGN_IDENTITY=- ./build.sh` 使用 ad-hoc 签名。

### 2. 安装到 Mac 端

```bash
ditto PadLink.app /Applications/PadLink.app
open -a /Applications/PadLink.app
```

首次运行请在 **系统设置 → 隐私与安全性** 中为 `PadLink` 开启：
- **辅助功能（Accessibility）**
- **输入监控（Input Monitoring）**

### 3. 部署到平板端（支持开机自启）

如果已配置好 Mac 到平板的 USB-NCM SSH（假设平板地址为 `169.254.x.x`）：

```bash
# 一键编译并部署到平板（自动安装 LaunchAgent 并重启服务）
CODESIGN_IDENTITY="PadLink CodeSign" ./build.sh --deploy user@169.254.x.x
```

或手动复制 `PadLink.app` 到平板 `/Applications/PadLink.app`，并在平板上安装自启配置：

```bash
mkdir -p ~/Library/LaunchAgents
cp assets/com.rikkacode.padlink.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.rikkacode.padlink.plist
```

同样需要在平板的 **系统设置 → 隐私与安全性** 中为 `PadLink` 授予 **辅助功能** 与 **输入监控** 权限。

---

## 常用操作与快捷键

| 操作 | 效果 |
| --- | --- |
| 点击 Mac 端「开始共享键鼠到平板」 | 启用边缘滑屏与快捷键切屏 |
| 光标推向 Mac 屏幕左 / 右 / 下边缘 | 无缝切入平板控制（反向推回边缘即返回 Mac） |
| `⌃⌥Tab`（Control + Option + Tab） | 立即在 Mac 与平板之间切换控制 |
| 连按 3 次 `Esc` | 紧急收回键鼠控制权回到 Mac |
| 控制平板时按 `CapsLock` / `Fn` / `Ctrl+Space` | 瞬切平板中英文输入法（不影响 Mac 输入法） |
| 手指点击平板任意输入框 | 直接唤起虚拟键盘（即使正在共享键鼠或接着磁吸键盘） |
| 双击软键盘顶部拖拽条 | 重置虚拟键盘到底部居中 |

---

## 日志与排错

- **Mac 端日志**：`/tmp/padlink-mac.log`
  - 启动正常可见 `ax=1, listen=1` 与 `Bound PadLink peer address: 169.254.x.x (wired USB-NCM, ifIdx=...)`。
  - 每次从平板切回 Mac 会输出单次会话统计（帧率、滚动、手势 `hid=[...]` 分布）。
- **平板端日志**：`/tmp/padlink-pad.log`
  - 启动正常可见 `ax=1, listen=1`、`postEvent=1, fingerOverride=1, bgTouch=1`。
  - 每次退出远程控制会输出注入耗时统计（如 `postAvg=0.06ms`）；若某个应用输入框未弹出键盘，可查看日志中的 `Finger eval` 控件角色信息。

---

## License

[MIT](LICENSE)
