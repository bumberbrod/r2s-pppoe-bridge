# 刷写、首次启动与管理（R2S PPPoE Bridge）

[English](../flashing.md) | [Русский](../ru/flashing.md) | **简体中文**

操作员指南：从将镜像写入 SD 卡到打开 Web 界面。
本指南中的所有检查均有对应的主机脚本
（`tests/validate_image.sh`、`build/verify_image.sh`）——这里说明需要在实机上
手动执行的操作。实机验收检查清单见 `docs/zh-CN/acceptance.md`。

设备介绍及其功能见 `README.md`；镜像构建方法见
`docs/zh-CN/build.md`。

---

## 0. 所需物品

| 物品 | 要求 |
|---|---|
| NanoPi R2S | 任意修订版，1 GB RAM；**不需要**随附 microSD 卡 |
| microSD 卡 | ≥ 1 GB；建议 4 GB 或更大（A1/class 10）。镜像占用 192 MiB，卡上的其余空间不使用（见 §2） |
| 读卡器 | 任意 USB 读卡器；在 Linux 下显示为 `/dev/sdX` |
| PC | USB 端口：**优先使用 3.x**——端口为设备供电（负载下 ≥ 2.5 W：`docs/zh-CN/research/landscape.md` 第 1.5 点） |
| 线缆 | 带数据线的 Micro-USB（R2S）线缆——没有数据线的“充电”线缆不能用于管理 |
| 可选 | 连接到调试插座 **CON3** 的 3.3 V USB-UART 转换器（3 针，1500000 波特，`ttyS2`）——用于 USB 管理无法启动的情况 |
| 可选 | USB-WiFi 适配器（芯片列表见 `docs/zh-CN/wifi-reset.md` §1.3）——第二条管理路径 |
| 可选 | 用于恢复出厂设置的 USB U 盘（根目录中有 `FACTORY_RESET` 文件） |

---

## 1. 检查构建产物

构建后的镜像位于 `build/out/`（该目录不纳入 git）：

```
build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz   # OpenWrt 标准名称
build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz                 # 发布副本（同一文件）
build/out/sha256sums.txt                                                              # 两个副本的校验和
```

校验和检查（两个副本都必须一致）：

```sh
cd build/out
sha256sum -c sha256sums.txt            # 预期每行均为“OK”
```

出发前值得执行一次镜像验收检查
（解压、overlay、UCI、脚本语法、权限、manifest、DTB）：

```sh
tests/validate_image.sh                # 使用 build/out 中的最新镜像
build/verify_image.sh                  # 第二项“构建”检查——结构、模块、rc.d
```

---

## 2. 将镜像写入 SD 卡

> 存储卡将被完全擦除。如果选错设备，会丢失相邻磁盘上的数据，
> 因此首先要确认磁盘身份。

```sh
lsblk -d -o NAME,SIZE,MODEL            # 找到存储卡，例如 /dev/sdb: 7,4G … SD Card
zcat build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz |
    sudo dd of=/dev/sdX bs=4M conv=fsync status=progress                # sdX 是整张卡，而不是分区
sync
```

等效命令（归档和数据流完全相同）：

```sh
gunzip -c openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz | sudo dd of=/dev/sdX bs=4M conv=fsync
```

Windows：使用 BalenaEtcher，或 Rufus 的“DD image”模式——直接选择原文件
（`.img.gz`），无需手动解压。

卡上将得到以下布局（已由 `tests/validate_image.sh` 验证）：

| 区域 | 内容 |
|---|---|
| 0–32 MiB | 引导加载程序（idbloader/u-boot） |
| 32–48 MiB | 分区 1，带 `kernel` 标签的 ext4：`kernel.img`（FIT：内核 + DTB）和 `boot.scr` |
| 48–176 MiB | 分区 2，**squashfs**——只读根文件系统（其中包含整个镜像，包括 `/etc/config`） |
| 分区 2 末尾 | 首次启动时，fstools 会在此处创建 `rootfs_data`——**可写层**（overlay），所有更改都保存在其中：`/etc/config`、root 密码、SSH 密钥。其可用空间约为 123 MiB（在已构建镜像上为 122.69 MiB：squashfs 占用 128 MiB 分区中的 5.30 MiB） |

