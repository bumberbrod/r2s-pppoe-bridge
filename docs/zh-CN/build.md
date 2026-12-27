# 构建 R2S PPPoE Bridge 镜像

[English](../build.md) | [Русский](../ru/build.md) | **简体中文**

镜像为从源码构建的 OpenWrt 25.12.5（rockchip/armv8，FriendlyARM NanoPi R2S）：
需要 DTS 补丁（将 OTG 端口切换为 device 模式），现成镜像和
ImageBuilder 中均没有该补丁。Alexander 于 13.10.2026 作出的决定是采用源码构建。

## 构建产物

| 产物 | 路径 |
|---|---|
| sysupgrade 镜像（squashfs） | `build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz` |
| 同一镜像的发布副本 | `build/out/openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz` |
| 校验和 | `build/out/sha256sums.txt` |
| 构建日志 | `build/last-build.log`（在 `daemon` 模式下或通过 systemd-run 运行时写入） |
| 源码构建树 | `$BUILD_ROOT/openwrt`，结果也位于其中：`bin/targets/rockchip/armv8/` |

标准文件名中没有版本号——这是 OpenWrt 25.12 自身生成文件名的方式（版本
通过 `append-metadata` 写入镜像内部）。因此，`build.sh` 会在旁边放置第二个
使用发布名称的副本 `openwrt-25.12.5-pppoe-bridge-r2s-squashfs-sysupgrade.img.gz`
（名称中可见版本和用途；文件本身相同——两个副本会通过
`sha256` 核对）。`build/out/` 由脚本创建，不会纳入 git。

当前镜像：OpenWrt 25.12.5，revision `r33051-f5dae5ece4`，两个副本的
sha256 均记录在 `build/out/sha256sums.txt` 中。

14.10.2026 从 master 构建的镜像（S1–S6）已通过两组检查
（`build/verify_image.sh`——107 项检查，`tests/validate_image.sh`——修复
К1 后为 157 项，两组均全部通过）：大小为 11 152 462 字节（解压后为 192 MiB；分区为
ext4(`kernel`)/squashfs），FIT 中 `usb@ff580000.dr_mode = "peripheral"`，
`usb@ff600000` 为 `"host"`，manifest 中有 187 个软件包，全部 20 个 overlay 文件
与 `files/` 逐字节且按权限模式一致（`etc/init.d/usbgadget`、
`etc/init.d/pppoe-bridge`、`etc/init.d/factoryreset-usb` 均为 `0755`），符号链接
`etc/rc.d/S19usbgadget`/`K90usbgadget`、`S18pppoe-bridge`/`K87pppoe-bridge`、
`S99factoryreset-usb`、`S50pppoe-relay`/`K50pppoe-relay` 均已存在（否则 procd
不会在启动时运行服务），squashfs 占用 128 兆字节分区中的 5.30 MiB——
其余 122.69 MiB 分配给可写的
`rootfs_data`（`/etc/config` 的 RW 层）。镜像 sha256 为
`2f94ac6f85a6d2f06e4beab380069a2a61adcec6ca25b3b97f46617f84b4e625`
（`build/out/` 中的两个副本一致）。实机验收见 `docs/zh-CN/flashing.md`
和 `docs/zh-CN/acceptance.md`。

## 构建主机要求

Linux x86_64，约 20 GB 磁盘空间，≥8 GB RAM，可访问互联网（git.openwrt.org、
downloads.openwrt.org、cdn.kernel.org）。Debian/Ubuntu 软件包：

```sh
sudo apt-get install -y build-essential g++ gawk gettext libncurses-dev \
    libssl-dev zlib1g-dev unzip file rsync wget bison flex texinfo libelf-dev \
    patch diffutils subversion git python3 python3-pyelftools swig libpython3-dev
```

依赖项由 buildroot 自行检查（`make` 会列出缺失项并报错），并由
`build/build.sh`（`prepare` 模式）重复检查。

## 从零开始构建

```sh
git clone https://github.com/bumberbrod/r2s-pppoe-bridge.git
cd r2s-pppoe-bridge
build/build.sh
```

脚本按以下步骤执行：将 `openwrt/openwrt@v25.12.5` 克隆到 `$BUILD_ROOT/openwrt`，
将我们的 DTS 补丁（`build/patches/*.patch` →
`target/linux/rockchip/patches-6.12/`）和 overlay（`files/` → 构建树的
`files/`）复制到其中，更新并安装 feed，将 `build/config.seed` 展开为 `.config`，
执行 `make defconfig`，然后执行 `make -j$(nproc) download` 和 `make -j$(nproc)`。

