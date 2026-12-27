# R2S PPPoE Bridge 技术环境调研

[English](../../research/landscape.md) | [Русский](../../ru/research/landscape.md) | **简体中文**

日期：13.10.2026。
结论状态：**[已确认]**——有来源/产物佐证；
**[假设]**——逻辑推论，需要实机验证；
**[未验证]**——未找到直接证据。

截至调研日期的关键项目约束：平台根据本调研结论选择；PPPoE 会话最多
2–4 个；LAN——带 MAC 绑定的交换机；mgmt 网段 10.67.0.0/24 仅用于管理
（Web+SSH），设备 = .1，PC = .2。

## TL;DR

| # | 问题 | 结论 |
|---|--------|---------|
| 1 | 标准 R2S 上的 USB-Ethernet gadget | **可实现。**MicroUSB（V1.0）/ USB-C（V1.1）连接到 RK3328 的 OTG 控制器（DWC2）。需要 DTS 中的 1 行（`dr_mode`）+ 通过 configfs 构建 composite gadget。无需更换电路板。 |
| 2 | R2S 上的 OpenWRT | 标准 target rockchip/armv8，版本 25.12.5，所需软件包均在仓库中。Squashfs+overlay 可满足“只读镜像，仅写入配置”。 |
| 3 | 无 NAT 的 PPPoE→IP/DHCP | 可通过标准手段实现（已有可工作的参考实现 arcboxlabs/pppoe-half-bridge）。建议：清除 ppp 上的 IP + 按 source IP 进行 policy-routing + dnsmasq 按 MAC 设置 static-lease。 |
| 4 | LuCI 插件 | Client-side JS views + ubus/rpcd（ucode 插件）+ 基于 UCI 的 form.Map。官方骨架为 luci-app-example。 |
| 5 | 通过 U 盘恢复出厂设置 | /etc/hotplug.d/block/ + 启动时 init.d 扫描 → firstboot -y && reboot。已有标准先例。 |
| 6 | mgmt 网段中的 USB-WiFi AP | 仓库中有驱动程序/固件/wpad（squashfs 中约 1.2 MB）；自动启动参照 /etc/hotplug.d/ieee80211/10-wifi-detect；与 gadget 接口共用 br-mgmt。 |

---

## 1. NanoPi R2S 上的 USB-Ethernet gadget——硬件可行性

### 1.1. 硬件布线 [已由原理图确认]

根据 FriendlyELEC `SCH_NanoPi_R2S_V1.0-1912.pdf` 原理图第 10 页
（“MicroUSB: PWR and Slave”），MicroUSB 连接器：

```
pin1 VBUS ──→ 电路板供电（VDD_5Vin）
pin2 D−   ──→ OTG20_DM  （RK3328，第 6 页）
pin3 D+   ──→ OTG20_DP  （RK3328，第 6 页）
pin4 ID   ──→ 经 R57（100R）→ OTG20_ID（RK3328，第 6 页）
pin5 GND
```

电路板上**没有 USB-UART 桥**：调试 UART2 连接到独立的 3-pin 连接器
CON3（DBG_UART，1500000 baud——见 wiki 的“Configure parameters for
serial port”一节）。因此，wiki 规格中的“USB Slave”= SoC OTG 控制器的
USB device 模式，而不是硬件串行控制台。

V1.1-2009 原理图（`NanoPi-R2S-V1.1-2009-Schematic.pdf`，第 10 页）：
同一页，连接器更换为 **USB-C 16-pin（USB-C1）**，OTG20_DP/DM/ID 电路相同，
CC 经 R1034/R1035（5.1K）连接。

来源：
- https://wiki.friendlyelec.com/wiki/images/5/59/SCH_NanoPi_R2S_V1.0-1912.pdf
- https://wiki.friendlyelec.com/wiki/images/0/0f/NanoPi-R2S-V1.1-2009-Schematic.pdf
- https://wiki.friendlyelec.com/wiki/index.php/NanoPi_R2S（“MicroUSB:
  power input and USB Slave”，“Debug Serial Port: 3.3V TTL, 3-pin”）

