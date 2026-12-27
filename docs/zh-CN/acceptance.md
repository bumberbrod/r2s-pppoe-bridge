# R2S PPPoE Bridge 验收——技术规格检查清单

[English](../acceptance.md) | [Русский](../ru/acceptance.md) | **简体中文**

本文档用于设备实机验收：逐项列出技术规格 → 实现位置 →
无需硬件即可完成的自动检查 → 需要手动检查的具体内容以及成功判定标准。

相关文档：刷写和首次启动步骤——`docs/zh-CN/flashing.md`；
已采用的架构决策——`docs/zh-CN/decisions.md`；
各子系统的行为——`docs/zh-CN/pppoe-engine.md`、`docs/zh-CN/pppoe-relay.md`、
`docs/zh-CN/luci-plugin.md`、`docs/zh-CN/wifi-reset.md` 和 `docs/zh-CN/build.md`。

图例：**自**——已通过自动检查（主机脚本，无需硬件）；
**实**——只能在硬件上检查（实机验收）。

---

## 1. 验收产物

2026 年 10 月 14 日基于 master 构建（S1–S6 已合并），OpenWrt 25.12.5，revision
`r33051-f5dae5ece4`，187 个软件包。

| 参数 | 值 |
|---|---|
| 镜像（发布名称） | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| 大小 | 11 152 462 字节（解压后 192 MiB） |
| sha256（两份副本一致） | `2f94ac6f85a6d2f06e4beab380069a2a61adcec6ca25b3b97f46617f84b4e625` |
| 分区布局 | MBR：分区 1——ext4 `kernel`（16 MiB，`kernel.img` FIT + `boot.scr`）；分区 2——squashfs（128 MiB，rootfs：5.30 MiB 数据 + 122.69 MiB 用于 `rootfs_data`） |
| DTB | `usb@ff580000`——`dr_mode = "peripheral"`，`usb@ff600000`——`"host"`，型号为 NanoPi R2S |
| 镜像验证 | `tests/validate_image.sh`——157 项检查，0 项失败；`build/verify_image.sh`——107 项检查，0 项失败；负向对照 `tests/validate_image-negative.sh`——13/0 |
| 运行日志 | `build/out/validate_image-s5.log`、`build/out/verify_image-s5.log`、`build/out/last-build.log` |

验收时附带的材料：

| 产物 | 位置 |
|---|---|
| sysupgrade 镜像（squashfs） | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| 镜像的标准副本 | `build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz` |
| 校验和 | `build/out/sha256sums.txt` |
| 软件包清单 | `<构建树>/bin/targets/rockchip/armv8/*.manifest` |
| 镜像验收验证 | `tests/validate_image.sh`（输出见记录） |
| 验证的负向对照 | `tests/validate_image-negative.sh`（缺少必需软件包文件的变异镜像 → 验证器必须失败） |
| 镜像构建检查 | `build/verify_image.sh`（结构、DTB、overlay、模块、rc.d） |
| 子系统主机测试 | `tests/*.sh`（数量见 §3） |

---

## 2. 技术规格检查清单

### T1. 运营商端口上的多个并发 PPPoE 会话（**自 + 实**）

* 技术规格：WAN 端口——使用一个或多个 PPPoE 客户端连接运营商（不同的
  用户名/密码），同时建立 2–4 个会话（`docs/zh-CN/decisions.md` 第 2 条）。
* 实现：`files/usr/lib/pppoe-bridge/common.sh`（逻辑）、
  `files/etc/init.d/pppoe-bridge`（START=18，将会话配置写入 netifd）、
  `files/etc/hotplug.d/iface/99-pppoe-bridge`（会话事件）、
  `files/etc/uci-defaults/80-pppoe-bridge`（首次启动）、
  `/etc/config/pppoe-bridge`（`config session` 节），软件包 `ppp`、
  `ppp-mod-pppoe`。工作机制见 `docs/zh-CN/pppoe-engine.md`。
* **自**：`tests/pppoe-engine-test.sh`——498 项检查；`tests/dhcp-netns-test.sh`
  （netns 中真实的 dnsmasq + udhcpc）——71 项检查。
* **实**：使用真实账号建立两个会话（`/etc/config/pppoe-bridge`），执行
  `/etc/init.d/pppoe-bridge reload`，然后执行 `ifstatus wan1`/`ifstatus wan2`——
  两者均为 `up`，且各自获得运营商分配的 IP。

### T2. LAN 端口上的客户端准确获得运营商 IP，不使用 NAT（**自 + 实**）

* 技术规格：LAN 上的每台设备都通过 MAC 绑定到特定会话，并获得
  运营商分配的同一个 IP；流量双向透明传输（`README.md`、
  `docs/zh-CN/decisions.md` 第 3 条）。
* 实现：`common.sh` 中的半桥（移除 `ppp` 上的地址、在客户端网桥上设置
  `<IP/24>.1`、基于源 IP 的策略路由、按 MAC 进行 DHCP 分配、MSS-clamp、
  ARP）、`/etc/config/dhcp`（`clients` 实例）、`/etc/config/firewall`
  （`forward lan→wan`）。地址分配模式见第 7 条和第 13 条决策
  （`addr_mode` = `net30`（默认）/ `net24` / `strict32`）。
* **自**：`tests/pppoe-engine-test.sh`（498）——MAC 绑定、地址分配和
  DHCP 分配；`tests/dhcp-netns-test.sh`（71）——真实 DHCP 分配。
* **实**：LAN 端口后的客户端通过 DHCP 获得地址；客户端上的 `ip -4 addr`
  与 PPPoE 会话地址**一致**；从客户端执行 `traceroute 8.8.8.8` 不经过
  NAT 节点（第一跳是客户端网段的网关）；更改 MAC 绑定后，客户端获得另一个
  会话的地址。

