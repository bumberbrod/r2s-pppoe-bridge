# R2S PPPoE Bridge

[Русский](README.ru.md) | [English](README.md) | **简体中文**

适用于 NanoPi R2S（SD 卡）的可启动 OpenWrt 镜像，可将 PPPoE 客户端透明转换为
IP/DHCP 桥接设备。

## 设备功能

- 端口 1（WAN）：一个或多个连接运营商的 PPPoE 客户端，支持不同的用户名和
  密码，以及多个并发会话。
- 端口 2（LAN）：独立的 DHCP 服务器。每台接入设备按 MAC 地址绑定到指定的
  PPPoE 会话，并获得运营商通过 PPPoE 分配的同一个 IP 地址。Ethernet/IP ↔
  PPPoE/IP 流量双向透明转发，不使用 NAT。
- 管理端口（USB-Ethernet gadget，可选择 CDC-ECM、RNDIS 或 NCM 模拟）：设备在
  电脑上显示为以太网适配器。DHCP 为电脑分配 10.67.0.2，设备自身地址为
  10.67.0.1。
- 位于 10.67.0.1 的 LuCI 网页界面：查看和编辑 PPPoE 会话、MAC 绑定、管理端口
  DHCP、USB 模拟类型及诊断信息。
- 通过管理端口提供 root SSH 访问。
- 可选 WiFi：插入受支持的 USB WiFi 适配器后，设备自动启动开放的
  `PPPoEBridge<mac>` 接入点，并从 10.67.0.0/24 地址池为客户端分配地址，
  作为访问 LuCI 和 SSH 的第二种方式。
- 只读根文件系统（squashfs），日志存储在 tmpfs 中。配置保存在文本 UCI 文件中，
  可通过网页界面或 SSH 编辑。
- 恢复出厂设置：启动时使用带有指定标记文件的 USB 闪存盘。
- PPPoE 透传（relay）：在设备自身会话运行的同时，于 LAN 和 WAN 之间透明转发
  PPPoE discovery/session 数据包。默认关闭；启用后仅处理 LAN 侧发起的会话，
  并要求 WAN 上的单向过滤器正常工作。详见 `docs/zh-CN/pppoe-relay.md`。
- WAN 使用客户端 MAC：启用 `option client_mac_mode '1'` 的会话通过 macvlan
  使用绑定客户端的 MAC 地址，而不是设备端口的 MAC 地址。此模式要求恰好一个
  MAC 绑定，默认关闭。详见 `docs/zh-CN/pppoe-engine.md` 第 12 节。

## 预编译镜像

预编译的 sysupgrade 镜像及其 SHA-256 校验和已发布在
[Releases](https://github.com/bumberbrod/r2s-pppoe-bridge/releases)。
刷写和首次启动说明见 `docs/zh-CN/flashing.md`。

## 仓库结构

- `build/`：镜像构建文件，包括 `build.sh`（OpenWrt 25.12.5、DTS 补丁、
  overlay、sysupgrade）、`config.seed`、`patches/`、`validate_overlay.py` 和
  `verify_image.sh`。构建结果输出到 `build/out/`。详见 `docs/zh-CN/build.md`。
- `files/`：rootfs overlay，包含 UCI 配置、init 和 hotplug 脚本、USB gadget、
  PPPoE 引擎、WiFi 支持以及通过 USB 闪存盘恢复出厂设置的功能。
- `luci-app-pppoe-bridge/`：LuCI 插件，包含“PPPoE 会话”、“绑定”、“状态”、
  “诊断”和“管理”选项卡。界面源字符串为英文，翻译位于 `po/ru` 和
  `po/zh_Hans`。
- `docs/zh-CN/`：技术决策、子系统说明、构建与刷写说明、诊断方法以及实机验收清单。
- `tests/`：针对 PPPoE 引擎、DHCP、LuCI、procd、WiFi/重置、PPPoE relay、
  MAC 欺骗和已构建镜像的主机及 netns 测试。

## 构建与验证

- 构建：`docs/zh-CN/build.md`。
- 刷写与首次启动：`docs/zh-CN/flashing.md`。
- 实机验收：`docs/zh-CN/acceptance.md`。
- 故障诊断：`docs/zh-CN/troubleshooting.md`。

## 许可证

本项目源代码采用 **GNU 通用公共许可证第 2 版（GPL-2.0）**发布，完整许可证文本见
`LICENSE`。

仓库中包含的 Realtek 二进制固件文件保留其原始许可证，详见
`licenses/Realtek-firmware.txt`。构建过程中下载的 OpenWrt 和第三方软件包按其
各自的许可证发布。