### 1.2. 控制器和 dr_mode [已由 DTS 确认]

RK3328 具有 USB2.0 OTG 控制器 DWC2 @ 0xff580000。Mainline
`arch/arm64/boot/dts/rockchip/rk3328.dtsi`：

```
usb20_otg: usb@ff580000 {
    compatible = "rockchip,rk3328-usb", "rockchip,rk3066-usb", "snps,dwc2";
    dr_mode = "otg";                       # SoC 默认——dual-role
    g-tx-fifo-size = <256 128 128 64 32 16>;   # device 模式下 6 个 IN 端点
    phys = <&u2phy_otg>;
};
```

但板级 `rk3328-nanopi-r2.dtsi`（mainline，在 FriendlyELEC
kernel-rockchip 内核中相同）将其覆盖为：

```
&usb20_otg { status = "okay"; dr_mode = "host"; };
```

OpenWRT（openwrt-25.12 分支，rockchip 补丁）不更改 dr_mode → 在标准镜像中，
端口以 host 模式工作，UDC（/sys/class/udc）不会出现。

**所需改动：**DTS 补丁 `dr_mode = "peripheral"`（足够）或 `"otg"`。
应用方式：
- 从源码/SDK 构建并补丁 `rk3328-nanopi-r2.dtsi`——干净的路径；
- 如果仅使用 ImageBuilder 构建镜像：修改 DTB。在 rockchip 镜像中，DTB
  位于 FIT 内（boot 分区上的 `kernel.img`，按 `kernel-bin | lzma | fit lzma <dtb>` 构建——见 `target/linux/rockchip/image/Makefile`）。FIT 用
  `dumpimage` 解包，DTB 用 `dtc` 修改（一个属性），FIT 用 `mkimage` 重新构建。
  可在构建流水线中实现。

### 1.3. OpenWRT 软件包 [已由 25.12.5 仓库索引确认]

`targets/rockchip/armv8/kmods/6.12.94-1-…/` 中包含：
kmod-usb-gadget、kmod-usb-gadget-eth、kmod-usb-gadget-serial、
kmod-usb-gadget-ncm、kmod-usb-gadget-cdc-composite、
kmod-usb-gadget-mass-storage、kmod-usb-gadget-hid、kmod-usb-dwc2、
kmod-usb-roles。大小：dwc2 84.5 KB，gadget-eth 24.1 KB，
gadget-serial 15.7 KB，gadget-ncm 10.5 KB，cdc-composite 3.0 KB。

PHY 驱动程序 `CONFIG_PHY_ROCKCHIP_INNO_USB2=y` 内置于 target 内核
（target/linux/rockchip/armv8/config-6.12）。target 声明 FEATURES
`usb usbgadget`（target/linux/rockchip/Makefile）。

### 1.4. Composite gadget serial + Ethernet [已由先例确认]

机制为标准 libcomposite/configfs。可工作的框架先例：
friendlyarm/buildroot_device_rockchip 中的 `usbdevice` 脚本（665 行；
功能包括 adb/mtp/ums/uvc/**acm**/**rndis**/ntb；支持
`USB_FUNCS="rndis acm"` 这类组合），FriendlyELEC 在 RK3328 电路板上使用；
R2S wiki 包含“Using ADB on Linux Systems”一节（ADB 通过同一 slave 端口
工作——此硬件上的 device 模式属于标准用法）。

端点预算：6 个 TX-FIFO（见上方 dtsi）。ACM = 2 个 IN-EP
（interrupt+bulk），RNDIS/ECM = 2 个 IN-EP → 4 ≤ 6，数量足够。

“至少两种模拟类别（RNDIS + CDC-ECM/NCM），由配置选择”的要求可通过
init 脚本根据 UCI 选项重建 configfs-gadget 实现：functions = rndis.usb0 |
ecm.usb0 | ncm.usb0（+ 用于调试控制台的 acm.GS0）。为兼容 Windows，
RNDIS 必须是配置中的第一个接口（os_desc）。此外，OpenWRT 25.12 中的 procd
支持在 ttyGS* 上自动启动控制台（/etc/hotplug.json 中的规则）——串行功能
可立即提供 shell 访问。

