# 管理 WiFi-AP 与使用 U 盘恢复出厂设置（任务卡 S4）

[English](../wifi-reset.md) | [Русский](../ru/wifi-reset.md) | **简体中文**

两种无需控制台的独立机制：
1. **WiFi-AP**——插入 USB-A 端口的 WiFi 适配器会启动一个开放的管理
   接入点（在 USB gadget 之外提供第二个 LuCI/SSH 入口）；
2. **恢复出厂设置**——根目录中含有 `FACTORY_RESET` 文件的 U 盘会使设备
   恢复出厂配置并重启。

这两项功能都只涉及管理；不会影响客户端 PPPoE 网段（任务卡 S2/S6）。

---

## 1. 管理网段中的 WiFi-AP

### 1.1. 行为

| 事件 | 设备执行的操作 |
|---|---|
| 将 WiFi 适配器插入 USB-A | uevent `ieee80211`（`ACTION=add`）→ 入口 `/etc/hotplug.d/ieee80211/99-pppoe-bridge-ap`：在 `/etc/config/wireless` 中创建射频配置节和接入点配置节，再执行 `wifi up <无线设备>`——**无需操作员干预** |
| 适配器在开机前已插入 | 行为相同，但事件在启动时到达：procd 切换到主 rootfs 后会重放已连接设备的 uevent（coldplug） |
| 重复 uevent / 手动执行 `wifi up` | 不做任何更改：配置节按适配器（`path`/`phy`/`macaddr`）确定键值，重复调用具有幂等性 |
| 拔出适配器 | uevent `ieee80211`（`ACTION=remove`）→ 关闭射频（`wifi down <无线设备>`），禁用我们的接入点（`disabled 1`），清除“phy → 射频”注册表；如果 hostapd 在适配器拔出后仍未退出，则按精确 pid 停止该僵尸进程（任务卡 S17，§1.5） |
| 再次插入 | `ACTION=add` → 根据绑定（`path`）找到射频配置节和接入点，再次启用接入点并启动射频（`wifi up`）；不会创建第二个配置节——即使内核分配了不同的 `phy` 名称（§1.5） |
| 另一个适配器（不同端口/型号） | 创建自己的射频配置节和接入点；旧配置节保留但不起作用（适配器不存在） |
| `ACTION=change` | 不修改配置：信道变化/邻居噪声也会触发此事件，而接口启动由 netifd 负责 |

接入点客户端获得：

* 与 USB gadget 相同的**管理地址池**中的地址：`10.67.0.2–10.67.0.50`
  （`br-mgmt` 网桥上的 dnsmasq `mgmt` 实例，任务卡 S1）；网关和 DNS 为 `10.67.0.1`；
* 对 LuCI（`http://10.67.0.1/`、`https://…`）和 SSH（`ssh root@10.67.0.1`）的访问；
* **除此之外没有任何其他访问**：防火墙 `mgmt` 区域仅允许 22/80/443 和 DHCP
  入站，`forward` 为 REJECT。WiFi 客户端不会被路由到外部，也无法进入客户端网段
  （该网段中的客户端使用公网 IP 访问运营商网络，任务卡 S2——WiFi 客户端无法进入）。

接入点是**开放的**（`encryption none`）——这是技术任务的要求：无需预先配置即可
进行管理。SSID 为 `PPPoEBridge<不含冒号的适配器 MAC>`，例如
`aa:bb:cc:dd:ee:ff` 对应 `PPPoEBridgeaabbccddeeff`：通过名称即可看出是哪个适配器
启动了接入点（使用两个适配器时，会有两个不同名称的接入点）。

> 安全性。SSID 是开放的，因此信号覆盖范围内任何能看到它的人都能访问管理界面。
> 默认 `root` 密码为空——投入使用前请设置密码（`passwd`）。如果不需要 WiFi 管理，
> 只要不插入适配器（接入点不会启动）或将其拔出即可。管理网段与 WAN 和客户端网段
> 隔离，这不是用于转发流量的 WiFi。

### 1.2. 在 `/etc/config/wireless` 中创建的内容

