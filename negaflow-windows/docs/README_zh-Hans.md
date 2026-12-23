<h1 align="center">negaflow-scanner-sane for Windows</h1>

<p align="center">把 SANE 胶片扫描仪接到 Windows 上 negaflow 的插件</p>

<p align="center">
  <a href="#"><img src="https://img.shields.io/badge/version-1.1.3-EF8B26" alt="1.1.3"></a>
  <a href="#"><img src="https://img.shields.io/badge/Windows-11-0078D4?logo=windows&logoColor=white" alt="Windows 11"></a>
  <a href="../../LICENSE"><img src="https://img.shields.io/badge/license-GPL--2.0--or--later-6E7781" alt="GPL 2.0+"></a>
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="README_ko.md">한국어</a> ·
  <a href="README_ja.md">日本語</a> ·
  <strong>简体中文</strong> ·
  <a href="README_fr.md">Français</a> ·
  <a href="README_de.md">Deutsch</a>
</p>

<p align="center">
  <a href="../../README_zh-Hans.md">共用文档</a> ·
  <a href="../../negaflow-mac/docs/README_zh-Hans.md">macOS</a>
</p>

---

## 需要什么

- Windows 11，64 位
- 先装好 negaflow 1.1.1 或更高
- SANE 支持的胶片扫描仪

SANE 的可执行文件已经在安装包里，不需要另外下载。

## 安装

在 [Releases](https://github.com/habinsong/negaflow-scanner-sane/releases) 下载
`negaflow-sane-1.1.3-win-x64.exe` 并运行。

1. 选语言，按提示操作。
2. 快结束时会问要不要打开扫描仪通路。只有这一步需要管理员确认。
3. 重开 negaflow，扫描仪的操作就出现了。

## 和 VueScan 或 SilverFast 一起用

可以一起用。

这个插件通过 Windows 本身提供的扫描仪驱动通路（`usbscan.sys`）和设备通信，不替换也不覆盖
驱动，所以其他扫描软件原来用的东西都还在。

只有一条要注意：同一时间只能有一个程序占用扫描仪。在 negaflow 里扫描时先关掉 VueScan，
反过来也一样。

## 卸载

用开始菜单的`卸载 negaflow 扫描仪插件`，或者设置里的应用列表。

卸载时会问一次要不要把安装时打开的扫描仪通路还原。还原了 Windows 就回到原来的驱动，
跳过则通路保留。无论选哪个，negaflow 本体和照片都不动。

只删除它安装的文件。你自己放进插件文件夹的文件会保留。

## 找不到扫描仪时

按顺序排查。

1. **重开过 negaflow 吗。** 应用在启动时读插件，装完要重开一次。
2. **电源和 USB。** 看设备管理器里有没有作为映像设备出现。
3. **有没有别的程序占着。** 关掉 VueScan、SilverFast 或厂商的工具。
4. **安装时跳过了打开扫描仪通路吗。** 跳过了就再运行一次安装程序，这次选是。

还是不出现的话，可以自己看插件是怎么找的。

```powershell
& "$env:LOCALAPPDATA\Negaflow\Plugins\sane\negaflow-scanner-sane.exe" detect
```

找到设备会返回 JSON。空列表说明 SANE 那一层就没找到。报错的话，错误信息就是原因。

把 `detect` 换成 `diagnose`，会打印插件版本和所用的 `scanimage.exe`。报告问题时请附上这段输出。

## 扫描扫到一半停住

- 如果接在 USB 集线器上，直接插到电脑上试试。胶片扫描数据量大，集线器有时会掉。
- 检查省电设置有没有把 USB 端口断电。
- 把分辨率降一档看看。降了能过说明是传输速度的问题。

## 验证过的设备

| 扫描仪 | 验证内容 |
|---|---|
| Plustek OpticFilm 8100 | 预览与正式扫描、多档分辨率、彩色与灰度、8 位与 16 位 |
| Epson Perfection V700 | 预览与正式扫描、多档分辨率、红外通道、彩色与灰度 |

这里写的是实际跑过的组合。不在表里的扫描仪也可能能用，只是没验证过。

## 构建

```powershell
git clone https://github.com/habinsong/negaflow-scanner-sane.git
cd negaflow-scanner-sane

cmake -S negaflow-windows -B build -A x64 `
  "-DCMAKE_TOOLCHAIN_FILE=$env:VCPKG_ROOT\scripts\buildsystems\vcpkg.cmake" `
  -DVCPKG_TARGET_TRIPLET=x64-windows-static
cmake --build build --config Release
ctest --test-dir build -C Release --output-on-failure
```

需要 Visual Studio 2022 或更高、CMake 3.25 或更高，以及 vcpkg（设置 `VCPKG_ROOT`）。

制作安装程序：

打包需要静态链接的 TIFF、zlib、RapidJSON 的源码目录。下载 [v1.1.3](https://github.com/habinsong/negaflow-scanner-sane/releases/tag/v1.1.3) 的 Windows 对应源码包，指定解压后的 `source/plugin-dependencies` 目录；下面的 `C:\source\plugin-dependencies` 是示例路径。打包程序会把这些源码与已安装的 vcpkg 版本核对，并收集 SANE 原始源码包、各随附 DLL 的源码包及完整许可证。缺少源码或版本不匹配时会停止打包。MSYS2 中需要有 `zstd`。

```powershell
.\negaflow-windows\scripts\build-installer.ps1 -PluginDependencySources C:\source\plugin-dependencies -Overwrite
```

已安装的版本与该目录不一致时，先生成新目录。脚本只收集构建时 vcpkg 已取得的源码包和端口配方，以及旧目录中的 NSIS 源码，不下载任何内容。

```powershell
py -3 .\negaflow-windows\scripts\collect-plugin-sources.py --installed .\build\vcpkg_installed `
  --previous C:\source\plugin-dependencies --output C:\source\plugin-dependencies-new
```

## 相关文档

- [共用文档](../../README_zh-Hans.md)
- [macOS 文档](../../negaflow-mac/docs/README_zh-Hans.md)
- [来源说明](../../PROVENANCE.md)
- [第三方声明](../../THIRD_PARTY_NOTICES.md)
