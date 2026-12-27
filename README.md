<p align="center"><img src="Assets/AppIcon.png" width="136" alt="KittyLaserCursor Logo - 极简扁平猫头与红激光点"></p>
<h1 align="center">KittyLaserCursor（Blood 实时 3D 矢量引擎 · Windows x64 / ARM64）</h1>

<p align="center">
  <img src="https://img.shields.io/badge/Language-Blood%2073.7%25-E63946?style=flat-square" alt="Language: Blood 73.7%">
  <img src="https://img.shields.io/badge/FFI%20Bridge-C%2B%2B17%2016.8%25-3B82F6?style=flat-square" alt="FFI Bridge: C++17 16.8%">
  <img src="https://img.shields.io/badge/Platform-Windows%20ARM64%20%7C%20x64-0078D6?style=flat-square" alt="Platform: Windows ARM64 | x64">
  <a href="https://github.com/saladfinger123/KittyLaserCursor/releases/latest"><img src="https://img.shields.io/github/v/release/saladfinger123/KittyLaserCursor?style=flat-square&color=10B981" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/License-MIT-6B7280?style=flat-square" alt="License: MIT">
</p>

> **隐私声明**
>
> KittyLaserCursor 是一款本地桌面光标动画工具，不提供远程控制功能，也不保存或上传任何鼠标或键盘数据。应用在本机处理鼠标位置、点击与滚轮事件，并读取当前系统光标类型和最近一次输入的时间，用于驱动小猫动画。应用不监听键盘，不获取、记录或上传任何按键内容；“打字中”动画仅根据输入时间推测，可在托盘菜单中随时关闭；自动更新仅向 GitHub Releases API 查询公开版本元数据。

**KittyLaserCursor** 使用 **Blood** 编程语言实现完整的实时 3D 骨骼解算、SDF 轮廓追踪、16 套程序化动画片段、五次 Hermite 姿态混合与 3D 毛线球物理，通过原生 **Direct2D (`d2d1.dll`)** 在 **Windows ARM64 (`PE 0xAA64`)** 与 **Windows x64 (`PE 0x8664`)** 上实时矢量渲染，让桌面小猫以自然的有限加减速滞后追赶你的红色激光点光标。

运行时无需 WebView2、.NET、Node.js 或任何预烘焙贴图包，单一独立可执行文件仅 **~760 KB（ARM64）/ ~850 KB（x64）**。

## 下载与安装