配置节在适配器出现时生成（镜像中没有 `/etc/config/wireless`）。以下是端口
`…/usb2/2-1/2-1:1.0` 上 `phy0` 适配器的示例：

```
config wifi-device 'radio0'
	option type 'mac80211'
	option path 'platform/ff600000.usb/usb2/2-1/2-1:1.0'   # 绑定到 USB 端口
	option band '2g'
	option channel '11'
	option htmode 'HT20'

config wifi-iface 'radio0_pbap'          # 我们的接入点（任务卡 S4）
	option device 'radio0'
	option mode 'ap'
	option network 'mgmt'                # → br-mgmt，地址池 10.67.0.2–50
	option ssid 'PPPoEBridgeaabbccddeeff'
	option encryption 'none'
	option disabled '0'

config wifi-iface 'default_radio0'       # wifi-scripts 的标准配置节
	option device 'radio0'
	option network 'lan'                 # 客户端网段——不允许
	option disabled '1'                  # 由我们的脚本强制禁用
```

脚本按以下选项选择射频配置节：`path`（稳定，为 USB 端口路径）、`phy`
（来自 `/etc/board.json` 的名称）或 `macaddr`；如果不存在配置节，首先调用标准检测
`/sbin/wifi config`（它根据 nl80211 数据填写 `band`/`channel`/`htmode`），只有该检测
也未成功时，才创建最小的自有配置节（`band` 根据适配器能力确定，`channel auto`）。
**绝不会为同一适配器创建第二个射频配置节**——否则 netifd 会在同一个 phy 上启动
两个 hostapd。

### 1.3. 支持的 WiFi 芯片

镜像包含三种常见 USB 芯片系列的驱动、固件和 hostapd（大小估算见 landscape 第 6 项；
基础组件 `cfg80211`+`mac80211`、`iw`、`wireless-regdb` 和 `wifi-scripts` 作为依赖引入）：

| 软件包 | 芯片 | 固件 | 频段 |
|---|---|---|---|
| `kmod-mt7601u` | MediaTek MT7601U (Ralink) | `mt7601u-firmware` | 2.4 GHz |
| `kmod-rtl8xxxu` | RealTek RTL8188CU/RU、RTL8191CU、RTL8192CU（固件在驱动中）、RTL8188EU、RTL8192EU | `rtl8188eu-firmware`、`rtl8192eu-firmware` | 2.4 GHz |
| `kmod-ath9k-htc` | Atheros AR9271、AR7010 | `ath9k-htc-firmware` | 2.4 GHz |
| `wpad-mini` | —（hostapd/wpa_supplicant） | — | — |

其他系列**未包含**（可以通过自有软件包添加——自动启动脚本不依赖驱动，只需要
`/sys/class/ieee80211` 中存在 phy）：`kmod-rt2800-usb`（RT5370 等）、
`kmod-mt76x0u`/`mt76x2u`/`mt7921u`（5 GHz，mt7921u 为 Wi-Fi 6）、
`kmod-rtl8812au-ct`（双频 802.11ac）。基于 `carl9170` 的 D-Link/Atheros 适配器
也未包含。

镜像有意不安装 `kmod-usb2`（EHCI）：RK3328 没有 EHCI 控制器，USB-A 端口由 USB3
主机控制器（`dwc3`/`xhci`）提供服务，USB2 支持已内置于目标平台的内核
（`target/linux/rockchip/armv8/config-6.12`：`USB_EHCI_HCD=y`、
`USB_XHCI_HCD=y`、`USB_DWC3_HOST=y`）。

### 1.4. 如何检查（在设备上）

```sh
# 1) 内核已识别适配器：phy 已出现
ls /sys/class/ieee80211/            # phy0 …；MAC：cat /sys/class/ieee80211/phy0/macaddress
iw dev                              # 接入点接口（wlan0…）、SSID

# 2) 自动启动已成功执行
logread | grep wifi-ap              # «точка доступа «PPPoEBridge…» включена — радио radio0, …»
uci show wireless                   # 射频配置节 + <无线设备>_pbap 配置节（network mgmt、encryption none）

# 3) 射频确实已启动
ubus call network.wireless status   # up: true, ifname, ssid
iw dev wlan0 info                   # type AP, ssid PPPoEBridge…

# 4) 客户端已进入管理地址池
#    （从手机/笔记本电脑连接，然后在设备上执行：）
cat /tmp/dhcp.leases                # 分配 10.67.0.2–10.67.0.50 范围内的地址
ip -4 addr show br-mgmt             # 10.67.0.1/24，端口列表中包含 wlan0
```