### T3. 管理端口：USB-Ethernet 设备（RNDIS/ECM/NCM）（**自 + 实**）

* 技术规格：设备在 PC 上显示为以太网适配器，至少支持两种模拟类别和
  串行控制台；设备地址为 `10.67.0.1`，PC 地址为 `10.67.0.2`。
* 实现：DTS 补丁（`build/patches/900-…-usb20-otg-peripheral.patch`）、
  `files/etc/init.d/usbgadget`（configfs 设备、`usb_mode`、`usb_serial`）、
  `files/etc/config/network`（`br-mgmt`，将 `usb0` 加入网桥）、
  `files/etc/config/dhcp`（地址池 `10.67.0.2–50`）。配置位于“管理”选项卡
  （`docs/zh-CN/luci-plugin.md`）。
* **自**：`build/verify_image.sh`（模块 `usb_f_rndis/ecm/ncm/acm`、
  `libcomposite`、`dwc2`、`udc-core`；overlay；rc.d）、
  `tests/validate_image.sh`（DTB `usb@ff580000.dr_mode = "peripheral"`）、
  manifest（`kmod-usb-gadget-*`）。
* **实**：PC 识别到适配器并获得 `10.67.0.2`；在 `rndis`、`ecm`、`ncm`
  之间切换 `usb_mode`（`uci set` + `usbgadget restart` + 重新插拔线缆）——
  三种类别下适配器均能启动；`/dev/ttyACM0` 提供控制台；
  `/etc/init.d/usbgadget status` 显示 `usb_mode`、UDC 和网桥；
  **在 R2S 保持连接时重启 PC**（不要拔下线缆，任务卡 S14）：管理连接在
  ≤10 秒内自动恢复，`logread | grep usbgadget` 显示重新枚举，`status`
  显示监控进程仍在运行（`надзор: pid …`）。

### T4. 10.67.0.1 上的 LuCI Web 界面（**自 + 实**）

* 技术规格：通过管理端口访问 LuCI——查看会话状态、编辑会话、MAC 绑定、
  管理端口 DHCP，以及选择 USB 模拟类型。
* 实现：软件包 `luci-app-pppoe-bridge/`（选项卡
  `htdocs/ru/luci-static/resources/view/pppoe-bridge/*.js`，rpcd 插件
  `root/usr/share/rpcd/ucode/pppoe-bridge.uc`，菜单和 ACL 位于
  `root/usr/share/luci` 与 `root/usr/share/rpcd/acl.d`）、
  `files/etc/config/uhttpd`（80/443）、`files/etc/config/firewall`
  （`mgmt` 区域）。界面说明见 `docs/zh-CN/luci-plugin.md`。
* **自**：`tests/luci-app-test.sh`——174 项检查（选项卡：277；其中
  T9 本地化检查：po/ru 和 po/zh_Hans 的完整性、`msgfmt --check`、
  通过 `po2lmo` 构建 `.lmo`、pot 的时效性；任务卡 S8 的 `diagnostics`
  方法和“诊断”选项卡：故障原因、引擎/procd 状态、日志、中继、USB 设备；
  任务卡 S11 的“PPPoE 透传”选项卡：表单字段与引擎及 `status.relay` 一致；
  任务卡 S12 的“入站连接 (WAN→LAN)”部分：模式、端口列表、验证以及引擎
  读取已保存配置）；`tests/procd-doctor-test.sh`（任务卡 S8：procd 触发器、
  `doctor`、`proxy_arp=0`；任务卡 S12：入站配置失败原因）；
  `tests/validate_image.sh`（镜像中的插件文件、翻译 `.lmo` 和 rpcd 脚本
  权限）、manifest（`luci-app-pppoe-bridge`、
  `luci-i18n-pppoe-bridge-ru/-zh-cn`、`luci-i18n-base-ru/-zh-cn`）。
* **实**：打开 `http://10.67.0.1/`，“状态”、“会话”、“绑定”、“诊断”、
  “管理”选项卡均能无错误地加载数据；在 LuCI 中编辑会话后会生效
  （`uci show pppoe-bridge`）；可通过“管理”选项卡切换 USB 模拟类型。
* **实（任务卡 S8）：编辑配置并点击“Save & Apply”会在无需手动执行命令的
  情况下重启引擎**——在设备上：在“PPPoE 会话”选项卡中添加/启用会话，
  点击“Save & Apply”，会话应在约 10 秒内自行建立（`ifstatus <名称>`，
  `logread` 中出现 `pppoe-bridge` 应用配置的日志行）；“诊断”选项卡中的
  procd 行显示“服务已激活，config.change 触发器已就位”。反向检查：
  `/etc/init.d/pppoe-bridge doctor` 能找出故障原因（例如密码错误 →
  “用户名/密码错误”）。主机上只能模拟 procd（`tests/procd-doctor-test.sh`）——
  此处检查真实的 procd/ubus。
* **实（语言，任务卡 S7）**：在 System → Language and Style 中将语言切换为
  俄语和简体中文——插件选项卡和 LuCI 本身都应完成翻译（镜像中包含
  `luci-i18n-pppoe-bridge-ru/-zh-cn` + `luci-i18n-base-ru/-zh-cn`）；
  英语是界面的源语言。语言列表在选择器中直接可见，无需手动修改
  `/etc/config/luci`（`uci show luci.languages`）。

### T5. 通过管理端口进行 SSH root 登录（**自 + 实**）

* 技术规格：可通过管理端口（且仅能通过该端口）使用 SSH。
* 实现：`files/etc/config/dropbear`（`option Interface 'mgmt'`）、
  `files/etc/config/firewall`（`mgmt` 区域中的 22 端口规则）。