从零开始完整构建约需 2–2.5 小时（克隆 + feed + 下载约 1.1 GB 的 `dl/`
+ toolchain + 内核 + 软件包）。13.10.2026 的运行（6 个并行任务；源码、feed
和 `dl/` 已在磁盘上）耗时 83 分钟——从启动 `build.sh all` 到生成 sha256：
准备阶段（checkout + 补丁 + feed + `.config`）约 1.5 分钟，随后 `make`
（download + 构建）约 81 分钟。本次运行从日志和构建树得到的时间锚点：unit
`openwrt-r2s-build.service`——17:34:15 → 18:57:16，`defconfig` 后的
`.config`——17:35:33，`make` 的首批目标文件——17:37，构建树中的镜像——18:57:03。
仅修改 overlay（`files/`，未更改内核/配置——不过内核补丁仍会重新编译，
因为其文件也发生了变更）后重新构建同一构建树耗时 24 分钟（unit
`openwrt-r2s-fix.service` 20:00:18 → 20:24:37），其中 `prepare` 约 0.5 分钟。
因此，适合在后台运行构建——日志写入 `build/last-build.log`：

```sh
build/build.sh daemon        # 立即返回，日志位于 build/last-build.log
tail -f build/last-build.log
```

针对性运行模式（便于调试）：

```sh
build/build.sh prepare       # 克隆 + 补丁 + overlay + feed + .config
build/build.sh build         # 仅执行 make（在 prepare 之后）+ 收集构建产物
build/build.sh clean         # make clean（下次构建将重新构建全部内容）
```

环境变量：

| 变量 | 含义 | 默认值 |
|---|---|---|
| `BUILD_ROOT` | 构建树目录 | `$HOME/openwrt-r2s-build` |
| `OPENWRT_TAG` | OpenWrt 标签 | `v25.12.5` |
| `OPENWRT_REPO` | 源码的 git URL | `https://git.openwrt.org/openwrt/openwrt.git` |
| `JOBS` | make 并行度 | `nproc` |
| `OUT_DIR` | 结果复制目标 | `build/out` |

重复运行具有幂等性：已下载的内容不会再次下载，`.config`
会从 `build/config.seed` 重新写入（配置的唯一事实来源是此文件，
而不是构建树中的 `.config`）。

### 内存：cgroup 限制与 `JOBS`

在 8 核上运行 `make -j$(nproc)` 时，峰值需要约 4–6 GB RAM（gcc/cc1plus）。如果
构建在具有内存限制的环境中运行（agent/worker 的 systemd-scope——
例如 2.5 GB），cc1plus 会被 OOM killer 终止，而 `make` 会在约一小时后失败
（`*** Terminated`）。在这种机器上进行后台构建时：

```sh
JOBS=6 systemd-run --user --unit=openwrt-r2s-build --collect \
  --property=MemoryMax=10G --no-block \
  /bin/bash -lc 'cd <仓库> && JOBS=6 bash build/build.sh all'
systemctl --user status openwrt-r2s-build      # 进度/内存
```

这样，构建会在调用进程的 cgroup 之外运行，即使 agent 会话结束也能继续，
并可通过 `systemctl --user` 查看。unit 的内存峰值可通过
`systemctl --user show openwrt-r2s-build -p MemoryPeak` 查看。

## 不使用实机检查结果

一条命令完成全部检查（需要 `u-boot-tools`（dumpimage）、
`device-tree-compiler`（fdtdump）、`e2fsprogs`（debugfs——位于 `/sbin`）、
`squashfs-tools`、`python3`；仅当 boot 分区为 FAT 时才需要 `mtools`）：

```sh
build/verify_image.sh                # 使用 build/out/ 中的最新镜像
tests/validate_image.sh              # 验收检查（任务卡 S5），同样使用最新镜像
tests/validate_image-negative.sh     # 验证器的阴性对照：缺少软件包文件的变异镜像
```