WiFi 客户端之所以会进入网桥，是因为接入点配置节指定了 `network 'mgmt'`；对于每个
网络接口，netifd 都会将无线设备作为端口加入该网络的网桥（在 wifi-scripts 中为
`wireless-device.uc → netifd.interface_handle_link({name: net, ifname: dev})`，
对于 `mgmt`，就是 S1 中地址为 10.67.0.1/24 的 `br-mgmt`）。同一个网桥由唯一的
dnsmasq `mgmt` 实例服务，地址池为 `10.67.0.2–10.67.0.50`，因此无需为 WiFi 单独创建
DHCP 范围；在主机上通过配置一致性检查（检查 W8）验证这一点，而通过 WiFi 向客户端
实际分配地址则在实机验收中验证（任务卡 S5）。

无需硬件的自动检查由 `tests/wifi-reset-test.sh` 验证相同行为（模拟 `ieee80211` 和
`block` 的 uevent，共 155 项检查）。

### 1.5. 拔出与重新插入（任务卡 S17）

拔出适配器是正常操作，但需要清理：如果让我们的接入点保持启用，netifd 会尝试在
已消失的适配器上启动 AP；而在自身接口消失后仍未退出的 hostapd 会占用 ctrl socket，
妨碍下一次插入。

`ACTION=remove` 执行的操作（`/usr/lib/pppoe-bridge/wifi-ap.sh` 中的 `pb_ap_down`）：

1. 查找射频配置节：先查注册表 `/tmp/pppoe-bridge/ap.<phy>`（记录在 `add` 时创建），
   如果没有注册表，则按射频配置节的 `option phy` 查找；如果 `phy` 名称已经分配给
   另一个适配器（remove 事件迟到），注册表中的 MAC 将与当前 MAC 不一致，此时不清理
   旧适配器，也不关闭新适配器的 AP；
2. `wifi down <无线设备>`——标准关闭流程：netifd 停止 hostapd；
3. 禁用我们的接入点配置节（`<无线设备>_pbap`，`disabled 1`）——它不会再在已消失的
   适配器上启动；不改动操作员的配置节；
4. 清理 hostapd 僵尸进程：在 `/proc` 中按此 phy 的专用配置路径查找进程
   （`/var/run/hostapd-<phy>.conf`；见 wifi-scripts 中的 `mac80211.sh`），等待
   `PB_AP_HOSTAPD_GRACE` 秒让其自行退出，随后发送 TERM，并在
   `PB_AP_HOSTAPD_KILL_GRACE` 之后向**精确** pid 发送 KILL。禁止按 cmdline 子串
   批量 kill（27.09.2026 生产服务事件）；
5. 清除此 phy 的注册表记录。

再次插入（`ACTION=add`）时，按 USB 端口的 `path` 找到射频配置节，启用我们的接入点
并启动射频（`wifi up`）。内核可能分配不同的 `phy` 名称（`phy0` → `phy1`），但这没有
影响：配置节绑定的是端口路径。如果适配器插入另一个端口，则会创建自己的射频配置节：
按绑定关系它属于另一个适配器，不能在同一个 phy 上生成多个接入点。

“phy → 射频”注册表位于 tmpfs：重启后不存在，但 coldplug 会再次为已插入的适配器
发送 `add`，记录随之恢复。如果收到 `remove` 时没有记录（例如手动启动了配置文件），
则使用按 `option phy` 查找的备用路径；如果仍未找到，引擎记录 «гасить нечего»，并且不改动任何内容。