* **自**：`build/validate_overlay.py`（dropbear——`mgmt` 接口；firewall——
  22/80/443）、`tests/validate_image.sh`（解析镜像中的 UCI）。
* **实**：`ssh root@10.67.0.1` 可以连接；更改密码后只能使用密码登录；
  从客户端端口（LAN 后方）无法访问 22/tcp。

### T6. 管理 WiFi 接入点（可选）（**自 + 实**）

* 技术规格：插入 USB-WiFi 适配器后，自动启动开放 AP `PPPoEBridge<mac>`，
  使用 `10.67.0.0/24` 地址段——作为访问 Web 和 SSH 的第二条路径。
* 实现：`files/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap`、
  `files/usr/lib/pppoe-bridge/wifi-ap.sh`，软件包 `kmod-mt7601u`、
  `kmod-rtl8xxxu`、`kmod-ath9k-htc` + 固件、`wpad-mini`、`wifi-scripts`。
  工作机制和芯片列表见 `docs/zh-CN/wifi-reset.md` §1。
* **自**：`tests/wifi-reset-test.sh`——155 项检查（场景 W1–W12，包括
  任务卡 S17 的适配器拔出/重新插入）；`tests/validate_image.sh`（模块、
  固件、`wpad`、`/sbin/wifi`、`iw`、`regulatory.db`）；manifest（驱动软件包）。
* **实**：将列表中的适配器插入 USB-A 端口 → 空中出现 SSID
  `PPPoEBridge<mac>`；手机无需密码即可连接并获得 `10.67.0.2–50` 中的地址；
  LuCI 和 SSH 均可打开；开机前插入的适配器会在启动时启动接入点
  （coldplug）；拔出适配器并重新插入同一端口不会创建重复配置节
  （`uci show wireless`）。

### T7. 只读根文件系统，仅写入配置，配置为文本文件（**自 + 实**）

* 技术规格：根文件系统只读（squashfs），日志位于 tmpfs；仅写入配置；
  配置为文本文件（UCI/文本），可通过 SSH 使用 vim 编辑（`README.md`）。
* 实现：squashfs 镜像（build/）、overlay 文件 `files/**`（UCI 和 shell）、
  `/etc/config/*` 为普通文本文件，`/etc/firewall.user` 作为扩展点。
* **自**：`tests/validate_image.sh` §1（squashfs + 为 `rootfs_data` 预留空间 +
  `fstools`/`overlayfs` → `/etc/config` 将可写）、§3（镜像中的所有 UCI 文件
  均可解析）、§4（所有脚本的 ash 语法）、§5（`/etc` 中没有 world-writable
  文件）、§8（镜像中有 `uci`/`firstboot`）——数量见 §3。
* **实**：设备上的 `mount` 显示 `/rom` = squashfs（`ro`），`/` = overlayfs
  （`rw`）；通过 `vi` 修改 `/etc/config/pppoe-bridge` 后重启仍然保留；
  无法写入 squashfs 层（`touch /rom/etc/x` → `Read-only file system`）；
  重启后日志为空（tmpfs）。

### T8. 使用 USB 闪存盘恢复出厂设置（**自 + 实**）

* 技术规格：启动时，带有特定名称文件的闪存盘会将设备恢复到出厂配置。
* 实现：`files/etc/hotplug.d/block/99-factory-reset`、
  `files/usr/lib/pppoe-bridge/factory-reset.sh`、
  `files/etc/init.d/factoryreset-usb`（START=99，`status`——仅生成报告而不执行）。
  工作机制见 `docs/zh-CN/wifi-reset.md` §2。
* **自**：`tests/wifi-reset-test.sh`——场景 R1–R7（`mount -o ro` →
  `firstboot -y` → `reboot` 的顺序、介质上没有文件、非 USB 分区、重复事件、
  `firstboot` 错误）。
* **实**：根目录含 `FACTORY_RESET` 的闪存盘 → 设备恢复出厂设置并重启；
  重置后 root 密码为空，LuCI 选项卡为空，未配置会话；取出闪存盘（否则每次
  启动都会重置）；检查后介质未被修改；`/etc/init.d/factoryreset-usb status`
  显示找到的介质但不执行重置。

### T9. PPPoE 透传中继 LAN↔WAN（**自 + 实**）

* 技术规格（第 6 条决策）：PPPoE 帧在端口 2（LAN）和端口 1（WAN）之间透明
  转发，LAN 后方的客户端建立自己的会话；与设备自身的会话并行工作。
  自任务卡 S9 起，**默认禁用**（`relay.enabled=0`），启用后的中继仅服务
  从 LAN 侧发起的会话（2026 年 10 月 15 日实机验收，见
  `docs/zh-CN/pppoe-relay.md` 的插注和 §7）。
* 实现：软件包 `rp-pppoe-common`（`/etc/config/pppoe`）和 `rp-pppoe-relay`
  （`/usr/sbin/pppoe-relay`、`/etc/init.d/pppoe-relay`，START=50）；
  `/etc/config/pppoe-bridge` 中的 `config relay` 节（默认 `enabled '0'`）；
  配置节生成、bridge 族 ACL（LAN 客户端）和 WAN 单向过滤器
  `netdev pppoe_relay_wan`（运营商端口的 ingress 钩子）位于
  `common.sh`/`files/etc/init.d/pppoe-bridge`。说明见
  `docs/zh-CN/pppoe-relay.md`。