未找到“R2S 上的 g_ether”的直接公开报告**[未经实机验证]**——但整个链条
（布线 → dwc2 → 驱动程序 → 软件）均有文档确认；设备上的首次验证属于首个
镜像验收的一部分。

### 1.5. 通过同一端口供电 [已由测量确认]

MicroUSB/USB-C 是 R2S 唯一的标准电源输入。连接到 PC 时，电路板由主机的
VBUS 供电。R2S 测量值：
- idle 0.3 A @5V（1.5 W），双向 iperf UDP 1G——0.58 A（2.9 W）
  ——stupid-projects.com/posts/benchmarking-the-nanopi-r4s（2020 年 12 月）；
- stress 下峰值 4.2 W——chandlerswift.com/2023/01/04/new-year-new-router.html。

PC 端口供电预算：USB2 = 2.5 W（非常勉强，负载下不足），
**USB3 = 4.5 W（足够）**。产品文档建议：连接到 PC 的 USB3 端口，或通过
带供电的 hub/Y 型线缆连接；FriendlyELEC 标准要求 5V/2A 适配器。

### 1.6. 第 1 点结论

**该要求在标准 R2S 上可实现，无需更换电路板。**相对标准 OpenWRT 镜像的
改动：1 行 DTS（dr_mode）+ kmod-usb-dwc2/gadget-* 软件包 + 构建
composite-gadget 的 init 脚本。

### 1.7. 备选方案（如果硬件结论未能在实践中得到确认）

| 电路板 | SoC | 2×GbE | OTG device | OpenWRT 配置（25.12.5） | 备注 |
|-------|-----|-------|-----------|---------------------------|------------|
| NanoPi R2C | RK3328 | 内置 + RTL8153 | 是——相同的“MicroUSB: power+USB Slave”[已由 wiki 确认] | friendlyarm_nanopi-r2c | R2S 的完全类似产品 |
| NanoPi R2S Plus | RK3328 | 内置 + RTL8153 | 是——USB-C“power + USB update in maskrom”，+ADB；独立 USB-C debug-UART [wiki] | 仅 master（25.12.5 中没有） | +32GB eMMC；maskrom = BootROM device 模式——OTG 的硬件证据 |
| NanoPi R4S(E) | RK3399 | 2× 内置 | USB-C 供电/OTG（maskrom）[wiki] | friendlyarm_nanopi-r4s(-enterprise) | 更强、更贵，但没有必要 |
| Orange Pi R1 Plus (LTS) | RK3328 | 内置 + RTL8153 | USB-C OTG（声明支持用于 ADB 的 OTG） | xunlong_orangepi-r1-plus(-lts) | R2S 的类似产品 |
| Radxa E20C | RK3528 | 2×GbE | USB-C：“Install OS on eMMC via USB”（maskrom）[docs.radxa.com/e/e20c] | radxa_e20c | 在俄罗斯的可购买性——需核实 |
| Radxa E52C | RK3582 | 2×2.5GbE | USB-C（maskrom）[docs.radxa.com/e/e52c] | radxa_e52c | CPU 性能过剩 |
| Banana Pi R2/R3 | MT7623/MT7986 | 4-5 个端口 | 连接器和 OTG——需根据原理图确认 [未验证] | mediatek target | 不同 target，不同价格档位 |

价格（大致，13.10.2026 未核实）：R2S/R2C ~$25–33，
R2S Plus ~$30–35，OPi R1 Plus LTS ~$20–26，E20C ~$25–35，R4S ~$50–70。

---

## 2. R2S 上的 OpenWRT [已确认]

- Target：rockchip/armv8，FEATURES 包括 `usb usbgadget squashfs ext4`。
- 当前版本：**25.12.5**（内核 6.12.94）。R2S 镜像：
  `openwrt-25.12.5-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz`
  （+ ext4 变体）。
- ImageBuilder：
  `https://downloads.openwrt.org/releases/25.12.5/targets/rockchip/armv8/openwrt-imagebuilder-25.12.5-rockchip-armv8.Linux-x86_64.tar.zst`，
  配置 `friendlyarm_nanopi-r2s`（在版本的 profiles.json 中，共 47 个配置；
  `friendlyarm_nanopi-r2s-plus` 仅存在于 master）。