无需硬件已验证的内容（`tests/wifi-reset-test.sh` W9–W12）：`wifi down`、禁用我们的
配置节、清除注册表、按精确 pid 停止 hostapd 僵尸进程（测试夹具中使用 cmdline 为
hostapd 的真实进程）、以不同 phy 名称重新插入（使用同一射频配置节，执行 `wifi up`，
无重复项）、无注册表的 remove（按 `option phy` 查找），以及未知 phy 的 remove
（不关闭任何内容）。真实硬件上的 hostapd 必须通过实机验收检查：执行
“插入 → 拔出 → 插入”场景和 `ps w | grep hostapd`（不应存在僵尸进程）。

### 1.6. 边界

* 频段和信道取决于适配器能力；使用 `channel auto` 时，hostapd 自行选择信道（ACS），
  如果驱动不支持，则选择第一个空闲信道。
* 一个适配器 = 一个接入点（网络 `mgmt`）。多个适配器各自对应一个接入点；不创建独立
  网络/地址池。
* 开放接入点以及多户住宅中相邻网络的 2.4 GHz 信道会导致预期的速度下降；这里的 WiFi
  仅用于管理。
* 区域/功率由镜像中的 `wireless-regdb` 处理；射频配置中不设置国家/地区（对于开放的
  管理接入点并非关键）。

---

## 2. 使用 U 盘恢复出厂设置

### 2.1. 行为

| 事件 | 设备执行的操作 |
|---|---|
| 插入根目录中含有 `FACTORY_RESET` 文件的 U 盘 | 以**只读**方式挂载介质（`mount -o ro`），检查文件 → `firstboot -y`（擦除 overlay = 出厂配置）→ `reboot` |
| 同上，但没有该文件 | 不执行其他操作：只读挂载、检查、卸载。不修改介质 |
| 介质已挂载（`/etc/config/fstab` 中启用了记录：标准 `10-mount` 先于我们的 `99-factory-reset` 执行） | 不自行挂载——对同一超级块再次执行 `mount` 会产生 `EBUSY`（ro 与 rw 冲突）。在**现有**挂载点读取触发文件，不卸载其他组件创建的挂载点（介质仍只被读取） |
| 内部 SD 卡分区（`mmcblk*`）中存在此类文件 | 不处理：仅对 **USB** 介质生效 |
| U 盘在开机前已插入 | `block` 事件可能早于 `/dev` 节点出现，因此启动时会重复相同扫描（`/etc/init.d/factoryreset-usb`，`START=99`） |
| 恢复出厂设置已启动 | `/tmp` 中的标记会拦截重复事件（第二个分区、重新插入） |
| `firstboot` 以错误结束 | 不重启（否则设备会在未恢复出厂设置的情况下重启），标记被清除——再次插入介质时会重新尝试恢复出厂设置 |

触发条件是介质根目录中**恰好存在 `FACTORY_RESET` 文件**（区分大小写）。
检查时介质仅以只读方式挂载，绝不会被修改：文件不会重命名，也不会删除。

> **恢复出厂设置后必须拔出 U 盘。** 只要插着含 `FACTORY_RESET` 文件的介质，
> 设备就会在**每次**启动时恢复出厂设置：重启后 overlay 再次变为默认状态，而介质上的
> 文件仍然存在。这是有意的设计——“恢复流程读取介质，但不向介质写入”。

擦除内容：整个 overlay，也就是**全部**已累积的配置（`/etc/config/*`：PPPoE 会话、
MAC 绑定、root 密码、SSH 密钥、WiFi 设置）。设备回到“首次刷机后”的状态。

### 2.2. 介质：如何准备

```sh
# 在 PC 上：使用镜像内核支持的文件系统（镜像含 kmod-fs-vfat；ext4 已内置到内核）
mkfs.vfat /dev/sdX1                 # 或 mkfs.ext4、mkfs.exfat——见边界说明
mount /dev/sdX1 /mnt && touch /mnt/FACTORY_RESET && sync && umount /mnt
```

### 2.3. 如何检查（在设备上）

```sh
# 只报告检测到的情况，不执行恢复出厂设置
/etc/init.d/factoryreset-usb status
#   сброс не запускался (маркера /tmp/.factoryreset-usb.done нет)
#   sda1: найден FACTORY_RESET — при вставке или загрузке устройство сбросится в дефолт

# 日志
logread | grep factoryreset-usb

# 手动操作（与脚本相同；以 ro 挂载介质）：
mkdir -p /tmp/fr && mount -o ro /dev/sda1 /tmp/fr && ls /tmp/fr; umount /tmp/fr
```