* **自**：`tests/relay-test.sh`——141 项检查；`tests/relay-netns-test.sh`——
  真实内核上的 20 项检查（netns：中继、bridge 族 ACL——外来 MAC 被阻断，
  本机 MAC 可通过）；`tests/relay-wan-netns-test.sh`——28 项检查
  （netns：WAN 单向过滤器 + 使用真实守护进程的“WAN 网段上的外来客户端”
  场景）；`tests/validate_image.sh`（软件包和 `S50/K50pppoe-relay` 符号链接）；
  `build/verify_image.sh`（镜像中的 `relay` 节默认**禁用**，`nf_tables.ko`
  支持 bridge 和 netdev 族）。
* **实**：LAN 端口后的客户端建立自己的 PPPoE 会话（例如，PC 使用自己的
  会话连接同一运营商）——该会话与设备会话并行工作；启用中继时，WAN 网段上
  的外来客户端可以建立自己的会话（在 netns 中检查，见
  `docs/zh-CN/pppoe-relay.md` §5 检查清单第 2a 项）；过滤器规则中的 MAC 与
  端口 MAC 一致；`relay.mac` 中没有外来 MAC → ACL 被禁用（见
  `docs/zh-CN/pppoe-relay.md`）。

### T10. 管理网段隔离（仅管理）（**自 + 实**）

* 技术规格（第 4 条决策）：管理端口仅用于 Web 和 SSH，不从该端口路由会话
  流量。
* 实现：`files/etc/config/firewall`——`mgmt` 区域（允许进入 22/80/443 和
  DHCP，`forward REJECT`），`wan`/`lan` 区域——进入 REJECT，无 NAT。
* **自**：`build/validate_overlay.py`（mgmt 地址、DHCP 地址池、区域和规则）、
  `tests/validate_image.sh` §3。
* **实**：从管理端口上的 PC 执行 `ping 8.8.8.8` 不通（没有通往外部的路由），
  `10.67.0.1` 可访问；从客户端端口无法访问 `10.67.0.1`；客户端 IP 地址
  不使用 NAT 即可访问外部（见 T2）。

### T11. 地址分配和重新连接策略（**自 + 实**）

* 技术规格（第 7、8 条决策）：客户端地址分配模式 `net24`/`strict32`；
  可配置的 redial 策略，防止密码错误时触发“封禁”。
* 实现：`/etc/config/pppoe-bridge` 中的 `settings`（`addr_mode`、
  `redial_*`、`lcp_echo_*`），实现位于 `common.sh`、
  `files/etc/hotplug.d/iface/99-pppoe-bridge`。说明见
  `docs/zh-CN/pppoe-engine.md`。
* **自**：`tests/pppoe-engine-test.sh`（包括 strict32 和 redial 场景）、
  `tests/dhcp-netns-test.sh`。
* **实**：能够处理 off-subnet 网关的客户端通过 `strict32` 获得地址
  （/32 掩码 + 通过选项 121 下发的路由）；会话密码错误 → 在
  `auth_holdoff` 期间最多尝试一次（日志 `logread | grep redial`）。
  例外——凭据未变时链路刚断开后立即发生的故障（任务卡 S18，BRAS 上
  “卡住”的会话）：引擎按 `redial_stale_holdoff` ×2 的短阶梯退避，直至
  `auth_holdoff`（60、120、240、480 秒），即四次短等待后恢复到原先的等待时间
  （docs/zh-CN/pppoe-engine.md §16）。

### T14. WAN 上使用客户端 MAC——macvlan-spoof（**自 + 实**，任务卡 S10）

* 技术规格（2026 年 10 月 16 日决策，`docs/zh-CN/decisions.md` 第 11 条）：
  对于设置了 `option client_mac_mode '1'` 的会话，PPPoE 会话使用绑定客户端的
  MAC 建立（在运营商端口上创建 macvlan `pvmacN`）——BRAS 将其视为客户端设备；
  每个会话在 WAN 上都有自己的 MAC。
* 实现：`common.sh`（`pb_spoof_plan`、`pb_gen_network`——为 `pvmacN` 生成
  macvlan 类型的 `config device` 节和 pppoe 节，`pb_reload_config`——MAC/设备
  改变时重启）、带 spoof-MAC 的中继过滤器、`docs/zh-CN/pppoe-engine.md` §12。
* **自**：`tests/pppoe-engine-test.sh` T34–T44——配置节生成、所有禁止条件
  （两个绑定、MAC 非 unicast/broadcast/全零/自身/重复）、“等待绑定”、
  更改绑定以及在活动会话上禁用模式时的 ifdown→reload→ifup 顺序、客户端
  离线、混合模式、链路中断、中继过滤器、status/doctor；
  `tests/spoof-netns-test.sh`——真实内核：PPPoE discovery 和 session 帧使用
  客户端 MAC（BRAS 日志和 BRAS 侧的 `tcpdump`），旁边还有使用端口 MAC 的
  普通会话，以及更改绑定 MAC；`tests/relay-wan-netns-test.sh` 步骤 8——
  过滤器允许 spoof 会话的 MAC（没有它，BRAS 响应无法到达），外来流量仍被
  阻断；`tests/dhcp-netns-test.sh` C7——spoof 会话的客户端获得自己会话的
  IP，DHCP 不变；`tests/luci-app-test.sh`/`luci-views`——插件和选项卡
  （WAN-MAC、“等待绑定”、验证失败）；`tests/procd-doctor-test.sh`
  P3б/P3в——“Save & Apply”和 boot 路径会生成 macvlan；
  `build/verify_image.sh`——镜像中有 `macvlan.ko`（`kmod-macvlan`）。