- 软件包（25.12.5 aarch64_generic feed 的 index.json）：base——ppp、
  ppp-mod-pppoe（13 KB）、dnsmasq/dnsmasq-full、ip-full、rpcd、uhttpd、
  block-mount（fstools）、wpad-mini（455 KB）/hostapd-mini（284 KB）；
  luci——luci、luci-base、luci-mod-admin-full 等。
- Squashfs+overlay：rootfs RO（squashfs）；overlay（rootfs_data，首次启动时
  由 fstools 格式化；target 的 DEFAULT_PACKAGES 中有 mkf2fs+e2fsprogs）；
  pivot-overlay 到 /；/tmp——tmpfs（syslog 环形缓冲区写入此处，
  /tmp/dhcp.leases 也在这里）。实际写入 overlay 的内容包括：/etc/config/*
  （UCI）、dropbear 密钥、我们自行放置的内容。“镜像只读，仅写入配置”的
  要求 = OpenWRT 标准模型。
- 25.12 的软件包管理器为 **apk**（不是 opkg）：索引为 packages.adb。

---

## 3. 透明 PPPoE→IP/DHCP 转换器

### 3.0. 同一 WAN 端口上的多个 PPPoE 会话 [已确认]

PPPoE 是会话协议（RFC 2516）：同一 Ethernet 接口上的多个会话通过
Session-ID/Host-Uniq 区分。在 OpenWRT 中，使用 N 个 `config interface`
配置节，设置 `option proto pppoe`、`option device eth0`（同一物理端口），
各自有独立的登录名/密码；netifd 为每个配置节启动单独的 pppd → 设备
`pppoe-<名称>`。不需要 mwan3（没有负载均衡/故障转移；按 source IP 路由）。
风险：运营商 BRAS 可能限制每条线路/MAC 的并发会话数——验收时向运营商
确认**[假设性风险]**。

### 3.1. 参考实现（可行性证明）

**github.com/arcboxlabs/pppoe-half-bridge**（AGPL-3.0，★25）+ 文章
arcbox.dev/blog/unifi-pppoe-half-bridge-acceleration：标准 OpenWrt 上的
“PPPoE Offload Device”——拨号 1–3 个会话，通过 DHCP 将公网 IP 分配给
下游路由器，无 NAT。实际部署：BPI-R4 Pro 上 PPPoE 吞吐量 >5 Gbit/s。
其机制（start-half-bridge.sh，300 行，已完整阅读）：

1. pppoe 接口上的 hotplug iface/ifup → 每个会话的脚本；
2. **`ip addr flush dev pppoe-N`**——从 ppp 接口移除公网 IP → 避免与
   local 交付竞争（“我的 IP = 客户端 IP”的根本问题）；
3. 设备在下游端口占用 `<pubIP /24>.1`（例如 120.36.5.67 → 端口 =
   120.36.5.1/24），DHCP pool start=<offset IP>、limit=1 → 客户端恰好获得
   带 /24 的公网 IP 和 gw=x.x.x.1；
4. policy-routing：`ip rule from <subnet>/24 table 100+N`；
   `ip route replace default dev pppoe-N table 100+N`；
5. 防火墙：wan 区域 masq=0（无 NAT）；
6. 下游 IP 的静态 ARP（某些路由器不响应 unicast ARP probes → 周期性断连）；
7. IP 变化时——bounce 下游链路以强制 DHCP-renew；
8. LCP echo interval=1 以快速重新拨号；DHCP 租约 60 秒。

许可证为 AGPL——借鉴其机制，自行编写代码。

### 3.2. 已分析的方案

**A. arcbox 式 half-bridge（清除 ppp IP + policy routing + DHCP /24）。**
优点：已在生产环境验证，使用标准软件包（ppp、dnsmasq、ip-full），无需处理
local 路由表，对容错能力差的客户端友好（掩码 /24，gw 在子网内）。缺点：
设备在每个运营商子网中占用 x.x.x.1（虚构地址——无害）；客户端将整个 /24
视为 on-link → 对 /24 中邻居的 ARP“落空”（如有需要，可通过 LAN 上的
proxy_arp 抑制——见 3.3）。

**B. /32 + 子网外网关。**客户端：X/32，gw = 设备私有 IP
（192.168.9.1），通过 on-link host route 访问。优点：不占用运营商地址，
所有客户端共用一个 router-option。缺点：部分客户端对子网外 gw 支持不佳
（Windows 10/11 和 Linux dhclient 可以处理——DrayTek“PPPoE pass-through”
的实践经验证实了这一点；嵌入式客户端尚不确定）**[假设，需在 QA 中验证]**。

**C. 现有软件包/项目。**
- rp-pppoe（仓库中有 rp-pppoe-common/server）和 pppoe-relay——模型为
  “客户端自行通过我们拨号 PPPoE”；不符合技术规格（客户端使用 DHCP）。
  不适用。
- “IP unnumbered”——接口层面的 B 类方案；在 OpenWRT 中没有现成实现；
  对 N 个会话，扩展性不比 A/B 更简洁。
- odhcpd——IPv4-DHCP 能力弱于 dnsmasq（按 MAC 静态绑定在 dnsmasq 中更方便）；
  保留 dnsmasq。

### 3.3. 推荐架构（符合我们的技术规格：一个 LAN 端口 → 交换机，MAC 绑定，2–4 个会话）

```
                 WAN eth0（一个端口，按需使用 VLAN）
                  ├─ pppoe-wan1（登录名1）─┐
                  ├─ pppoe-wan2（登录名2）─┤  netifd：N 个 proto pppoe 配置节
                  └─ …                    │
LAN eth1 → br-pppoeclients                │
   客户端 MAC_A ──DHCP──► X1（会话1的 IP） │ gw = x1.1/24
   客户端 MAC_B ──DHCP──► X2（会话2的 IP） │ gw = x2.1/24
```

1. **会话/绑定配置**——UCI `/etc/config/pppoe-bridge`：
   `config session`（name/user/password/…）+ `config binding`
   （mac → session）。通过 vim/LuCI 编辑（第 4 点）。
2. **ip-up 钩子**（hotplug.d/iface，与 arcbox 相同）：在会话 ifup 事件时：
   - `ip addr flush dev pppoe-wanN`；
   - 计算 gw_i = <IP/24>.1；`ip addr replace gw_i/24 dev br-X`
     （LAN 网桥上的辅助地址，每个不同的运营商 /24 一个）；
   - `ip rule add from <IP>/32 table 100+N` + `ip route replace default
     dev pppoe-wanN table 100+N`（精确的 /32 规则——不受两个会话的 /24
     重合影响）；
   - 将 dnsmasq 片段写入 /tmp/dnsmasq.d/（OpenWRT 默认 conf-dir）：
     `dhcp-host=<mac>,<IP>` + `dhcp-option=tag:…,3,<gw_i>`（+ usepeerdns 时
     来自 /tmp/ppp/resolv.conf.pppoe-wanN 的 option 6 DNS）→ 向 dnsmasq
     发送 SIGHUP（无需重启即可重新读取 hostsdir/conf）；
   - 静态 ARP：`ip neigh replace <IP> lladdr <mac> dev br-X nud permanent`；
   - nft：在进出 pppoe-wanN 的 forward 上设置 tcpmss clamp-to-pmtu
     （MTU 1492）+ 向客户端提供 DHCP option 26=1492。
3. **LAN 上的 dnsmasq**：`dhcp-ignore=#known`（不响应未知 MAC），按
   dhcp-host 使用 static 模式。LAN 入站防火墙区域仅允许客户端 DHCP/ARP；
   其余全部 forward。
4. **入站流量**：从 ppp 到达 X 的流量——清除 ppp 地址后不再是 local →
   connected 路由 x.x.x.0/24 dev br-X → ARP（静态）→ 客户端。
   **双向均无 NAT。**masq=0。
5. **rp_filter**：LAN 上使用 loose（2）模式，因为响应在接口间不对称
   **[假设——需在 QA 中验证]**。
6. **LAN 上的 proxy_arp**（可选）：响应运营商 /24 中除已分配给客户端之外
   任意地址的 ARP → “子网邻居”通过隧道通信，模拟完全透明。不对 X 进行代理
   （connected 路由通过同一接口——内核不会响应）**[假设，属于典型内核行为]**。

容错：会话断开 → ip-down 钩子清理规则/dnsmasq 片段/ARP；重新拨号后 IP
发生变化 → 更新 + 短租约（60 秒）可在不 bounce 链路的情况下更新客户端
（bounce 为可选项）。

**风险：**BRAS 对每条线路 N 个会话的限制；重新连接时 IP 变化（客户端通过
DHCP-renew 更新，不可用窗口 ≈ 租约的一半）；具有相同 IP 的重复会话
（运营商不会这样做）；MTU——通过 clamp+option 26 解决；安全性：LAN 客户端
以公网 IP 对外可见（这正是技术规格的要求），无法从 WAN/LAN 客户端访问 mgmt
（防火墙区域）。

---

## 4. LuCI 插件 [已由 luci 25.12 源码树确认]

当前方法是 **client-side JS views**（ES5 view.extend）+ **基于 rpcd 的
ubus**；不需要 Lua 控制器。最小骨架（根据官方 `luci-app-example`，
openwrt/luci 中的 applications/luci-app-example，openwrt-25.12 分支）：

```
luci-app-pppoe-bridge/
├── Makefile                      # LUCI_TITLE/LUCI_DEPENDS=+luci-base, include luci.mk
├── htdocs/ru/luci-static/resources/view/pppoe-bridge/
│   ├── sessions.js               # form.Map('pppoe-bridge'): TypedSection session/binding
│   └── status.js                 # rpc.declare({object:'pppoe-bridge', method:'status'})
├── root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json     # admin/... 菜单项
├── root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json      # read/write uci: pppoe-bridge；ubus 对象
├── root/usr/share/rpcd/ucode/pppoe-bridge.uc                 # status()：会话/IP/运行时间（ucode）
└── root/etc/uci-defaults/80_pppoe-bridge                     # 默认 /etc/config/pppoe-bridge
```

- 编辑列表（会话 + MAC 绑定）——基于 UCI 的 form.Map
  （GridSection/TypedSection），模式与 luci-app-example/form.js 相同。
- 状态——**ucode** 的 rpcd 插件（/usr/share/rpcd/ucode/*.uc），由 JS 通过
  rpc.declare 调用；示例为 example.uc。会话状态从 ubus network.interface /
  ifstatus 读取。
- 复杂度相近的实际示例：luci-app-rp-pppoe-server（简单 form 视图）、
  luci-app-watchcat、luci-app-sqm（form+status）。
- 软件包构建：在 ImageBuilder/SDK 中使用自己的 feed（项目中的 packages），
  PKGARCH=all（JS+JSON，无需编译）。

---

## 5. 通过 U 盘恢复出厂设置 [已由机制确认]

- block-mount（fstools）安装 /etc/hotplug.d/block/10-mount——hotplug.d/block
  目录处于活动状态；块设备的 ACTION=add 事件在插入时和启动时都会到来
  （procd coldplug 会为已经插入的设备重放 uevents）。
- 重置：`firstboot -y && reboot`（firstboot → factoryreset/jffs2reset——
  擦除 overlay，恢复到 squashfs 默认状态）。
- 设计：`/etc/hotplug.d/block/99-factory-reset`——在分区 add 时：blkid →
  如果是 USB（根据 /sys/block/*/device → usb）→ mount ro → 在根目录查找
  `FACTORY_RESET` → firstboot -y && reboot。另外增加一个防护性 init.d
  （START≈99），执行相同扫描，以应对 coldplug 与 USB 枚举之间的竞争
  **[关于竞争的假设——采取防护]**。