`tests/validate_image.sh` 是针对同一镜像的第二组“验收”检查
（任务卡 S5）：squashfs+overlay 布局（根文件系统只读，squashfs 之后
留有 `rootfs_data` 空间——`/etc/config` 的可写层）、全部 overlay 文件
及其权限模式的逐字节一致性、30 个必需文件是否存在；这些文件不是来自
`files/`，而是来自软件包（`ppp` 的 conffile、处理程序
`lib/netifd/proto/ppp.sh`、`pppd`、中继守护进程和 init、LuCI 插件文件、
带固件的 WiFi 栈、`nft`、`dnsmasq`、网络服务）——没有它们，各任务卡的功能
无法启动，而在修复 К1 之前，完全无法发现这些文件丢失；解析镜像中的
UCI 文件（语法 + 语义检查）、使用 `busybox ash -n` 检查所有脚本的语法、
`/etc` 中不存在 world-writable 文件、manifest 中的关键软件包、DTB
（`dr_mode`）以及 overlay 工具（`fstools`/`uci`/`firstboot`）。
实机验收见 `docs/zh-CN/flashing.md`（刷写与首次启动）和
`docs/zh-CN/acceptance.md`（技术规格检查清单）。

`tests/validate_image-negative.sh` 证明验证器确实在发挥作用：它构建一个
变异镜像（从镜像 rootfs 中删除一个必需文件，并使用相同的分区表重新构建
squashfs/磁盘，而不重新构建 OpenWrt），并要求验证器恰好在这项检查上
以红色状态 exit 1 失败。阴性对照的基准镜像和运行日志保存在
`build/out/neg/` 中。

脚本解压镜像（gzip 流 + 尾部 `append-metadata`），根据内容识别分区
（boot——带 `kernel` 标签的 ext4，rootfs——squashfs），提取 FIT
（`kernel.img`）并从中导出 DTB，检查
`usb@ff580000.dr_mode = "peripheral"`（即 `usb20_otg`）以及 USB3
（`usb@ff600000`）仍保持 `host`；将 rootfs 内的 overlay 文件与仓库中的
`files/` 逐字节并按权限模式核对（`files/` 中的每个文件都必须列入
`OVL`，否则为 FAIL）——特别是 `etc/init.d/usbgadget` 必须为
`0755`，并且符号链接 `etc/rc.d/S19usbgadget`/`K90usbgadget` 必须存在，
否则 procd 无法启动 gadget（`execlp` 对 0644 文件返回 EACCES）；检查 gadget
模块（rndis/ecm/ncm/acm、libcomposite、dwc2、configfs、udc-core）和 LuCI；
检查任务卡 S4 的栈——WiFi/存储模块（`mt7601u.ko`、`rtl8xxxu.ko`、
`ath9k_htc.ko`、`cfg80211.ko`、`mac80211.ko`、`usb-storage.ko`、`vfat.ko`）、
固件（`mediatek/mt7601u.bin`、`ath9k_htc/htc_9271-1.4.0.fw`、
`rtlwifi/rtl8188eufw.bin`、`rtlwifi/rtl8192eu_nic.bin`）、`wpad`、`/sbin/wifi`、
`iw`、子系统的标准脚本 `hotplug.d/ieee80211/10-wifi-detect`（创建
radio 配置节）和 `hotplug.d/block/10-mount`（fstab 自动挂载；子系统目录
由我们的 overlay 创建，见 `docs/zh-CN/wifi-reset.md` §3），以及镜像中
**不存在** `/etc/config/wireless`（radio 配置在适配器出现时生成）；
最后使用标准 `fwtool` 核对镜像元数据。以下是相同操作的手动执行方式。

### 1. DTS 补丁确实包含在镜像中

sysupgrade 镜像是经 gzip 压缩的磁盘镜像（MBR），而不是 tar；gzip 流之后
还有 OpenWrt 元数据（fwimage 尾部 `FWx0`），因此 `gzip` 会报告
“trailing garbage”——这是正常现象。分区：1——带 `kernel` 标签的 ext4
（其中 `kernel.img` = 包含内核和 DTB 的 FIT，以及 `boot.scr`），2——squashfs
（rootfs）。两者在 MBR 中均标记为类型 `0x83`
（`scripts/gen_image_generic.sh`）：必须根据内容识别分区。检查方法：