* **实**：为只有一个绑定的会话启用 `client_mac_mode`
  （`docs/zh-CN/flashing.md` §6.1），点击“Save & Apply”；
  `ip -d link show pvmac1`——显示使用客户端 MAC 的 macvlan；
  `ifstatus <会话>`——up，IP 相同；在 BRAS 调试信息/运营商侧，会话显示为
  使用客户端 MAC（或在运营商端口上使用 `tcpdump`：spoof 会话的 PADI/PADR
  使用客户端 MAC，普通会话使用端口 MAC）；客户端通过 DHCP 获得自己的 IP；
  在活动会话上更改绑定 → 会话使用新 MAC 重新建立，客户端无需手动操作即获得
  新 IP；普通会话和 spoof 会话可同时工作。

### T15. 入站连接 WAN→LAN（**自 + 实**，任务卡 S12、S15）

* 2026 年 10 月 17 日决策（`docs/zh-CN/decisions.md` 第 12 条）：`wan→lan`
  转发是可配置项，而非常量。2026 年 10 月 17 日实机验收发现的缺陷：到客户端
  公网 IP 的入站连接（SSH/VNC/ping）被 `wan` 区域策略阻断——只有 `lan→wan`
  转发可用。
* 2026 年 10 月 18 日决策（`docs/zh-CN/decisions.md` 第 14 条，任务卡 S15）：
  配置位于**每个**绑定中（`binding` 节的 `option inbound_mode` +
  `list inbound_port`），因为客户端有多个且策略不同。`all`（无此选项）——
  客户端可从外部通过任何端口和协议访问；`none`——仅允许对出站连接的响应；
  `ports`——仅允许列表中的端口（tcp+udp）。`pb_gen_firewall` 在 `ifup`/
  `ifupdate` 时向 `/etc/config/firewall` 添加规则，其中 `dest_ip` = 此绑定
  客户端的 IP（`inb_<会话>_<N>`），并在 `ifdown` 和删除绑定时移除；
  镜像中没有静态 `wan_lan` 转发——它会绕过 per-binding 策略。见“绑定”
  选项卡（每个绑定）和 `docs/zh-CN/pppoe-engine.md` §13。
* **自**：`tests/pppoe-engine-test.sh` T45——两个客户端采用不同策略
  （A 为 `ports 5900`，B 为 `all`）：规则按 `dest_ip` 限定范围且互不重叠；
  会话 IP 更改、列表缩减、`none`/空列表、删除绑定和 `ifdown`；无效模式和
  端口导致的拒绝仅影响对应绑定（firewall 不变，日志中有原因）；从
  `settings` 迁移；移除 `inbound_N` 规则；`status`/`doctor` 显示策略和实际
  规则。`tests/luci-views/views-test.js` B——绑定表单（默认 `all`、三种模式、
  端口列表可见性、验证、关于过时全局配置的警告），C2——“诊断”中的入站
  部分；`tests/luci-app-test.sh` T3/T4——引擎读取表单保存的策略并拒绝拼写
  错误，表单和引擎的默认值一致，S5——rpcd 返回策略和规则；
  `tests/procd-doctor-test.sh` D1——`doctor` 给出失败原因和生效端口，
  P2——boot 阶段在 firewall 启动前移除 `wan_lan` 和旧的 `inbound_N`；
  `build/validate_overlay.py`——不存在静态 `wan→lan` 转发，存在 `lan→wan`，
  交付内容中没有 `settings.inbound_mode`。
* **实**：建立两个会话和两个采用**不同**策略的客户端
  （`docs/zh-CN/flashing.md` §6.2）：客户端 A 为 `ports 5900`，客户端 B 为
  `all`。从外部（运营商网络中的另一台主机）：到 A 的 `nc -vz … 5900` 成功，
  `… 22` 失败，`ping` 不通；到 B 的 `ping` 和任意端口（`ssh`）均成功。
  检查 `uci show firewall | grep inb_`——每个客户端都有使用其自身 `dest_ip`
  的规则；`doctor` 显示策略和规则；客户端 IP 更改（重新连接）会将规则转移到
  新地址；删除绑定会移除其规则。模式拼写错误（`portz`）——不会按策略添加
  新规则，现有规则不会被覆盖（不再具有有效 IP 的规则会被移除），原因可见于
  `doctor`/`status`；S12 的配置（`settings.inbound_mode`）仍可继续工作，但会
  被标记为过时。

### T16. LAN 端口抖动和 WiFi 热插拔时的生存能力（**自 + 实**，任务卡 S17）

* 技术规格（2026 年 10 月 18 日决策，`docs/zh-CN/decisions.md` 第 16 条）：
  LAN 端口抖动（客户端、交换机、USB 适配器 `eth1` 重新枚举）以及 USB-WiFi
  拔出/插入均属于正常操作，不需要重启，也不会丢失地址分配；LAN 上使用
  外来 MAC 的客户端仍然得不到响应。
* 实现：`files/usr/lib/pppoe-bridge/common.sh`（`pb_lan_reconcile`、
  `pb_dnsmasq_ensure`、`pb_lan_iface_event`）、
  `files/etc/hotplug.d/iface/99-pppoe-bridge`（客户端网桥事件）、
  `files/usr/lib/pppoe-bridge/wifi-ap.sh`（`pb_ap_down`、“phy → 无线设备”
  注册表、hostapd 监控）、`files/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap`
  （`ACTION=remove`）。工作机制见 `docs/zh-CN/pppoe-engine.md` §15、
  `docs/zh-CN/wifi-reset.md` §1.5。