- 所需软件包：kmod-usb2、kmod-usb-storage、kmod-fs-vfat——target 仓库中
  均有（已检查 25.12.5）。
- 先例：OpenWRT 标准 failsafe/firstboot；供应商从 USB 恢复的实践
  （Turris Omnia medkit——uboot 层；我们位于 userland 层，更简单且足够）。

## 6. mgmt 网段中的 USB-WiFi AP [第 6 点来自 13.10.2026 的要求]

- **(a) 驱动程序/固件**（均在 rockchip/armv8 25.12.5 的 kmods 仓库中，
  通过 mac80211 支持 AP 模式）：kmod-mt7601u 30.6KB（+fw 26.3KB）、
  kmod-rtl8xxxu 74.6KB（+rtl8188eu-fw 10.7KB/rtl8192eu-fw 21KB）、
  kmod-ath9k-htc 37.4KB（+ath9k-common 122KB，+fw 61.1KB）、
  kmod-rt2800-usb（RT5370）、kmod-mt76x0u/mt76x2u/mt7921u、
  kmod-rtl8812au-ct 532KB。基础：kmod-cfg80211 189.6KB +
  kmod-mac80211 368.9KB。总计 squashfs 增加约 1.1–1.3MB。
- **(b) hostapd**：wpad-mini 455KB（镜像默认——wpad-basic-mbedtls
  553KB）——对于开放 AP，wpad-mini/hostapd-mini（284KB）足够。