OpenWrt 不使用镜像之外的卡上空间：不会为其创建分区。如果将来需要
更大的 overlay 空间，则需单独操作（扩大分区 2 并执行 `resize2fs`），
不属于验收范围。

---

## 3. 首次启动

1. 将卡插入 R2S（触点朝向电路板），断开 WAN/LAN 跳线——首次启动时，
   设备不会向任何位置路由流量。
2. 连接 **Micro-USB R2S ↔ PC**（此端口既为设备供电，也提供管理 USB gadget）。
   如果使用独立充电器而不是 PC 供电，设备将没有管理端口。
3. 首次启动需要 30–60 秒。启动期间会在卡上创建 `rootfs_data`；
   此时设备不会通过 USB 提供任何功能。
4. 可通过 USB 判断是否就绪：PC 上出现网络适配器（并且在默认
   `usb_serial '1'` 时，还会出现串口 `/dev/ttyACM0`）。

如果 USB 管理无法启动，请查看 **CON3** 控制台
（3.3 V，`ttyS2`，1500000 波特；u-boot 和内核中均为 `console=ttyS2,1500000`）。

---

## 4. 在 PC 上检查 USB gadget

设备是复合 USB gadget：**Ethernet 适配器**（类别由配置选择：默认 RNDIS，
也可选 ECM 或 NCM）+ **CDC-ACM 控制台**
（`usb_serial '0'` 会禁用控制台，仅保留 Ethernet）。

| 操作系统 | 出现的设备 | 检查方法 |
|---|---|---|
| Linux | 网络接口 `usb0`/`enx…`，模块 `rndis_host`/`cdc_ether` 内置于内核 | `ip -br addr` → 地址为 `10.67.0.2` 的接口；`dmesg \| tail`——`RNDIS device` / `CDC Ethernet Device` |
| Windows 10/11 | “USB Ethernet/RNDIS Gadget”——通常会自动识别 | `ipconfig` → 适配器地址为 `10.67.0.2`；如果没有地址——`ipconfig /renew` |
| macOS | Ethernet 适配器（ECM） | “网络” → `10.67.0.2` |

预期结果：**PC 获得 `10.67.0.2`，设备地址为 `10.67.0.1`**
（网桥 `br-mgmt` 上的 dnsmasq `mgmt` 实例，池为 `10.67.0.2–10.67.0.50`）。

从 PC 侧检查地址：

```sh
ip -br addr show | grep 10.67.0.2          # Linux
ping -c2 10.67.0.1
```

更改模拟类别（如果 PC 不支持 RNDIS——例如旧版 Windows 或非标准驱动程序），
可通过 SSH 或 `ttyACM0` 控制台执行：

```sh
uci set pppoe-bridge.settings.usb_mode='ecm'    # 或 'ncm'
uci commit pppoe-bridge
/etc/init.d/usbgadget restart
```

随后**重新连接线缆**——USB 类别只会在重新连接时重新定义。

CDC-ACM 控制台（默认 `usb_serial '1'` 时）：

```sh
screen /dev/ttyACM0 115200          # Linux；退出——Ctrl-A K
```

---

## 5. 登录：LuCI、SSH、控制台

默认 root 密码为**空**——请首先设置密码：

```sh
ssh root@10.67.0.1                 # 没有密码，直接登录
passwd                             # ← 必须执行：没有密码时，mgmt 网段中的任何人都能使用 SSH 和 Web
```

重新刷写后首次连接时，SSH 会报告主机密钥已更改——删除旧记录：
`ssh-keygen -R 10.67.0.1`。

| 访问方式 | 地址 |
|---|---|
| LuCI（Web） | <http://10.67.0.1/> 和 <https://10.67.0.1/>（自签名证书） |
| SSH | `ssh root@10.67.0.1` |
| USB 控制台 | PC 上的 `/dev/ttyACM0`（115200） |
| 电路板控制台 | CON3 插座，1500000 波特 |