* **自**：`tests/pppoe-engine-test.sh` T51——mock 上的网桥抖动：网关地址和
  静态 ARP 根据会话状态恢复，policy-routing 规则和路由恢复，租约和地址分配
  配置不变，dnsmasq 实例不重启；重复调用不会产生重复项；已停用的会话不会
  恢复（负向对照）；监控会启动已停止的 dnsmasq 实例，不会干扰运行中的实例。
  `tests/lan-flap-netns-test.sh`——真实内核、真实的 dnsmasq 和 udhcpc：
  C1/C2——向绑定 MAC 分配地址，对外来 MAC 不响应；C3——端口抖动（dnsmasq
  不退出，地址/规则/路由和租约在 carrier 丢失后仍保留，恢复后再次发放租约）；C4——**负向对照**：重新创建网桥后客户端得不到任何地址（dnsmasq
  日志中为 `which has no address`）；C5——恢复流程还原地址/ARP/规则和同一
  租约，dnsmasq 未重启。`tests/wifi-reset-test.sh` W9–W12——拔出：执行
  `wifi down`、禁用 AP 配置节、按精确 pid 停止僵尸 hostapd；以不同 `phy`
  名称重新插入——使用同一无线配置节，执行 `wifi up`，无重复项；没有注册表
  的 remove（通过 `option phy` 查找）、未知 phy 的 remove（不关闭任何设备），
  以及 `phy` 名称被复用时迟到的 remove（通过比对 MAC，不关闭新适配器的 AP）。
* **实**：(1) LAN 后方连接两个客户端；拔插客户端线缆和交换机线缆——客户端
  恢复相同地址，无需重启即可对其进行 `ping`/`ssh`；`logread` 中的
  `LAN-сторона восстановлена` 仅在重新创建网桥时出现；(2) 检查
  `ip addr show dev br-lan`、`ip neigh show dev br-lan`、`ip rule show`——
  抖动后网关地址、ARP 和规则均存在；(3) USB-WiFi：插入 → 出现接入点
  `PPPoEBridge<mac>`，拔出 → `ps w | grep hostapd` 为空，再次插入 → 接入点
  启动，`uci show wireless` 中没有重复配置节；(4) LAN 上使用外来 MAC 的
  客户端无法获得租约（dnsmasq 的 `logread`：`ignored`）。

### T12. 供电和散热（**实**）

* 技术规格：设备由提供管理功能的同一个 USB 端口供电
  （`docs/zh-CN/research/landscape.md` 第 1.5 条）。
* **实**：通过 USB 3.x 端口在负载下运行（两个会话 + 流量）且不重启；
  通过 `/sys/class/thermal/thermal_zone0/temp` 监控温度，无意外重启，
  `logread` 中无 `Kernel panic`。

### T13. 电路板调试控制台（**实**）

* 实现/技术规格：CON3 连接器上的 UART2（3.3 V，1500000 波特）——在 USB
  启动前提供访问路径（`docs/zh-CN/research/landscape.md` 第 1.1 条）。
* **实**：连接 3.3 V USB-UART → 可见 u-boot 和内核启动过程，在 USB 设备
  尚未启动时也可使用 shell。

---

## 3. 自动检查（无需硬件）

主机测试套件的计数于 2026 年 10 月 17 日在任务卡 S10（WAN 上使用客户端 MAC）
分支重新采集：列表中新增了 `tests/spoof-netns-test.sh`（真实内核），并在
`tests/pppoe-engine-test.sh`、`relay-test.sh`、`relay-wan-netns-test.sh`、
`dhcp-netns-test.sh`、`luci-app-test.sh` 和 `procd-doctor-test.sh` 中增加了
该模式的检查。任务卡 S12（入站转发 WAN→LAN，2026 年 10 月 17 日）在
`pppoe-engine-test.sh` 中新增 T45 检查，在 `luci-app-test.sh` 中新增 T3/T4
和选项卡检查，在 `procd-doctor-test.sh` 中新增 D1——表中这些计数在 S12
分支重新采集，其余行属于 S10 的运行结果。任务卡 S16（WAN 抖动，
2026 年 10 月 19 日）在 `pppoe-engine-test.sh` 中新增 T47–T50——该行已重新
采集（**572 项检查**），`luci-app-test.sh` 行也在同一分支重新采集
（**180 项检查**：表中此前的 174 是 S15 之前的运行计数）。任务卡 S17
（LAN 抖动和 WiFi 热插拔，2026 年 10 月 19 日）在 `pppoe-engine-test.sh`
中新增 T51（**610 项检查**），在 `wifi-reset-test.sh` 中新增场景 W9–W12
（**155 项检查**），并新增 `tests/lan-flap-netns-test.sh`（**53 项检查**，
真实内核）。S10 的镜像产物尚未重新构建：`build/verify_image.sh` 现在还要求
`macvlan.ko`（`kmod-macvlan`），因此对 S10 之前的镜像会如实地报告失败——
`validate_image.sh`/`verify_image.sh` 的计数将在 S10 交付时重新采集（镜像由
root 构建，交付任务卡负责）。

历史计数（2026 年 10 月 14 日在 S5 分支顶端的运行）如下；它们对应不含 S10
的测试套件，保留用于对比变化趋势。（S1–S6 已合并）。日志位于
`build/out/suites/`、`build/out/validate_image-s5.log`、
`build/out/verify_image-s5.log`。`tests/validate_image.sh` 和
`build/verify_image.sh` 的计数来自 QA 中 K1 修复后的运行（任务卡 S5-ФИКС，
2026 年 10 月 15 日）：验证器不仅检查 `files/`，还检查由软件包提供的必需
文件。中继测试套件的计数（包括 `relay-wan-netns-test.sh` 行）于
2026 年 10 月 16 日在任务卡 S9 分支重新采集；镜像验证器的计数来自任务卡 S7
镜像上的运行，并将在 S9 交付时重新采集（S7 镜像中的 `relay` 节仍处于启用
状态，而 S9 之后验证器预期其为禁用）。此前，计数已于 2026 年 10 月 16 日在
任务卡 S7（本地化）镜像上重新采集：必需软件包文件新增了翻译 `.lmo`
（`pppoe-bridge.ru.lmo`、`pppoe-bridge.zh-cn.lmo`、`base.ru.lmo`、
`base.zh-cn.lmo`）和翻译软件包的 `etc/uci-defaults`；负向对照还检查缺少
`pppoe-bridge.ru.lmo` 的变异镜像。

