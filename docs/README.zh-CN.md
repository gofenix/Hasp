<p align="center"><img src="../website/public/assets/hasp-icon.png" alt="" width="80"></p>
<h1 align="center">Hasp</h1>
<p align="center">原生 Mac 菜单栏工具，在一个面板里整理图标、切换声音输出、管理蓝牙设备和深浅外观。</p>
<p align="center">
  <strong><a href="https://github.com/gofenix/Hasp/releases/download/v0.2.0-preview.1/Hasp-0.2.0-preview.1-universal.zip">下载 v0.2.0-preview.1 通用版 ZIP</a></strong> ·
  <a href="https://github.com/gofenix/Hasp/releases/tag/v0.2.0-preview.1">版本说明</a> ·
  <a href="../README.md">English</a>
</p>
<p align="center">macOS 26 及以上 · 支持 Apple 芯片和 Intel Mac · 中文界面</p>

> [!IMPORTANT]
> 预览版已使用 Developer ID 签名，**尚未完成 Apple 公证**。macOS 可能阻止首次打开。请先校验下载文件并阅读 [Apple 的说明](https://support.apple.com/zh-cn/102445)。

<p align="center">
  <img src="images/hasp-light.png" width="42%" alt="Hasp 浅色模式菜单栏面板">
  <img src="images/hasp-dark.png" width="42%" alt="Hasp 深色模式菜单栏面板">
  <br><sub>开发版浅色和深色模式预览，使用示例设备。下载版本的界面可能有所不同。</sub>
</p>

## 常用功能

- **整理菜单栏。** 固定常用图标，收起其余图标。需要时直接输入名称搜索，打开对应的原生菜单。
- **切换耳机。** 选中已配对的蓝牙耳机，连接后自动将声音切过去。你也可以单独选择麦克风，查看设备提供的电量信息。
- **自动切换深浅外观。** 手动切换、设定每天的切换时间，或跟随当地日出日落。
- **临时防休眠。** 可选 30 分钟、1 小时、2 小时，或一直保持唤醒直到手动关闭。

## 安装预览版

1. 下载上方 ZIP，在终端运行 `shasum -a 256 ~/Downloads/Hasp-0.2.0-preview.1-universal.zip`，与 [SHA256SUMS.txt](https://github.com/gofenix/Hasp/releases/download/v0.2.0-preview.1/SHA256SUMS.txt) 中的校验值核对。
2. 解压后将完整的 `Hasp.app` 拖入「应用程序」，从那里打开。
3. 点击菜单栏中的 Hasp，进入「设置 → 权限」，按需开启相应权限。

管理菜单栏需要辅助功能权限。在 macOS 27 上，折叠图标还需要完全磁盘访问权限，以便读写菜单栏配置。其他功能无需完全磁盘访问权限。详见[系统兼容性和测试范围](compatibility.md)。

蓝牙权限用于管理已配对的设备。新设备请先在 macOS 中完成配对。切换外观需要允许自动化控制 System Events。按当地日出日落切换时可选用定位。

## 反馈与开发

[反馈问题](https://github.com/gofenix/Hasp/issues)时，请注明 macOS 版本、Hasp 版本和复现步骤。分享截图和日志前，请移除设备名称、地址等隐私信息。

[构建、测试与诊断](development.md) · [官网源码](../website)

项目源码公开，尚未选定项目级许可证。网站第三方资源的授权信息见[第三方声明](../website/THIRD_PARTY_NOTICES.md)。