管理网段（`10.67.0.0/24`）**仅用于管理**：防火墙 `mgmt` 区域允许
22/80/443 和 DHCP 入站，`forward` 为 REJECT。此处的流量既不会进入 WAN，
也不会进入客户端网段（符合技术规格）。

LuCI 选项卡（`docs/zh-CN/luci-plugin.md`）：会话状态、会话、MAC 绑定、
管理（设备参数、USB 模拟类型、重置）。如果选项卡为空，请检查镜像中是否
包含插件（OpenWrt 25.12 的软件包管理器为 apk 3.x）：

```sh
apk list --installed | grep pppoe-bridge
```

---

## 6. 设备上的快速检查

```sh
# USB gadget：模式、UDC、网桥绑定、监控
/etc/init.d/usbgadget status
#   usb_mode:     rndis (функция: rndis)
#   usb_serial:   1
#   UDC:          ff580000.usb
#   привязан к:   ff580000.usb
#   netdev usb0:  <mac>
#   мост br-mgmt: usb0
#   надзор:       pid 1234, цикл 5 с

# 管理功能按设计启动
ip -4 addr show br-mgmt            # 10.67.0.1/24，usb0 端口
cat /tmp/dhcp.leases               # 分配给 PC：10.67.0.2

# 客户端网段：寻址模式和网关地址（任务卡 S13）
/etc/init.d/pppoe-bridge status    # 行“addr_mode: net30”，会话行“шлюз …​.26/30”
ip -4 addr show br-lan             # 客户端网关地址（net30 中为 /30 的第二个可用地址）

# 根文件系统只读，写入 overlay
mount | grep -E ' / |/overlay'     # /rom — squashfs (ro), / — overlay (rw)
ls /overlay/upper/etc/config       # ← UCI 修改写入此处（文本文件，可用 vim 编辑）

# 日志
logread | grep -E 'usbgadget|pppoe-bridge'
```

按照技术规格，可直接编辑普通文本配置文件：

```sh
vi /etc/config/pppoe-bridge        # 会话、MAC 绑定、USB 模式
uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload
```

配置模式和引擎工作机制见 `docs/zh-CN/pppoe-engine.md`；完整配置示例
位于设备上的 `/etc/pppoe-bridge.example`。

### 6.1 WAN 上的客户端 MAC（任务卡 S10）：启用方法

此模式**按会话**启用，默认关闭（现有配置不变）。该会话必须恰好有一个
MAC 绑定：

```sh
# 1) 绑定已存在（“绑定”选项卡或 config binding）——检查：
#    binding 配置节为匿名节，uci 将其显示为 @binding[N]，MAC 行
#    位于 session 之前
uci show pppoe-bridge | grep -B1 "session='wan1'"
# 预期两行（客户端 MAC + 其会话）：
#   pppoe-bridge.@binding[0].mac='02:00:00:00:00:05'
#   pppoe-bridge.@binding[0].session='wan1'

# 2) 为会话启用该模式
uci set pppoe-bridge.wan1.client_mac_mode='1'
uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload      # 或 LuCI：“Save & Apply”

# 3) 检查结果
uci show network | grep -A4 pvmac1   # config device type macvlan，客户端 MAC
ip -d link show pvmac1               # 使用客户端 MAC 的 macvlan，state UNKNOWN/UP
/etc/init.d/pppoe-bridge status      # 会话中有 WAN-MAC ... (macvlan pvmac1) 行
logread | grep -E 'pppoe-bridge|pppd'
```

如果没有绑定，会话不会启动，而将处于“等待绑定”状态（这不是错误）：
请在“绑定”选项卡中添加绑定，然后点击“Save & Apply”。禁用模式可执行
`uci set pppoe-bridge.wan1.client_mac_mode='0'` 和 `reload`；会话将重新在
`eth0` 上启动。

该模式的典型错误（均可在 `status`/`doctor` 和 `logread` 中看到）：