| 检查 | 覆盖内容 | 结果 |
|---|---|---|
| `tests/validate_image.sh` | 镜像：squashfs+overlay 布局、20 个 overlay 文件（内容 + 权限）、38 个必需软件包文件（ppp/中继/LuCI/WiFi/mgmt/翻译 `.lmo`）+ 不存在 `/etc/config/wireless` 骨架、9 个 `/etc/config` 文件（UCI 语法 + 语义检查）、60 个 shell 脚本（`busybox ash -n`）、`/etc` 权限、manifest、DTB、overlay 工具 | 180 项检查，0 项失败 |
| `tests/validate_image-negative.sh` | 同一验证器的负向对照：缺少 `etc/config/pppoe`、缺少 `lib/netifd/proto/ppp.sh`、缺少 rpcd 插件、缺少 `usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo` 的变异镜像 → 恰好在对应检查上失败 | 17 项检查，0 项失败（4/4 个变异镜像） |
| `tests/i18n-image-check.sh` | 镜像中的 S7 本地化：rootfs 中插件和基础 LuCI 的 `.lmo`、通过 `uci-defaults` 注册语言、LuCI 代码（`luci.core`）使用镜像自身的目录将选项卡字符串翻译为 ru 和 zh-cn + “没有目录的语言保持英语”对照 | 13 项检查，0 项失败（ru 15/15 个字符串，zh-cn 15/15） |
| `build/verify_image.sh` | 镜像结构和元数据（`fwtool`）、DTB、overlay 与 `files/` 的对比、模块（包括内置于内核的模块）、rc.d 符号链接、rootfs 中翻译的 `.lmo` 和 `uci-defaults`、manifest | 121 项检查，0 项失败 |
| `tests/pppoe-engine-test.sh` | S2 引擎：会话、MAC 绑定、`net30`/`net24`/`strict32` 地址分配（S13：/30 块、相邻网关、回退到 net24、/30 内冲突、活动会话上更改模式、混合模式）、redial 策略和 WAN 抖动（S16：按会话编号错开重拨、所有会话断开/恢复、重拨后 IP 更改）、WAN 上的客户端 MAC（S10）、入站转发 WAN→LAN（S12：`all`/`none`/`ports` 模式）、LAN 生存能力（S17：根据会话状态恢复地址/ARP/policy-routing、dnsmasq 监控） | 610 项检查，0 项失败 |
| `tests/dhcp-netns-test.sh` | 引擎 + netns 中真实的 dnsmasq 和 udhcpc（需要 root；dnsmasq 2.93——镜像版本，由 `dl/dnsmasq-2.93.tar.xz` 构建） | 71 项检查，0 项失败（C7：spoof 会话的客户端获得自己会话的 IP；C8/S13：net30 中的客户端获得 /30 掩码和相邻网关，并能 ping 通网关） |
| `tests/luci-app-test.sh` | S3 插件：选项卡、rpcd 状态和诊断（包括 `client_mac_mode`/`spoof` 和 `addr`——net30 回退/地址冲突，S13）、S11 的“PPPoE 透传”选项卡（`relay.enabled`/`list mac` 和 `status.relay`）及其 S12 的“入站连接”部分（`inbound_mode`/`inbound_port`）、引擎读取表单保存的配置；S7 本地化（T9） | 180 项检查，0 项失败（选项卡：277/0） |
| `tests/procd-doctor-test.sh` | 任务卡 S8+S10+S12：模拟 procd 环境（服务和 `config.change` 触发器、执行触发器命令、没有 `service_triggers` 的变体）、boot 阶段在 firewall 启动前生成入站规则（S12）、`stop`/`apply`/`status` 命令、`doctor` 场景（包括入站 WAN→LAN 配置失败原因）、故障原因解析与 rpcd 插件一致、默认 `proxy_arp=0` | 119 项检查，0 项失败 |
| `tests/wifi-reset-test.sh` | WiFi-AP S4/S17 和闪存盘重置（模拟运行 `ieee80211`/`block` uevent）：新增适配器拔出（关闭无线设备、禁用 AP 配置节、按精确 pid 处理僵尸 hostapd）和以不同 `phy` 名称重新插入 | 155 项检查，0 项失败 |
| `tests/lan-flap-netns-test.sh` | 真实内核上的 LAN 生存能力（S17）：netns 中真实的 dnsmasq + udhcpc，设备 netns 中的网桥。C1/C2——向绑定 MAC 分配地址，对外来 MAC 不响应；C3——端口抖动（dnsmasq 不退出，地址/规则/路由和租约在 carrier 丢失后仍保留）；C4——负向对照（重新创建网桥后无法分配地址，`which has no address`）；C5——恢复流程还原地址/ARP/规则和同一租约，且不重启 dnsmasq（需要 root；没有 dnsmasq/root 时为 SKIP） | 53 项检查，0 项失败 |
| `tests/relay-test.sh` | mock 上的 S6/S9 中继：`relay` 节生成、ACL、WAN 单向过滤器、应用顺序、fail-closed、默认“禁用”、带 spoof-MAC 的组合（S10） | 147 项检查，0 项失败 |
| `tests/relay-netns-test.sh` | 真实内核上的中继：netns、nftables bridge 族 ACL（需要 root） | 20 项检查，0 项失败 |
| `tests/relay-wan-netns-test.sh` | 真实内核上的 S9 单向性 + spoof-MAC（S10）：中继套接字对外来 PPPoE 不可见（含负向对照）、BRAS 对 spoof 客户端 MAC 的响应、使用真实守护进程的“WAN 网段上的外来客户端”场景（需要 root；没有守护进程二进制文件时跳过该场景） | 使用真实守护进程时 45 项检查，0 项失败；没有 `PB_RELAY_BIN` 时 33 项检查，0 项失败，1 项 SKIP |
| `tests/spoof-netns-test.sh` | 真实内核上 WAN 使用客户端 MAC（S10）：根据生成的配置节创建 macvlan，PPPoE 帧（PADI/PADR/session）使用客户端 MAC——BRAS 日志和 BRAS 侧的 `tcpdump`；旁边有使用端口 MAC 的普通会话；更改绑定 MAC（需要 root） | 30 项检查，0 项失败 |
| `sha256sum -c build/out/sha256sums.txt` | 完整产物 | 两份副本——OK |