```sh
gunzip -k build/out/openwrt-*-nanopi-r2s-squashfs-sysupgrade.img.gz
# 1) 分区的 LBA/大小：sfdisk -d <img> 或解析 MBR（从第 446 字节开始的记录，
#    LBA 位于偏移 8，大小位于偏移 12）——根据分区签名查看文件系统
# 2) boot 分区（ext4，标签为 "kernel"）→ FIT；usb0/…——见 debugfs
dd if=<img> of=boot.part bs=512 skip=<LBA> count=<SECTORS>
/sbin/debugfs -R "ls -l /" boot.part          # kernel.img, boot.scr
/sbin/debugfs -R "dump /kernel.img fit.bin" boot.part
dumpimage -l fit.bin                          # FIT: kernel-1 + fdt-1
dumpimage -T flat_dt -p 1 -o r2s.dtb fit.bin  # fdt-1（根据清单核对编号）
fdtdump r2s.dtb > r2s.dts                     # 写入文件：在 pipefail 下，于 fdtdump 管道中使用 grep -q
                                              # 会产生误报 FAIL（SIGPIPE）
grep -A6 "usb@ff580000" r2s.dts               # 预期 dr_mode = "peripheral"
```

设备标签（`usb20_otg`）不会保留在 dtb 中——节点按地址寻址：
`usb@ff580000`（R2S 上的 DWC2 OTG），`usb@ff600000`——`usbdrd3`（USB3，
必须保持 `host`）。

预期片段：

```
usb@ff580000 {
    compatible = "rockchip,rk3328-usb", "rockchip,rk3066-usb", "snps,dwc2";
    reg = <0x00000000 0xff580000 0x00000000 0x00040000>;
    ...
    dr_mode = "peripheral";
};
```

### 2. Overlay 文件（UCI/shell）有效

```sh
python3 build/validate_overlay.py files/etc/config   # UCI 静态解析
sh -n files/etc/init.d/usbgadget                     # init 脚本语法
```

脚本不仅检查语法，还检查语义：mgmt 地址、usb0 的网桥成员关系、
DHCP 池 10.67.0.2–50、router 选项、wan/lan 上禁用的 DHCP、mgmt 区域规则
（22/80/443/DHCP）、forward=REJECT、默认 `usb_mode`。

### 3. 镜像的软件包组成

镜像不是 tar，而是经 gzip 压缩的磁盘镜像（见第 1 点），因此要解压的是
分区，而不是归档：

```sh
gunzip -k build/out/openwrt-*-sysupgrade.img.gz
sudo losetup -Pf --show openwrt-*-sysupgrade.img   # /dev/loopNp1 (boot, ext4), p2 (rootfs)
unsquashfs -l /dev/loopNp2 | grep -E 'usb_f_(rndis|ecm|ncm|acm)|libcomposite|dwc2|luci'
```

（需要 `squashfs-tools` 软件包；`build/verify_image.sh` 已会执行所有这些操作。）

镜像中的 PPPoE 中继软件包（任务卡 S6/S9）：`rp-pppoe-common`（安装
`/etc/config/pppoe`）、`rp-pppoe-relay`（`/usr/sbin/pppoe-relay` +
`/etc/init.d/pppoe-relay`，START=50）。中继过滤器不需要单独的 kmod：
ACL（bridge 族，`CONFIG_NF_TABLES_BRIDGE`）和 WAN 单向过滤器
（netdev 族 + ingress 钩子，`CONFIG_NF_TABLES_NETDEV`、
`CONFIG_NETFILTER_INGRESS`）均已编译进 `nf_tables.ko`
（`net/netfilter/nft_chain_filter.o`），而该模块由 `kmod-nft-core` 安装。
`build/verify_image.sh` 会执行这些检查（manifest 中的软件包、rootfs 中的
`nf_tables.ko`、镜像中的 `relay` 配置节默认禁用）；过滤器行为由
`tests/relay-netns-test.sh` 和 `tests/relay-wan-netns-test.sh` 在实际运行的内核上检查。

### 4. Overlay 文件的权限模式与 `rc.d` 符号链接

`rsync -a` 会将 `files/` 的权限模式保留到 rootfs，但此前测试框架只核对
内容——因此 init 脚本不可执行的镜像也会通过并显示“全部正常”。procd 启动时
通过 `execlp` 调用 `/etc/rc.d/S19usbgadget`，而 `0644` 文件会导致
`EACCES`（即使没有 `+x`，构建也会创建 `rc.d` 符号链接——因为它通过
`bash` 调用 `rc.common enable`，所以构建不会发现此错误）：

```sh
dd if=disk.img of=root.sqfs bs=512 skip=<LBA rootfs> count=<大小>
unsquashfs -ll root.sqfs | grep -E 'usbgadget|firewall.user'
#   -rwxr-xr-x root/root  10390 ... squashfs-root/etc/init.d/usbgadget
#   lrwxrwxrwx root/root     19 ... squashfs-root/etc/rc.d/S19usbgadget -> ../init.d/usbgadget
unsquashfs -q -d out root.sqfs etc/init.d/usbgadget
stat -c '%a %n' out/etc/init.d/usbgadget      # 预期为 755
```