| 症状 | 原因 | 处理方法 |
|---|---|---|
| `client_mac_mode=1, привязки нет — сессия не поднимается (ждёт привязки)` | 会话没有 MAC 绑定 | 添加绑定（“绑定”选项卡），点击“Save & Apply” |
| `отказ валидации: у сессии больше одной привязки` | 两个 `config binding` 指向同一会话 | 仅保留一个绑定（不支持 1:N 模式） |
| `отказ валидации: MAC привязки совпадает с MAC самого устройства` | 绑定中使用的是 `eth0`/`eth1`/`br-lan`/`usb0`/`br-mgmt` 的 MAC | 指定客户端 MAC，而不是端口 MAC |
| `отказ валидации: MAC привязки не unicast` / `широковещательный` / `нулевой` | 绑定中为组播/广播/全零 MAC | 修正 MAC |
| `отказ валидации: MAC привязки занят другой spoof-сессией` | 同一 MAC 用于两个 spoof 会话 | 为各会话分配不同的 MAC |
| 会话已启动，但客户端没有地址 | 客户端更改了 MAC（随机化）——绑定仍指向旧 MAC | `doctor`：`привязанный MAC не виден в арендах`；更新绑定 |
| `ip link` 中没有 `macvlan pvmac1`，会话为 down | 镜像中没有 `kmod-macvlan`（旧固件） | 刷写 S10+ 镜像（`build/verify_image.sh` 会检查 macvlan.ko） |
| 中继已启用——spoof 会话无法启动 | 固件没有 S10 修改（WAN 单向过滤器集合中只有端口 MAC） | 刷写 S10+ 镜像；检查 `nft list table netdev pppoe_relay_wan`——集合中必须有客户端 MAC |

### 6.2 到客户端的入站连接（WAN→LAN，任务卡 S12、S15）

默认情况下（绑定没有 `option inbound_mode`），网桥后的客户端可从外部
通过任意端口访问——与普通网桥后一样：到其公网 IP 的入站 SSH/VNC/Web
和 ping 均可通过。策略在**每个绑定上**分别设置（不同客户端可能有不同
要求），引擎通过 `dest_ip` = 该客户端 IP 的规则将其应用到
`/etc/config/firewall`（`inb_<会话>_<N>`）。

```sh
# 1) 绑定策略（通过 SSH；在 LuCI 中——“绑定”选项卡 → 绑定的
#    “入站连接（WAN→LAN）” + Save & Apply）。示例：会话 wan1 上 MAC 为
#    02:00:00:00:00:05 的客户端——仅允许 SSH 和 VNC。
uci set pppoe-bridge.@binding[0].inbound_mode='ports'   # all | none | ports
uci -q delete pppoe-bridge.@binding[0].inbound_port
uci add_list pppoe-bridge.@binding[0].inbound_port='22'    # SSH
uci add_list pppoe-bridge.@binding[0].inbound_port='5900'  # VNC
uci add_list pppoe-bridge.@binding[0].inbound_port='8080-8090'
uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload

# 第二个客户端可以使用不同策略：其绑定有自己的值。
uci set pppoe-bridge.@binding[1].inbound_mode='none'
uci commit pppoe-bridge && /etc/init.d/pppoe-bridge reload

# 2) 防火墙中的结果
uci show firewall | grep 'inb_'
#   all:   firewall.inb_N_1='rule' … dest_ip='<客户端 IP>' proto='all'
#   ports: firewall.inb_N_1='rule' … dest_ip='<客户端 IP>' dest_port='22' …
#   none:  没有 dest_ip 为此客户端的规则
nft list ruleset | grep -A3 'inbound'    # forward 链中的 fw4 规则

# 3) 从外部检查（从运营商网络中的另一台主机）
ping <客户端公网 IP>                      # 仅 all 模式
nc -vz <客户端公网 IP> 22                 # 列表中的端口
```

该模式的典型错误（可在 `status`/`doctor` 和 `logread` 中看到）：