---

## 4. 自动检查未覆盖的内容

以下清单明确说明为何需要实机验收：

1. **真实 USB 链路**——设备在 PC 上的枚举、特定操作系统的 RNDIS/ECM/NCM
   驱动、负载下的稳定性、端口供电预算。
2. **真实运营商**——通过 PPPoE 实际分配 IP、LCP 中断时的行为、线路速度和
   质量、实际运行中不存在 NAT（T2）。
3. **LAN 上的真实 DHCP 客户端**（macOS/Windows/Android/网络设备）——
   哪种地址分配模式（`net30`/`net24`/`strict32`）适合它；主要客户端是
   macOS，因此默认为 `net30`（2026 年 10 月 17 日决策，第 13 条）。
4. **真实负载下的中继**——设备会话运行期间，LAN 端口后的 PPPoE 客户端，
   大数据包不丢失。
5. **WiFi**——真实适配器：接入点启动、覆盖范围、信道、使用两个适配器时的
   行为、管理地址池中的真实客户端。
6. **使用闪存盘重置**——真实介质及其文件系统。
7. **固件/引导加载程序**——从这张 SD 卡启动（u-boot、特定电路板修订版的
   DTB）、断电后的行为。
8. **散热和长时间运行**——在负载下运行一天，无意外重启。
9. **电路板修订版审查**——V1.0（MicroUSB）和 V1.1（USB-C）：验收时记录
   修订版，因为 USB 设备和供电都使用该端口。
10. **真实 procd 和“Save & Apply”按钮**（任务卡 S8）——主机上只检查了
    procd 环境模拟（`tests/procd-doctor-test.sh`）：`config.change` 触发器
    是否确实由 `reload_config` 触发，以及 `ubus call service set` 是否接受
    没有实例的服务，只能在设备上确认（T4，“实（任务卡 S8）”项）。

---

## 5. 实机验收步骤

1. **准备**——`sha256sum -c build/out/sha256sums.txt`，将镜像写入存储卡，
   插入 R2S，使用 MicroUSB/USB-C 线缆连接 PC（`docs/zh-CN/flashing.md` §1–3）。
2. **首次启动**和 PC 地址：USB 适配器上的 `10.67.0.2`（T3）。
3. **密码和登录**：`passwd`，打开 `http://10.67.0.1/`，查看 LuCI 选项卡
   （T4、T5）。
4. **端口**：确定每个接口对应哪个插口（将跳线插入插口 → 在设备上执行
   `ip -br link`：如果 `eth0` 启动，则它是运营商端口，`eth1` 是客户端端口；
   驱动对应关系：`ethtool -i eth0|eth1`）。
5. **PPPoE 会话**：填写 2 个会话，启动并记录其 IP（T1）。
6. **LAN 上的客户端**：连接客户端，记录 DHCP 地址，与会话 IP 对比，检查
   无 NAT 且可连接外部（T2、T10）。
7. **中继**：从 LAN 后方的客户端建立 PPPoE 会话，与设备会话并行（T9）。
8. **管理隔离**：从 PC 无法访问外部；从 LAN 无法访问 10.67.0.1（T10）。
9. **USB 模拟**：将 `usb_mode` 切换为 `ecm` 和 `ncm`，检查适配器和控制台
   （T3）。
10. **WiFi**：插入适配器，用手机连接，打开 LuCI（T6）。
11. **WAN 上的客户端 MAC（T14，任务卡 S10）**：为只有一个绑定的会话启用
    `client_mac_mode`，点击“Save & Apply”；检查 `ip -d link show pvmac1`
    （客户端 MAC）、`ifstatus`（会话 up）、端口上的 `tcpdump -i eth0 -e`
    （spoof 会话的 PADI 使用客户端 MAC，普通会话使用端口 MAC）以及向客户端
    分配 IP；将绑定更改为另一个 MAC → 会话重新建立，客户端获得新 IP；
    启用中继（S9），确认 spoof 会话和 WAN 网段上的外来客户端可同时工作。
12. **重置**：含 `FACTORY_RESET` 的闪存盘 → 设备恢复出厂设置（T8），然后
    重新配置（或恢复保存的配置）。
13. **日志和温度**：`logread | tail -100`，温度，在流量负载下运行一小时。

## 6. 验收记录表

记录：日期、电路板修订版（V1.0/V1.1）、PC 端口类型（USB 2.0/3.x）、
USB-WiFi 适配器型号、客户端 PC 的型号/操作系统、镜像版本（`sha256` +
`r33051-f5dae5ece4`）、T1–T13 各项结果（成功/失败 + 观察结果），并单独
记录与预期的偏差。无法检查的条目标记为“未检查”，不得标记为成功。