- **(c) 自动启动**：标准 /etc/hotplug.d/ieee80211/10-wifi-detect
  （wifi-scripts 软件包）：在 phy 的 ACTION=add 时 → `wifi config` +
  `ubus call network.wireless retry`。我们的变体：自己的 hotplug 脚本
  20-pppoebridge-ap：从 /sys/class/ieee80211/*/macaddress 读取 phy MAC，
  写入 UCI wifi-device/wifi-iface（ssid "PPPoEBridge<mac6hex>"、
  mode ap、network mgmt、encryption none）→ wifi reconf。移除适配器——
  按 path 组织的配置节在拔出后仍保留（USB 端口的 phy path 稳定）。
- **(d) 统一 mgmt 网段**：`config device` br-mgmt（ports: usb0）、
  `config interface mgmt` proto static 10.67.0.1/24；wifi-iface →
  network mgmt → 两个入口加入同一网桥，br-mgmt 上使用一个 dnsmasq-scope：
  池 10.67.0.2–10.67.0.199（第一个客户端 = .2——满足“PC=.2”要求），
  选项 3/6 → 10.67.0.1。防火墙：mgmt 区域 input ACCEPT tcp/80,443,22
  + dhcp/dns，forward REJECT。池不会重叠——只有一个 scope。

## 7. 来源

- R2S 原理图：wiki.friendlyelec.com（PDF V1.0-1912、V1.1-2009）
- Mainline DTS：github.com/torvalds/linux——rk3328.dtsi、
  rk3328-nanopi-r2.dtsi；FriendlyELEC 内核：github.com/friendlyarm/kernel-rockchip
- OpenWRT 25.12.5：downloads.openwrt.org/releases/25.12.5（targets/
  rockchip/armv8：profiles.json、kmods index、imagebuilder）；源码树
  openwrt/openwrt@openwrt-25.12（rockchip image/Makefile、patches-6.12、
  base-files sbin/firstboot、fstools Makefile、procd hotplug.json、
  wifi-scripts hotplug 10-wifi-detect）
- R2S 供电：stupid-projects.com/posts/benchmarking-the-nanopi-r4s；
  chandlerswift.com/2023/01/04/new-year-new-router.html
- PPPoE half-bridge：github.com/arcboxlabs/pppoe-half-bridge（代码、
  EXAMPLE.md）、arcbox.dev/blog/unifi-pppoe-half-bridge-acceleration；
  forum.mikrotik.com/t/rb5009ug-s-in-pppoe-half-bridge-script/269483
  （需求和实践：MSS-clamp、mgmt 锁定）
- usbdevice（Rockchip configfs-gadget）：github.com/friendlyarm/
  buildroot_device_rockchip（usbdevice-wrapper）
- LuCI：github.com/openwrt/luci@openwrt-25.12——
  applications/luci-app-example（Makefile、menu.d、acl.d、rpcd ucode、
  form.js、rpc.js）