overlay 配置文件的权限模式为 `644`（与 `files/` 一致），不需要 `+x`：
`uci-defaults` 由标准 `uci_apply_defaults` 通过 source 读取，配置文件由
`uci` 解析。

## 镜像中包含的内容（overlay `files/`）

| 文件 | 用途 |
|---|---|
| `etc/config/network` | `br-mgmt` = 管理网桥（usb0 端口），mgmt 10.67.0.1/24；wan=eth0，lan=br-lan（eth1 端口），均无地址 |
| `etc/config/dhcp` | dnsmasq：`mgmt` 实例（br-mgmt，池 10.67.0.2–50，router 选项 10.67.0.1）和 `clients` 实例（客户端网桥，仅 DHCP，任务卡 S2） |
| `etc/config/firewall` | mgmt 区域：入站仅允许 22/80/443/DHCP，forward REJECT；wan/lan 区域——入站 REJECT，无 NAT；用于客户端流量的 `forward lan→wan` |
| `etc/config/dropbear` | SSH 仅监听 mgmt 接口 |
| `etc/config/uhttpd` | LuCI 位于 10.67.0.1:80 和 :443（自签名证书） |
| `etc/config/pppoe-bridge` | 网桥配置模式（任务卡 S2 + 补充 + S6/S9/S13）：`settings`（包括 `addr_mode`——默认 `net30`、`redial_*`、`lcp_echo_*`）、`relay` 配置节（LAN↔WAN 的 PPPoE 中继；默认 `enabled '0'`）、空的 session[]/binding[]；示例为 `etc/pppoe-bridge.example` |
| `etc/dnsmasq.clients.conf` | 客户端网段 DHCP 的静态部分：`dhcp-ignore=#known`（带 MTU 的选项 26 由引擎生成） |
| `etc/init.d/usbgadget` | USB gadget 的构建配置（START=19）：ACM + Ethernet 功能、绑定到 UDC、将 usb0 添加到 br-mgmt；持续监控（任务卡 S14）：重新枚举后将 usb0 返回网桥、carrier 丢失时重新 bind UDC、重启 ttyGS0 上的 login |
| `etc/init.d/pppoe-bridge` | S2 引擎（START=18）：将会话展开到 network/firewall 区域、应用到已启动的会话、status/stop；也在此将 `relay` 配置节展开到 `/etc/config/pppoe`，设置其过滤器（WAN netdev-ingress 单向过滤器和客户端网桥 ACL）以及 fail-closed（任务卡 S6/S9） |
| `etc/hotplug.d/iface/99-pppoe-bridge` | S2 PPPoE 会话事件（ifup/ifupdate/ifdown/ifup-failed/free）：规则、地址、DHCP 分配、ARP、MSS-clamp、是否重新拨号的决定；wan/lan 事件还会使中继恢复配置，并在端口 MAC 改变时重新设置 WAN 单向过滤器（任务卡 S6/S9） |
| `etc/hotplug.d/ieee80211/99-pppoe-bridge-ap` | USB-WiFi 适配器出现：在 mgmt 网络中启动开放接入点 `PPPoEBridge<MAC>`（任务卡 S4） |
| `etc/hotplug.d/block/99-factory-reset` | 根目录含 `FACTORY_RESET` 文件的 USB 存储设备出现：恢复出厂设置（任务卡 S4） |
| `etc/init.d/factoryreset-usb` | 启动时扫描存储设备（START=99），以及 `status`——仅报告而不执行重置（任务卡 S4） |
| `usr/lib/pppoe-bridge/wifi-ap.sh` | WiFi-AP 自动启动逻辑（hotplug 和主机测试共用） |
| `usr/lib/pppoe-bridge/factory-reset.sh` | 通过 U 盘恢复出厂设置的逻辑（hotplug、init.d 和主机测试共用） |
| `usr/lib/pppoe-bridge/common.sh` | S2 引擎逻辑（init.d、hotplug 和主机测试共用）+ S6/S9 中继函数（`pb_relay_*`，包括 WAN 单向过滤器函数 `pb_relay_wan_guard_*`） |
| `etc/uci-defaults/70-pppoe-bridge-s1` | 首次启动：从 SD 卡 CID 生成 wan/lan MAC、hostname、时区 |
| `etc/uci-defaults/80-pppoe-bridge` | S2 首次启动：在 netifd 启动前将已启用的会话展开到 network |
| `etc/firewall.user` | fw4 扩展点（`etc/config/firewall` 中的 `include`）；没有标准规则——区域和规则位于 UCI 中 |
| `etc/pppoe-bridge.example` | `pppoe-bridge` 的完整示例（两个会话 + 两个按 MAC 绑定的客户端；中继显示为禁用） |