| 症状 | 原因 | 处理方法 |
|---|---|---|
| 任何端口上的入站连接均不工作 | 绑定设置了 `inbound_mode 'none'`，或 `ports` 的列表为空 | 设置 `all` 或填写列表，然后 `reload` |
| 开放了错误的端口 | `ports` 列表与客户端服务不匹配 | 修正绑定的 `inbound_port`，点击“Save & Apply” |
| `doctor`：`inbound_mode '…' некорректен — привязка …` | 模式拼写错误（`portz`、`All`、`port`） | 使用小写 `all` / `none` / `ports` |
| `doctor`：`inbound_port '…' некорректен — привязка …` | 端口 0/65536、范围颠倒、`22 23`、多余连字符 | 每条记录为一个端口或 `A-B` 范围 |
| `doctor`：绑定规则存在，但入站连接不通过 | 会话未启动（规则在 `ifup` 时设置），或策略被拒绝 | 查看“状态”/`doctor`，修正原因 |
| `status`/`doctor`：`settings.inbound_mode … устарел` | 配置仍使用 S12 模式（全局设置） | 将模式迁移到各绑定（“绑定”选项卡），删除旧选项 |
| `ports` 模式下 ping 不通过 | 该模式不涵盖 ICMP | 诊断时使用 `all`，或单独添加 ICMP 规则 |
| 入站连接原本正常，更改模式后旧会话仍“挂着” | 更改模式不会断开已建立的连接（conntrack） | 这是正常现象：新连接已被过滤，旧连接会等到超时 |

### 6.3 客户端寻址模式（任务卡 S13）：默认 `net30`

从 S13 固件开始，客户端获得带 `/30` 掩码的会话 IP，设备占用同一 /30
块中的**第二个可用地址**（相邻网关）：客户端仅对网关执行 ARP，运营商 /24
中的邻居通过网关访问。此前的行为（掩码 `/24`）需显式启用：
`uci set pppoe-bridge.settings.addr_mode='net24'` + `reload`。可在
`/etc/init.d/pppoe-bridge status`（`addr_mode: net30` 行）和 LuCI“状态”中
查看该模式。

```sh
uci show pppoe-bridge.settings.addr_mode    # net30 | net24 | strict32
ip -4 addr show br-lan                      # 网关地址：…​.26/30（net30）或 …​.1/24（net24）
ip route show default                       # 客户端上：default via …​.26（网关位于其 /30 内）
```

| 症状 | 原因 | 处理方法 |
|---|---|---|
| 模式为 `net30`，客户端却获得 `/24` 掩码 | 会话地址按模 4 计算为 `…​.0`/`…​.3`，无法拆分为 `/30`，因此会话按 net24 处理 | 这是有意降级（“状态”/`doctor` 中有对应行）；向运营商申请更换地址，或保持现状 |
| 更改模式后客户端没有地址 | 客户端在租约到期前一直保留旧租约 | 等待 `dhcp_lease`（2m），或在客户端更新租约（`ipconfig /renew`、关闭/开启 Wi-Fi） |
| `doctor`：`адрес шлюза …​ занят клиентом сессии …` | 两个会话落入同一 /30 块（一个会话的网关 = 另一个会话的客户端地址） | 通过不同登录名/地址分开会话，然后执行 `reload`（否则第二个会话无法完成寻址） |
| 无法直接“ping 通”运营商 /24 中的邻居 | 这正是 net30 的目标：客户端不对邻居执行 ARP，邻居位于网关之后 | 通过网关检查（到邻居的 `ping` 经由隧道）——可以工作 |
| 客户端能看到网关，但无法访问互联网 | 网关地址未配置到 br-lan | 执行 `ip -4 addr show br-lan`、`logread \| grep pppoe-bridge`（查找 `ifup … /30` 行） |

### 6.4 在连接 R2S 的情况下重启 PC（任务卡 S14）