无需硬件的自动检查：`tests/wifi-reset-test.sh`——模拟运行 `block` uevent：
`mount -o ro` → `firstboot -y` → `reboot` 的顺序、无文件介质、非 USB 分区、
重复事件、`firstboot` 错误。

### 2.4. 边界与风险

* 可挂载镜像内核支持的文件系统：`vfat`（镜像含 `kmod-fs-vfat`）、`ext4`
  （内置于目标平台内核）。`exfat`/`ntfs`/`f2fs` 只有在 `build/config.seed` 中添加相应
  kmod 软件包后才受支持。
* 如果介质已被其他组件挂载（操作员在 `/etc/config/fstab` 中启用了其记录——默认
  `auto_mount '1'`，标准 `10-mount` 先于我们的 `99-factory-reset` 执行），恢复出厂设置
  仍会触发：我们不自行执行 `mount`（同一超级块的 ro/rw 冲突会产生 `EBUSY`），
  而是在现有挂载点检查 `FACTORY_RESET` 文件，并且**不会**卸载其他组件创建的挂载点——
  那不属于我们的管理范围。
* 不要求存在分区表（带 FAT 的“superfloppy”也能工作），但对于多分区介质，第一个找到
  该文件的分区会触发恢复。
* 恢复出厂设置不可逆，并且“插入即触发”——不能把含此文件的 U 盘放在设备旁边“以备不时之需”。
* `firstboot -y` 擦除 overlay，但**不**改动 squashfs（只读根文件系统，rootfs read-only）
  和内部 SD 卡：固件本身及硬件设置会保留。
* 设备会重启——启动期间管理（LuCI/SSH）将不可用，客户端的 PPPoE 会话也会中断。

---

## 3. 镜像中的软件包和文件（任务卡 S4）

软件包组成见 `build/config.seed`，必需符号由 `build/build.sh` 检查，镜像中是否存在由
`build/verify_image.sh`（步骤 4）和 manifest 检查。

| 文件（overlay） | 用途 |
|---|---|
| `etc/hotplug.d/ieee80211/99-pppoe-bridge-ap` | WiFi 适配器出现事件 |
| `usr/lib/pppoe-bridge/wifi-ap.sh` | 接入点自动启动逻辑（hotplug 与检查共用） |
| `etc/hotplug.d/block/99-factory-reset` | USB 介质出现事件 |
| `etc/init.d/factoryreset-usb` | 启动时扫描（START=99）+ `status`（仅报告，不执行恢复） |
| `usr/lib/pppoe-bridge/factory-reset.sh` | 恢复出厂设置逻辑（hotplug、init.d 与检查共用） |

环境依赖和标准工具（由 `build/verify_image.sh` 检查）：

* hotplug 子系统目录（`/etc/hotplug.d/ieee80211`、`/etc/hotplug.d/block`）由我们自己的
  overlay 创建——文件 `99-pppoe-bridge-ap` 和 `99-factory-reset` 位于这些目录中。
  procd 按通用规则“目录存在”（`package/system/procd/files/hotplug.json` 中的 `isdir`）
  调用子系统脚本，因此包含我们脚本的目录本身已是充分条件，无需额外软件包；
* 需要 `wifi-scripts`（由 `kmod-cfg80211` 引入）提供 `/sbin/wifi`（检测射频并启动接口）
  和标准 `10-wifi-detect`——后者在适配器出现时创建 `wifi-device`/`wifi-iface` 配置节；
* 需要 `block-mount` 提供 `/sbin/block`、依据 `/etc/config/fstab` 的标准自动挂载
  （其 `10-mount` 先于我们的 `99-factory-reset` 执行——见 §2.4），以及供操作员使用的
  fstab 配置。

检查：`tests/wifi-reset-test.sh`（主机模拟检查，155 项检查）——`sh -n` +
`busybox ash -n` + shellcheck 均无问题。真实硬件上的实机检查（真实适配器、真实 U 盘）
在镜像验收中进行（任务卡 S5，docs/zh-CN/acceptance.md）。