前往 [Releases](https://github.com/saladfinger123/KittyLaserCursor/releases/latest) 下载对应架构的安装包：

- **Windows x64**：`KittyLaserCursor-2.2.0-Setup-x64.exe`（便携版：`KittyLaserCursor-Windows-x64.zip`）
- **Windows ARM64**：`KittyLaserCursor-2.2.0-Setup-arm64.exe`（便携版：`KittyLaserCursor-Windows-arm64.zip`）

## 动画与互动特性（对标 `#play`）

- **全 360° 实时程序化动画与五次 Hermite 过渡**：
  - 实时 3D 骨骼 FK/IK、48 方向 SDF 软融合轮廓与抗锯齿矢量绘制，任意角度、任意 DPI（`PerMonitorV2`）与任意尺寸均保持清晰平滑
  - 66 通道五次 Hermite 姿态跨段融合（尾巴 1.6× 滞后跟随）、四足锁定步态 IK（原地转身不滑步）、加速度惯性弹簧与实时目光追踪（头部与眼神跟随光标）
- **完整手势与交互**：
  - 移动鼠标：有限加减速滞后追赶、远距离冲刺（Dash）、行走/奔跑迟滞切换与步幅同步；静止后自然踱步退避至侧上方安全泊位，不遮挡当前视线与文字
  - 静置自动演进：站立待机 → 退避泊位 → 坐下 → 趴下 → 蜷缩入睡（飘 `Zzz`）→ 轻动慢醒伸懒腰（2.8s）或大动快醒跳起（0.26s）
  - 左键 / 右键 / 中键单击：对应左爪、右爪、双爪连击拍打（从泊位点击即刻出爪，带 3D 目标瞄准与冲击线特效）
  - 滚轮：速度驱动的连续团身翻滚（`roll`），停止滚动后自动回正起身
  - 轻柔来回抚摸（`soft` 节奏检测）：触发 `purr360` 开心转圈、眯眼、飘爱心与呼噜声波
  - 快速剧烈晃动（`hard` 摇晃检测）：触发 3.6s `spinFall` 陀螺眩晕、摔倒划爪、螺旋眼与头顶绕星
  - 左键拖拽：普通区域拖拽时在光标右下方生成实时 3D 旋转毛线球（光标保持可见、选文字/拉边框不误触），毛球丝滑跟随光标、猫咪加速奔跑追球，松手后惯性滚出并转头目送
  - 托盘右键「喵一声 (Meow!)」：张嘴露舌与小虎牙，弹出手绘风格 `MEOW!` 气泡
- **系统托盘、个性化、状态动画与自动更新**：
  - 右键托盘分级子菜单支持：
    - **猫咪花色（6 种）**：黑猫、橘猫（3D 曲面虎斑条纹）、三花、布偶、银渐层、金渐层（基于可见表面色块场，稳态 0 堆分配）
    - **猫咪大小**：小 (55) / 中 (78) / 大 (116)
    - **猫咪透明度**：100% / 85% / 70% / 55% / 40%（整窗平滑透明，不透出内部图层）
    - **激光笔大小与颜色**：仅将普通箭头、手形链接（细外环）、后台忙（270° 静态弧）替换为激光样式，编辑 I-Beam / 窗口缩放 / 十字 / 禁止等 11 类系统光标保持原生高辨识；支持小 / 中 / 大 3 档与红 / 绿 / 蓝 / 紫 / 橙 5 色及 DPI 感知动态重建
    - **状态动画**：载入中（系统等待/后台忙/下载更新时歪头 + 额头 8 点旋转指示）、打字中（零键盘监听的输入节拍判定 + 迷你小键盘交替敲击）、悬停链接好奇探头，均可独立开关并自动按 30 FPS 降帧省电
  - 开机自动启动读写 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\KittyLaserCursor`，与安装向导中的开机自启选项实时同步，无需管理员权限
  - 自动更新通过系统 WinHTTP 在后台线程异步检查 [GitHub Releases](https://github.com/saladfinger123/KittyLaserCursor/releases/latest)，按当前架构（`arm64` / `x64`）自动匹配安装包，使用 Windows CNG 校验 `SHA256SUMS.txt` 后静默升级并自动重启新版
  - 双击托盘图标快速暂停/恢复；悬停显示实时帧率
  - 独立守护子进程（`--guard`）在主进程异常退出时自动恢复系统指针，并支持 `--restore` 手动恢复
  - 偏好文件保存于 `%LOCALAPPDATA%\KittyLaserCursor\preferences.txt`（自动兼容迁移旧版路径）

## 架构设计

> **关于 GitHub 侧边栏语言统计的说明**
>
> GitHub Linguist 尚未收录 `.blood` 文件扩展名，因此仓库侧边栏仅对辅助代码（C++ FFI 桥接、Inno Setup 与 PowerShell）做了百分比归一化。实际全仓代码构成如下：**Blood 73.7%**（12 个文件 / 8,021 行）、**C++17 16.8%**（1 个 Win32/Direct2D 桥接文件 / 1,769 行）、**Inno Setup 6.5%**（2 个文件 / 529 行）、**PowerShell 3.0%**（1 个构建脚本 / 273 行）。

| 文件 | 语言 | 职责 |
| --- | --- | --- |
| `pose.blood` | Blood | 70 字段 `Pose` 结构、66 通道打包/解包、角度包裹插值与左右镜像 |
| `clips.blood` | Blood | Fritsch-Carlson 单调三次样条（PCHIP）与全部 16 套程序化动画片段 |
| `controller.blood` | Blood | `CatController` 状态机、`ShakeDetector`（轻抚/猛晃识别）、五次 Hermite 混合器、状态动画仲裁与四足锁定 IK |
| `activity.blood` | Blood | 零堆分配 `ActivityDetector`（光标状态防抖 + 零键盘监听的 `GetLastInputInfo` 节拍判定 + 49.7 天回绕安全） |
| `rig.blood` | Blood | 3D 骨骼解算、椭球体 SDF 场、Marching Squares 轮廓追踪、橘猫 3D 条纹、表情眼嘴、边缘高光与粒子 FX；缓冲全部复用，稳态渲染每帧 0 次堆分配 |
| `yarn.blood` | Blood | 3D 旋转矩阵毛线球、30 条球面缠线、15 节随动尾线、壁面反弹与重力物理 |
| `app.blood` | Blood | 60 FPS 与自适应降帧主循环、Raw Input 鼠标/滚轮处理、双 Direct2D 分层窗口合成、托盘与 `--benchmark` |
| `prefs.blood` | Blood | `%LOCALAPPDATA%\KittyLaserCursor\preferences.txt` 读写与容错解析 |
| `updater.blood` | Blood | SemVer 版本解析/比较、GitHub Releases JSON 架构资产筛选、可信域名与 `SHA256SUMS.txt` 校验解析 |
| `main.blood` | Blood | CLI 模式分发（`--restore` / `--guard` / `--benchmark` / `--check-update` / 正常托盘启动）与单实例锁 |
| `win32.blood` | Blood | `extern service Win32` 与 Direct2D 矢量画布 FFI 声明 |
| `catcursor_tests.blood` | Blood | 纯 Blood 单元测试（姿态打包、16 片段求值、轻抚/猛晃手势、睡眠唤醒、滚轮翻滚、喵叫、3D 毛线球、窗口裁剪边界、缓冲复用与零堆分配、偏好与 CLI） |
| `platform/d2d_bridge.cpp` | C++17 | 精简 Win32/Direct2D（CPU 光栅化，避免逐帧 GPU 回读）/RawInput/Tray/Timer FFI 桥接，仅内嵌 `Assets/AppIcon.ico` |
| `tools/build.ps1` | PowerShell | 一键检查、测试、Lint、ARM64 编译、PE 图标/Manifest 嵌入与 ZIP 打包 |

## 从源码构建（Windows ARM64）

### 环境要求

- **Blood 工具链**（已验证 `blood 0.0.23`）
- **Visual Studio 2022 Build Tools**（含 ARM64 LLVM/Clang 16+、`lld-link` 与 Windows SDK）

无需安装 Node.js 或任何 npm 依赖。

### 一键构建与打包

```powershell
# 构建本机 ARM64 可执行文件、便携 ZIP 与安装程序
.\tools\build.ps1

# 交叉编译 x64 可执行文件、便携 ZIP 与安装程序
.\tools\build.ps1 -Target windows-x64

# 一键同时构建并打包 ARM64 + x64（生成 KittyLaserCursor-<ver>-Setup-arm64.exe 与 KittyLaserCursor-<ver>-Setup-x64.exe）
.\tools\build.ps1 -Target all
```

### 测试与自检

```powershell
blood check
blood test
blood lint

# 10 秒实机 Direct2D 实时渲染基准测试（不修改系统指针）
Start-Process .\dist\KittyLaserCursor.exe -ArgumentList '--benchmark' -Wait
Get-Content .\benchmark.txt   # fps、最小帧间隔，以及单帧实际工作耗时 work_avg_ms / work_max_ms
Remove-Item .\benchmark.txt

# 手动恢复系统指针方案
Start-Process .\dist\KittyLaserCursor.exe -ArgumentList '--restore' -Wait
```

## 许可协议

遵循 [MIT License](LICENSE)，灵感参考自 [SpaceX-Vision/CatCursor](https://github.com/SpaceX-Vision/CatCursor) 与 [cat-cursor-xi.vercel.app/#play](https://cat-cursor-xi.vercel.app/#play)。