S2 的工作机制（半桥：从 ppp 移除公网 IP、将 `<IP/24>.1` 配置到客户端
网桥、按 source-IP 进行 policy-routing、按 MAC 进行 DHCP 分配）见
`docs/zh-CN/pppoe-engine.md`。主机检查：`tests/pppoe-engine-test.sh`
（基于 mock 的逻辑检查）和 `tests/dhcp-netns-test.sh`（netns 中真实的
dnsmasq + udhcpc，需要 root）。

S4 软件包（WiFi-AP + 通过 U 盘恢复出厂设置）位于 `build/config.seed`：
`kmod-mt7601u`（+`mt7601u-firmware`）、`kmod-rtl8xxxu`（+`rtl8188eu-firmware`、
`rtl8192eu-firmware`）、`kmod-ath9k-htc`（+`ath9k-htc-firmware`）、`wpad-mini`
（+作为依赖项的 `wifi-scripts`、`iw`、`wireless-regdb`、`hostapd-common`）、
`kmod-usb-storage`、`kmod-fs-vfat`、`block-mount`。PPPoE 中继软件包（任务卡
S6）也在其中：`rp-pppoe-common`（安装 `/etc/config/pppoe`）和 `rp-pppoe-relay`
（`/usr/sbin/pppoe-relay`、`/etc/init.d/pppoe-relay`）。不安装
`kmod-usb2`（EHCI）：RK3328 没有 EHCI 控制器（USB2 已内置在目标内核中）。
行为、检查和支持的芯片列表见 `docs/zh-CN/wifi-reset.md`。

DTS 补丁：`build/patches/900-arm64-dts-rockchip-nanopi-r2s-usb20-otg-peripheral.patch`
（`usb20_otg.dr_mode: "host" → "peripheral"`——没有它，`/sys/class/udc` 为空，
configfs-gadget 无法启动）。

## 设备上的首次启动

1. 将镜像写入 SD 卡（`gunzip` 后使用 `dd if=...img.gz`，或者从已安装的
   OpenWrt 使用 `sysupgrade -n`）。
2. 将 MicroUSB/USB-C 连接到 PC（USB 3.x 端口——供电预算为 4.5 W；
   USB 2.0 仅提供 2.5 W，负载下不够，见研究文档第 1.5 点）。
3. 几秒后，PC 上会出现**两个**设备：
   - `/dev/ttyACM0`（或 COM 端口）——设备控制台。使用任意终端打开
     （115200/任意速率，CDC-ACM），获得 root shell。
     默认 root 密码为**空**——这是 OpenWrt 的设计（`ttylogin=0`）；
   - Ethernet 适配器（Windows 中为 RNDIS，Linux/macOS 中为 ECM/NCM），
     dnsmasq 会为其分配 10.67.0.2。
4. 首先设置密码：`passwd`（此后 SSH 和 LuCI 才能使用）。
5. Web：<http://10.67.0.1/>（以及 https://10.67.0.1/），SSH：`ssh root@10.67.0.1`。
6. 更改 USB 模拟类别（Windows/Linux）：
   `uci set pppoe-bridge.settings.usb_mode='ecm'; uci commit; /etc/init.d/usbgadget restart`，
   然后重新连接线缆。也可使用 `usb_serial '0'`——gadget 仅提供
   Ethernet 功能（无控制台）。

在设备上用一条命令检查：

```sh
/etc/init.d/usbgadget status
# usb_mode:     rndis (функция: rndis)
# usb_serial:   1
# UDC:          ff580000.usb
# привязан к:   ff580000.usb
# netdev usb0:  <mac>
# мост br-mgmt: usb0
# надзор:       pid 1234, цикл 5 с
```

## 任务卡 S1 的边界

PPPoE 引擎（会话、MAC 绑定、half-bridge）、LuCI 插件 `pppoe-bridge`、
USB 适配器上的 WiFi-AP 和通过 U 盘恢复出厂设置属于独立任务卡（S2–S4）；
镜像的最终构建和验收属于 S5。在此镜像中，`session[]`/`binding[]`
为空，流量不会通过设备路由。