无需拔下线缆即可重启 PC：PC 关机时，其 USB 主机控制器会复位总线，
gadget 会重新枚举，管理功能会在几秒后自动恢复。gadget 由
`/etc/init.d/usbgadget` 持续监控（约每 5 秒循环一次，直到 `stop`/`restart`）：

* `usb0` 消失后重新出现 → 端口重新加入 `br-mgmt`，链路启动，
  `dropbear`/`uhttpd` **各重新读取一次**配置；
* `usb0` 存在，但 `carrier` 消失（主机复位了总线，gadget 驱动程序仍处于
  断开状态）→ 重新 bind UDC：gadget 从控制器解绑并重新绑定；
* 控制台 `ttyGS0` 失去进程（`/etc/inittab` 中的 `login` 为 `askfirst`，
  不会自行重启）→ 重新启动 `login`。

PC 重启后的检查（适配器出现后约 10 秒内）：

```sh
# 在 PC 上
ip -br addr show | grep 10.67.0.2       # Linux；Windows/macOS——在属性中查看地址 10.67.0.2
ping -c2 10.67.0.1

# 在设备上（SSH 或 ttyACM0 控制台）
logread | grep usbgadget | tail -5
#   usb0 исчез — жду пере-энумерации (хост перезагрузился?)
#   usb0 вернулся после пере-энумерации — возвращаю в br-mgmt
#   сервисы управления перечитали конфигурацию (dropbear/uhttpd)
/etc/init.d/usbgadget status            # 行“надзор: pid …, цикл 5 с”
```

如果超过约 15 秒仍无法访问，请见 §10；强制重启监控和 gadget：
`/etc/init.d/usbgadget restart`（无需拔下线缆；重新连接线缆仍可处理最严重
的情况——R2S 完全重启）。

---

## 7. USB-WiFi：第二条管理路径

将 WiFi 适配器插入 **USB-A**（host）端口。几秒后会启动开放接入点：

* SSID：`PPPoEBridge<适配器 MAC，去掉冒号>`（例如 `PPPoEBridgeaabbccddeeff`）；
* 客户端从同一池 `10.67.0.2–10.67.0.50` 获得地址，网关/DNS 为 `10.67.0.1`；
* 仅可使用 LuCI 和 SSH，其他均不可用（`mgmt` 区域，`forward` REJECT）。

支持的芯片：MediaTek MT7601U、RealTek RTL8188CU/RU / RTL8191CU /
RTL8192CU / RTL8188EU / RTL8192EU、Atheros AR9271 / AR7010。完整列表和
工作机制见 `docs/zh-CN/wifi-reset.md` §1。

检查：

```sh
ls /sys/class/ieee80211/           # phy0——内核已识别适配器
iw dev                             # type AP, ssid PPPoEBridge…
logread | grep wifi-ap             # «точка доступа «PPPoEBridge…» включена — радио radio0»
cat /tmp/dhcp.leases               # 手机/笔记本电脑位于 10.67.0.2–50 池中
```

> 接入点是**开放的**（技术规格如此要求：无需预先配置即可管理）。默认
> root 密码为空——投入使用前请执行 `passwd` 设置密码。如果不需要 WiFi，
> 请不要插入适配器，接入点就不会启动。

---

## 8. 通过 U 盘恢复出厂设置

触发条件是 USB 存储设备根目录中**恰好存在名为 `FACTORY_RESET` 的文件**
（区分大小写）。

```sh
# 在 PC 上准备存储设备（镜像内核支持 vfat：kmod-fs-vfat；ext4 已内置）
mkfs.vfat /dev/sdX1
mount /dev/sdX1 /mnt && touch /mnt/FACTORY_RESET && sync && umount /mnt
```

随时将存储设备插入 USB-A：设备会将其**只读**挂载，发现文件后执行
`firstboot -y`（擦除 overlay = 恢复出厂配置）并重启。存储设备本身不会被修改。

```sh
# 仅报告，不执行重置
/etc/init.d/factoryreset-usb status
```

