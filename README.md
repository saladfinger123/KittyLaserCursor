[![BloodPkg](https://bloodpkg.org/badge/saladfinger123/kittylasercursor.svg)](https://bloodpkg.org/pkg/saladfinger123/kittylasercursor/)

<div align="center">
  <img src="Assets/AppIcon.png" width="120" alt="KittyLaserCursor">
  <h1>KittyLaserCursor</h1>
  <p>把鼠标指针变成红色激光点，让一只小猫在桌面上追它。</p>
  <p><a href="https://github.com/saladfinger123/KittyLaserCursor/releases/latest"><strong>下载</strong></a> · Windows x64 / ARM64 & macOS Apple Silicon</p>
</div>

## 下载

到 [Releases](https://github.com/saladfinger123/KittyLaserCursor/releases/latest) 按电脑类型选择：

| 你的电脑 | 安装版 | 便携版 |
| --- | --- | --- |
| Windows (Intel / AMD) | `...-Setup-x64.exe` | `...-Windows-x64.zip` |
| Windows (骁龙 / ARM64) | `...-Setup-arm64.exe` | `...-Windows-arm64.zip` |
| macOS (Apple Silicon M1–M4) | `...-macOS-arm64.dmg` | `...-macOS-arm64.zip` |

> macOS 版暂未做 Apple 公证，首次打开若提示“无法验证开发者”，请在「访达 → 应用程序」中右键打开，或在终端执行 `xattr -cr /Applications/KittyLaserCursor.app`。

## 怎么玩

| 你做什么 | 小猫做什么 |
| --- | --- |
| 移动鼠标 | 跟着追，离得远就冲刺；高速急转会刹车漂移 |
| 停下不动 | 走到旁边让开，然后坐下、趴下、睡着 |
| 左 / 右 / 中键单击 | 左爪、右爪、双爪拍过去 |
| 滚动滚轮 | 团成球打滚 |
| 轻轻来回晃 | 开心转圈、打呼噜 |
| 用力猛晃 | 转晕摔倒 |
| 按住左键拖动 | 追一个毛线球 |

右键托盘图标可以调整花色（7 种：黑猫、橘猫、三花、长毛布偶、银渐层、金渐层、暹罗）、大小、透明度，激光点的大小和颜色，以及开机启动。双击托盘图标暂停或继续。

Windows 下只有普通箭头、链接手形和后台忙这几种指针会换成激光点，文字输入、缩放等指针保持原样；macOS 下在系统指针上方叠加激光点浮层，不会修改系统指针。

## 隐私

KittyLaserCursor 只在本机处理数据。

- 读取鼠标位置、点击、滚轮、当前指针类型和最近一次输入的时间，用来驱动动画。
- 不监听键盘，不知道你按了什么。“打字中”动画只是按输入时间推测的，可以在托盘菜单里关掉。
- 不保存、不上传任何鼠标或键盘数据，也没有远程控制功能。
- 联网只用于向 GitHub 检查和下载更新。

## 异常退出后指针没恢复？

一般会自动恢复。如果没有，运行：

```powershell
.\KittyLaserCursor.exe --restore
```

## 从源码构建

项目用 Blood 语言编写，另各有一个平台桥接文件（Windows 为 Direct2D/Win32 C++，macOS 为 Cocoa/CoreGraphics Objective-C++）。GitHub 还不认识 `.blood` 文件，所以右侧的语言占比没有算进主体代码。

Windows 需要 Blood 工具链（已验证 `0.0.23`）和 Visual Studio 2022 Build Tools；macOS 需要 macOS 15+ Apple Silicon、Xcode Command Line Tools 与 Blood 工具链。

```powershell
# Windows
.\tools\build.ps1                       # ARM64
.\tools\build.ps1 -Target windows-x64   # x64
.\tools\build.ps1 -Target all           # 两个都构建

# macOS (Apple Silicon)
./tools/build_macos.sh                  # 生成 .app、.dmg 与 .zip

blood check
blood test
blood lint
```

## 致谢与许可

创意参考 [SpaceX-Vision/CatCursor](https://github.com/SpaceX-Vision/CatCursor)（[在线演示](https://cat-cursor-xi.vercel.app/#play)）。代码以 [MIT](LICENSE) 许可发布。