> **重置后请拔出 U 盘。** 只要插着带有该文件的存储设备，设备每次启动都会
> 恢复出厂设置。内部 SD 卡和固件本身不受影响——仅擦除 overlay
> （会话、绑定、密码、密钥、WiFi 设置）。详细信息和边界见
> `docs/zh-CN/wifi-reset.md` §2。

---

## 9. 更新固件

从设备上正在运行的 OpenWrt 执行：

```sh
scp build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz root@10.67.0.1:/tmp/
ssh root@10.67.0.1
sysupgrade -n /tmp/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz
#          ^ -n = 不保留设置；不带 -n 时，会迁移 overlay 中的配置
```

设备会自行检查镜像元数据（`fwtool`）、重写分区并重启。约 1 分钟后，
管理功能将在 `10.67.0.1` 上恢复。

注意：`sysupgrade` **不会**改动分区之外的卡上区域，但保留的配置会留在
新的 overlay 中——如果各版本之间 `/etc/config/pppoe-bridge` 的配置模式
发生变化，使用 `-n` 并重新配置更可靠（或者先备份
`/etc/config/pppoe-bridge`，之后再恢复）。

---

## 10. 故障排查

| 症状 | 检查内容 |
|---|---|
| PC 看不到适配器 | 设备上的 `cat /sys/class/udc`（为空 → DTS 补丁未应用或 gadget 未构建）；`logread \| grep usbgadget`；模拟类别——切换 `usb_mode`（§4） |
| PC 重启后失去管理访问（PC 上能看到适配器，但 `10.67.0.1` 无响应） | 主机复位了 USB 总线，`usb0` 未返回管理网桥；监控会在 ≤5 秒内自动恢复端口（§6.4）——检查 `logread \| grep usbgadget`、`/etc/init.d/usbgadget status`（`надзор` 行）；若无效——执行 `/etc/init.d/usbgadget restart`，无需拔下线缆 |
| `usb0` 存在，但 PC 无法启动适配器（端口 `carrier` 为 0） | 主机复位了总线，gadget 驱动程序仍处于断开状态；监控会自动重新 bind UDC（`logread`：`пере-bind UDC`）；若反复发生——检查线缆/PC 端口和供电 |
| PC 重启后控制台 `/dev/ttyACM0` 无输出 | `ttyGS0` 上的 `login` 进程丢失（在 `/etc/inittab` 中为 `askfirst`，不会自行重启）；监控会重新启动 `login`（`logread`：`консоль ttyGS0 без процесса`）——在 PC 上重新打开控制台 |
| 有适配器但没有地址 | PC 上——`dhclient`/`ipconfig /renew`；设备上——`logread \| grep dnsmasq`、`ip -4 addr show br-mgmt` |
| Windows 中显示“Unknown USB device” | RNDIS 类别未被识别——切换到 `ecm`/`ncm`（§4） |
| 设备在运行时重启 | PC 端口供电不足（USB 2.0——2.5 W）：更换端口（USB 3.x）、使用更短/更粗的线缆，或改用 5 V/2 A 适配器供电（此时 USB 管理端口不工作） |
| LuCI 能打开，但选项卡为空 | 镜像中没有插件：`apk list --installed \| grep pppoe-bridge` |
| WiFi 适配器未启动接入点 | `ls /sys/class/ieee80211/`（是否有 phy?）、芯片是否在 §7 列表中、`logread \| grep wifi-ap`；如果缺少驱动程序——将软件包添加到 `build/config.seed` 并重新构建 |
| U 盘未触发重置 | 根目录中的文件名必须恰好为 `FACTORY_RESET`，存储设备必须为 USB（非内部 SD），文件系统为 vfat/ext4：`/etc/init.d/factoryreset-usb status` |
| 需要上次启动的日志 | 日志位于 tmpfs，重启时会清除——请提前用 `logread` 保存；CON3 控制台（1500000）可查看完整启动过程 |

---

## 11. 下一步——验收

实机验收流程（检查内容、成功标准、主机检查未涵盖的内容）见
`docs/zh-CN/acceptance.md`。设备配置保存在文本 UCI 文件中，可通过 SSH 编辑。
