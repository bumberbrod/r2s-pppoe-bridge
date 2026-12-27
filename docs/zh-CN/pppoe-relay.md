# PPPoE pass-through（LAN↔WAN 中继）——任务卡 S6 和 S9

[English](../pppoe-relay.md) | [Русский](../ru/pppoe-relay.md) | **简体中文**

LAN 端口（端口 2，`br-lan`）后的客户端与运营商建立**自己的** PPPoE 会话——
与设备自身的会话（任务卡 S2）并行。中继在 L2 上于客户端网桥和运营商端口之间
转发 PPPoE 帧；它不需要 NAT、地址或路由。

**默认禁用中继**（`relay.enabled=0`）——任务卡 S9。促成这一决定的是
15.10.2026 的实机验收：启用中继时，共享 WAN 网段上的另一个 PPPoE 客户端
无法连接，而禁用中继后，只有重启该客户端才恢复（看起来像是 BRAS 上
一个没有收到 PADT 的滞留会话）。当时未能证明原因，我们也不将其归咎于
守护进程——但共享网段上的安全共存要求仍然保留：**启用中继时，仅处理
由 LAN 发起的会话，不影响运营商端口上的其他 PPPoE**。这由 WAN 单向过滤器
（§7）保证——没有它，中继完全不会启动（fail-closed）。

## 1. 机制：rp-pppoe 软件包中的 pppoe-relay（不是网桥，也不是 ebtables）

选择**标准守护进程 `pppoe-relay`**（来自 `feeds/packages` 的
`rp-pppoe-relay` 软件包，`net/rp-pppoe`，上游 rp-pppoe 4.0）——
RFC 2516 的 relay agent：一个用户空间守护进程，在两个设备上持有
AF_PACKET 套接字，并在它们之间转发 discovery（`0x8863`）和
session 帧（`0x8864`）。引擎（S2）只负责展开配置和管理服务；
守护进程本身由软件包的 procd 脚本（`/etc/init.d/pppoe-relay`）启动。

**为什么不使用带 ethertype 过滤器的 `br-lan` + `eth0` 网桥。**“桥接
WAN 和 LAN，仅允许 `0x8863/0x8864` 通过”的方案被否决：

1. 它会将运营商的 L2 域与客户端网段合并。S2 客户端网段是一个 L3 孤岛：
   设备在 `br-lan` 上占用会话地址派生的 `<IP/24>.1`，在其上运行 dnsmasq
   `clients` 实例，并维护静态 ARP 和 `proxy_arp`。在与运营商共享的域中，
   这些机制会与其他节点在同一 /24 中使用的 ARP/地址发生冲突；
2. MAC 地址：网桥端口和网桥会获得一个共同的 MAC（端口加入网桥时，
   内核会将网桥地址复制到端口）——对运营商和 LAN 来说，它们都是同一个
   站点，这会破坏两个方向上的 MAC 绑定；
3. ethertype 过滤器本身必须基于 bridge-netfilter 构建，而镜像中没有
   bridge-netfilter，并且它只能与内核选项一起启用（构建中未选择
   `kmod-br-netfilter`/ebtables），也就是说，需要额外的 kmod 并重建
   `br-lan`（`br-lan` 包含端口 `eth1`；同一端口不能再加入第二个网桥，
   因此需要重做 S1/S2 的 `/etc/config/network`——超出任务卡范围）。

**为什么中继能与我们的 pppd 共存（分析 `src/relay.c` 4.0）。**我们的
S2 会话和中继在同一个 `eth0` 上运行；已通过源码确认二者不会相互干扰：

| 帧 | 中继的处理 |
|---|---|
| 我们的 PADI/PADR（我们是 BRAS 的“客户端”，从 `eth0` 以 broadcast/unicast 发出） | 接口 `eth0` 被标记为服务器侧（`-S`，`clientOK=0`）→ 帧被丢弃并记录到 syslog（`PADI packet ... not permitted`），不会向网络发送任何内容 |
| BRAS 发给我们 pppd 的 PADO/PADS | 没有 `Relay-Session-Id` 标签 → 帧被丢弃（中继只会在自己的 PADI/PADR 中添加此标签） |
| BRAS 发给我们 pppd 的 session 帧 `0x8864` | 中继哈希表中没有（MAC AC，session-id）对 → 静默丢弃；源码中以注释“Someone could be running the client and the relay on the same box”说明这一点 |
| 来自 LAN 的客户端帧 | 中继添加 `Relay-Session-Id` 标签（ifIndex + 客户端 MAC），将源 MAC 替换为设备 MAC，并维护自己的 session-id 范围：对 BRAS 来说，客户端会话看起来是设备 MAC 的会话（客户端 MAC 位于标签内，§6.1）；对客户端来说，AC 则表现为网桥的 MAC |

该机制的代价（这是限制，而不是缺陷）是中继并非透明网桥：见 §6。

对 S2 唯一的副作用是，每次我们自己的会话拨号时，syslog 中都会出现
`PADI packet ... not permitted` /
`PADO packet ... does not have Relay-Session-Id tag` 行。它们不影响帧的处理。

## 2. 配置

`/etc/config/pppoe-bridge` 中的配置节（**默认禁用**，任务卡 S9）。在
LuCI 中对应“PPPoE 透传”选项卡（任务卡 S11）：`enabled` 复选框和客户端
`mac` 列表；此处不编辑 `wan_if`/`lan_if`/`maxsessions`/`timeout`——
端口继承自 `settings`，会话上限和超时保留引擎默认值（仍可在 UCI 中编辑）：

```
config relay 'relay'
	option enabled '0'          # '1'——启用中继（出厂默认：禁用）
	option wan_if 'eth0'        # 运营商端口（默认：settings.wan_device）
	option lan_if 'br-lan'      # 客户端网桥（默认：settings.lan_device）
	option maxsessions '64'     # 中继会话上限，1..65534
	option timeout '600'        # 会话空闲时间，秒：30..86400
	# list mac '02:00:00:00:00:05'   # 为空 = LAN 的所有客户端
```

引擎本身也默认禁用（`PB_DEF_RELAY_ENABLED=0`）：删除该选项的操作员
不应因此得到已启用的中继。显式值优先于默认值——
`enabled 'yes'/'true'/'on'/除 0/no/false/off 之外的任何值` 都会启用中继
（`config_get_bool` 语义）。

引擎执行的操作：

* `boot`（S18，`/etc/init.d/pppoe-bridge`）——读取配置节，**生成**
  `/etc/config/pppoe`（软件包的标准模式）并**设置过滤器**（§4、§7）：

  ```
  config pppoe_relay 'relay'
  	option pbridge '1'                # 引擎标记（不改动其他配置节）
  	option enabled '1'
  	option maxsessions '64'
  	option timeout '600'
  	list server_interface 'wan'       # eth0 的 netifd 接口名称
  	list client_interface 'lan'       # br-lan 的 netifd 接口名称
  ```

  配置节严格单向：服务器侧为运营商端口，客户端侧为客户端网桥。生成器中
  没有也不应有 `both_interfaces` 模式（守护进程 `-B`，即“从两侧接受
  客户端”）：它会使中继再次变为对称。测试 R17
  （`tests/relay-test.sh`）负责检查这一点。

  标准 init 脚本通过 `network_get_physdev device <接口>` 获取设备，
  因此不能直接传给它裸 `eth0`——引擎根据 `/etc/config/network` 将设备
  解析为 netifd 接口名称（函数 `pb_iface_for_dev`）。如果解析失败
  （任何接口都没有该设备），则不会创建配置节，并会向 syslog 写入原因——
  否则标准脚本会静默跳过该配置节。如果无法设置 WAN 单向过滤器或 ACL，
  配置节会被移除——标准 init（S50）随后完全不会启动守护进程（§4、§7）。
  `boot` 本身不启动服务：设备只会在 S20 之后出现，启动由 S50 和 hotplug
  负责。
* `start`/`reload`/`apply`——应用配置：设置过滤器（先 WAN 单向过滤器，
  再 ACL——确保中继任何时候都不会在无限制的情况下运行），仅在实例
  命令行发生变化时重启服务（procd 自行比较实例），并在服务未运行时启动它。
  在 fail-closed 模式下，任何过滤器失败都会通过 `apply` 的返回码（1）
  体现，`start`/`reload` 返回 0——S2 引擎必须完整执行，原因会写入 syslog。
* `stop`——停止服务并移除两个过滤器。
* hotplug（`99-pppoe-bridge`）——如果网络重新创建了中继端口所属的接口
  （`wan`/`lan`），则执行相同的应用流程：中继套接字绑定到设备，设备被
  重新创建后必须重新启动中继（同时，如果端口 MAC 已更改，还要重新设置
  WAN 单向过滤器）。

启动顺序：S18——生成配置**并设置两个过滤器**（先 §7 的 WAN 单向过滤器，
再 §4 的 ACL），S20——`network`（出现 `eth0` 和 `br-lan`），S50——
`pppoe-relay` 本身（procd，`respawn`），因此守护进程启动时设备已经存在，
过滤器也已设置。否则，在 S50 与第一个 lan/wan 事件之间会留下一个守护进程
无限制运行的窗口；如果过滤器设置失败，配置节会被移除，S50 不会启动
守护进程（§4、§7）。中继会处于启用状态——但前提是操作员启用了它：
默认 `relay.enabled=0`（任务卡 S9）。

## 3. 参数 `maxsessions` 和 `timeout`

* `maxsessions`（pppoe-relay `-n`）：同时中继的会话数上限；达到上限时，
  中继向客户端返回带错误的 PADS。默认值 64——设备具有 1 GB RAM，客户端
  端口连接一个网段；守护进程本身为每个会话分配约 150 字节，因此 64 留有
  充足余量。
* `timeout`（`-i`）：会话空闲时间，超时后中继向两侧发送 PADT 并关闭会话。
  范围 30..86400，默认 600（与上游相同）。**不支持值 0**：在 4.0 中它
  确实表示“无超时”——当 `IdleTimeout = 0` 时不会设置闹钟
  （`if (IdleTimeout) alarm(1)`，`relay.c:337`），`Epoch` 不会增长，
  清理函数也不会被调用（`if (IdleTimeout) cleanSessions()`，
  `relay.c:787`），也就是说，会话表完全不会被清理。未发送 PADT 就消失的
  客户端（拔出的线缆、关闭的路由器）会累积到 `maxsessions`，之后中继会
  向新客户端返回带错误的 PADS——平白造成自我 DoS。因此，零会被替换为
  默认值并记录日志。

## 4. ACL：允许的客户端列表（`list mac`）

空列表（默认）——中继服务 LAN 端口的所有客户端。如果指定了列表，来自
其他 MAC 的 PPPoE 帧不得到达中继。客户端帧发往客户端网桥的 MAC，即由内核
**本地**交付——中继的 AF_PACKET 套接字读取的正是这些帧。nftables bridge
族的 `input` 链在本地交付之前执行（`net/bridge/br_input.c`：
`br_pass_frame_up` → `NF_BR_LOCAL_IN`），因此引擎设置下表：

```
table bridge pppoe_relay_acl {
	chain input {
		type filter hook input priority filter; policy accept;
		ether type { 0x8863, 0x8864 } ether saddr != { <允许的 MAC> } drop
	}
}
```

* 该规则既不影响网桥端口之间的帧转发（`forward`），也不影响其他
  ethertype——已在实际运行的 6.12 内核上验证（`tests/relay-netns-test.sh`，
  20 项检查：其他 MAC 的 unicast/broadcast 帧和两种 ethertype 均在到达
  本地套接字之前被过滤，允许的 MAC 可以通过，IPv4 不受影响，重复应用
  batch 不会累积规则，损坏的事务会整体回滚）；
* 作用范围是设备上**任何**网桥的本地交付（规则中没有 `iifname`：
  在 bridge 族的 `input` 钩子中，输入设备是网桥端口，而不是网桥本身，
  因此绑定到网桥名称会很脆弱）。实际上，这意味着列表之外 MAC 的 PPPoE 帧
  也无法到达 mgmt 网桥上的本地套接字——那里没有中继，因此该行为无害；
  不限制 LAN 内客户端之间的 PPPoE 帧转发；
* 表仅在列表非空时存在；列表为空时会被移除；
* 重复应用使用**一个 `nft -f` 事务**：声明表和链、执行 `flush chain`
  并添加规则。因此，既不存在“表已删除而规则尚未插入”的窗口（工作路径中
  根本不会删除表），也不会出现重复规则；失败的 batch 不会改变内核状态——
  原 ACL 继续生效（已在实际运行的 nft 上验证，`tests/relay-netns-test.sh`）。
  单独的 `delete table` 只用于“中继已禁用”、“列表为空”以及完全停止引擎
  （`/etc/init.d/pppoe-bridge stop`）的状态；
* 不需要单独的 kmod：bridge 族支持编译在 `nf_tables.ko` 内
  （`net/netfilter/nft_chain_filter.o`，`CONFIG_NF_TABLES_BRIDGE`），而镜像中
  已有此模块——由 `kmod-nft-core` 安装（`firewall4` 的依赖项）。
  `build/verify_image.sh` 会检查 rootfs 中是否存在 `nf_tables.ko`；
* **fail-closed**：如果无法设置两个过滤器中的任何一个（没有 `nft`、
  内核不支持 bridge 或 netdev 族、运营商端口没有 MAC），引擎会将此写入
  syslog，从 `/etc/config/pppoe` 中**移除配置节**（软件包的标准 init S50
  随后不会启动守护进程），并且**不启动**中继：宁可不为任何人中继，也不为
  所有人中继或影响其他流量。该机制在启动时（S18，S50 之前）就会触发，
  而不只是在第一个网络事件时；此时 `/etc/init.d/pppoe-bridge apply`
  返回 1——可通过返回码发现失败。应用顺序为先 WAN 单向过滤器（§7），
  再 ACL，最后服务，以确保中继任何时候都不会无限制运行（测试 R16
  在 `tests/relay-test.sh` 中检查该顺序）。

## 5. 实机验收（检查清单）

在设备上（通过管理端口 SSH，`10.67.0.1`）：

```sh
# 0. 启用中继（默认禁用，任务卡 S9）：
uci set pppoe-bridge.relay.enabled='1'; uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload

# 1. 配置已展开，服务正在运行：
uci show pppoe                                   # config pppoe_relay 'relay' + 接口
/etc/init.d/pppoe-relay running                  # running
ubus call service list '{"name":"pppoe-relay"}'  # 命令行 pppoe-relay -F -S eth0 -C br-lan ...
/etc/init.d/pppoe-bridge status                  # 中继相关行：已启用、接口、ACL、WAN 单向过滤器

# 1а. WAN 单向过滤器已设置，并使用当前端口 MAC：
nft list table netdev pppoe_relay_wan            # ether type { 0x8863, 0x8864 } ether daddr != <MAC> drop
cat /sys/class/net/eth0/address                  # 规则中的 MAC 必须与此一致
#   不一致（例如网络尚未应用 /etc/config/network 中的 macaddr）——
#   更新：/etc/init.d/pppoe-bridge apply（hotplug 在 ifup wan 时也执行相同操作）

# 2. 两个端口上均可看到中继帧（LAN 端口后的客户端拨号）：
tcpdump -i br-lan -e -n 'ether proto 0x8863 or ether proto 0x8864'
tcpdump -i eth0   -e -n 'ether proto 0x8863 or ether proto 0x8864'
#   预期：br-lan 上的 PADI（broadcast）→ eth0 上带 Relay-Session-Id 标签的 PADI
#            → PADO/PADS 返回 br-lan，随后 session 0x8864 双向传输

# 2а. 我们的中继看不到网段上其他节点的 PPPoE（任务卡 S9）：
tcpdump -i eth0 -e -n 'ether proto 0x8863 or ether proto 0x8864'
#   抓包工具能看到其他客户端（在网段中）的帧，但它们不会到达守护进程：
#   nft -a list table netdev pppoe_relay_wan 仅显示我们自己的帧的计数器；
#   logread 中没有中继关于其他 MAC 的行。中继运行时，网段上的其他客户端
#   必须能够建立自己的会话（实验室场景——§7）。

# 3. 我们自己的 S2 会话未受影响：
ifstatus wan1 | grep -E '"up"|"address"'
ip -4 rule show                                  # 2000+N 规则存在
logread | grep pppoe-bridge                      # 没有中继错误

# 4. ACL（如果指定了 list mac）：
nft list table bridge pppoe_relay_acl             # 规则 ether saddr != { ... } drop
#   对照：列表之外的客户端拨号——PADI 不应出现在 eth0 上
#   （中继的会话日志不增长）。此时必须在网桥端口（eth1）或客户端侧抓包：
#   drop 发生在 bridge 族的 input 钩子中——在帧交给网桥本地栈之前——
#   因此 br-lan 上的 tcpdump 看不到被阻止的帧（已在 netns 中验证：
#   tests/relay-netns-test.sh）。br-lan 上可见允许 MAC 的帧和网桥端口之间转发的帧。

# 5. 禁用中继：
uci set pppoe-bridge.relay.enabled='0'; uci commit pppoe-bridge
/etc/init.d/pppoe-bridge reload
/etc/init.d/pppoe-relay running                   # inactive
nft list table bridge pppoe_relay_acl             # 表不存在
nft list table netdev pppoe_relay_wan             # 表不存在
```

环境限制：客户端会话由客户端自己的设备建立（带 PPPoE 的普通路由器/PC），
因此第 2 点的“实机”检查需要 LAN 端口后的第二个 PPPoE 客户端；没有运营商时
（实验室环境），可以在对端 PC 上启动 `pppoe-server`——中继不关心谁响应 PADI，
只要 AC 的响应带有 Relay-Session-Id 标签（rp-pppoe 支持该标签）。第 2а 点
还需要 WAN 网段上的另一个 PPPoE 客户端（例如，通过同一交换机连接的第二台
PPPoE PC）——中继启用时，其会话必须能够建立。

## 6. 限制与风险（已知并接受）

1. **中继不是透明网桥，但客户端 MAC 会通过标签发送给运营商。**中继将
   Ethernet 源地址替换为设备 MAC（`eth0`，`src/relay.c:1051-1054`），同时
   在每个 PADI/PADR 中添加 `Relay-Session-Id` 标签，其 payload 包含接口
   ifIndex 和客户端 Ethernet 地址（`src/relay.c:1030-1036`；长度
   `MY_RELAY_TAG_LEN = sizeof(int) + ETH_ALEN`，`relay.c:72`）。解析该标签的
   BRAS 能看到客户端 MAC（RFC 2516 允许 AC 使用 `Relay-Session-Id`），并可
   据此建立绑定；忽略该标签的 BRAS 只能看到设备 MAC。也就是说，“资费 ↔
   客户端 MAC”的绑定不再得到保证——它取决于运营商是否查看标签内部。
   客户端登录名和密码仍照常通过 PADR/CHAP 发送。“完全透明”的方案——
   带 ethertype 过滤器的网桥——已因 §1 所述原因被否决。
2. **客户端会话会消耗线路限额。**客户端会话和设备会话来自同一 MAC 和同一
   PPPoE 端口：如果运营商限制每个 MAC/线路的会话数，则它们共享该限额。
   上限由 `maxsessions` 限制。
3. **运营商的 L2 噪声不会进入 LAN**（不同于网桥）：中继只转发 PPPoE 帧：
   发往自身的帧，或广播 discovery 帧。客户端网桥上看不到运营商网段的
   DHCP/ARP/STP。
4. **预过滤仅按 MAC 进行**（§4）。在列表内，中继不区分登录名：任何允许的
   MAC 都可以使用任意登录名拨号。
5. **Idle-timeout**（§3）可能关闭“活跃但静默”的客户端会话：如果客户端
   超过 `timeout` 未发送 LCP echo 或数据，中继会移除会话。默认值 600 秒
   明显大于常见的 LCP echo 间隔（10–60 秒）。
6. **S2 拨号时的 syslog 记录**（§1 最后一段）属于噪声，不是错误。
7. **WAN 单向过滤器按“目的地址”而非“来源”过滤其他流量**（§7）：发往
   我们端口 MAC 的帧会到达守护进程（AC 的响应正是如此），并由其逻辑处理。
   如果网段上的其他节点直接向我们发送长度正确、且 `ifIndex` 指向我们客户端
   接口的 `Relay-Session-Id` 标签帧，中继会将此帧转发到 LAN（已在实验室验证，
   `tests/relay-wan-netns-test.sh`）。这已不属于“我们影响其他流量”，而是
   “其他节点直接联系我们”；只能通过修补守护进程（根据实际会话检查标签）
   来阻止——超出 S9 范围。
8. **BRAS 侧“滞留会话”的基础设施风险。**如果会话（我们的或客户端的）
   在没有 PADT 的情况下中断——拔出的线缆、断电、`kill` 守护进程——BRAS
   可能会按 MAC/登录名保留它，直到自身超时，从而无法从同一 MAC 重新拨号。
   这是外部设备的行为，不是我们的逻辑。15.10.2026 的事件看起来正是这种情况
   （见文档开头的说明）：禁用中继后，只有重启客户端才能连接。遇到“客户端
   无法连接”的投诉时，诊断方法是查看 BRAS 上按 MAC/登录名列出的会话表，
   而不能只查看我们的帧。

## 7. 单向性：运营商端口上的 WAN 单向过滤器（任务卡 S9）

**要求。**启用中继时，仅处理由 LAN 发起的会话，不影响共享 WAN 网段上的
其他 PPPoE（见文档开头的说明）。

**标准守护进程的问题。**`pppoe-relay` 本身不会转发来自运营商侧其他 MAC
的帧：角色检查（各接口的 `clientOK`/`acOK`）和目的地址检查会丢弃它们
（`relay.c:986, 1079, 1109, 1195, 1313, 1341`）。但是，**守护进程的
AF_PACKET 套接字能看到端口上的所有帧**，与目的地址无关：“不影响其他
PPPoE”这一属性依赖库的逻辑，而不是内核。一个必须单独封堵的路径示例：
其他节点的 PADO（或 PADS）带有 `Relay-Session-Id` 标签，其中 `ifIndex`
指向**我们的**客户端接口，它能通过 `relay.c:1145-1158` 的检查并被转发到
LAN——也就是说，其他节点的帧会到达我们的客户端。

**实验室（netns）中能够和无法复现的现象。**未能复现其他客户端故障。
主机上的一次性实验室试验（未纳入仓库，测试台为三个 netns，AF_PACKET 上的
BRAS 模拟器）：网段上的其他客户端在“正确”布局（`-S <端口> -C <网桥>`）、
颠倒布局（`-S <网桥> -C <端口>`）、运营商端口使用 `-B`，以及两侧都使用
`-B` 的情况下，都能建立自己的会话——四种变体均成功。这与 15.10.2026
事件原因未得到证明相一致（见文档开头的说明）。S9 中的 WAN 单向过滤器
不是“修复已证明的缺陷”，而是安全共存要求：它使单向性成为内核属性，
而不是守护进程角色检查的推论。

**WAN 单向过滤器的结构。**引擎在运营商端口上设置带 ingress 钩子的 netdev
族表（`pb_relay_wan_guard_apply`，表 `netdev pppoe_relay_wan`）：

```
table netdev pppoe_relay_wan {
	chain ingress {
		type filter hook ingress device "eth0" priority filter; policy accept;
		ether type { 0x8863, 0x8864 } ether daddr != { <端口 MAC>, <spoof MAC…> } drop
	}
}
```

“允许”集合包含端口 MAC 和所有 spoof 会话的 MAC（任务卡 S10：
`client_mac_mode=1`，`docs/zh-CN/pppoe-engine.md` §12）：它们的 PPPoE 帧发往
客户端 MAC，而不是端口 MAC，如果没有这些地址，启用中继会中断此类会话。
该集合根据同一个引擎计划（`pb_spoof_macs`）构建，并在每次应用中继时重建；
没有 spoof 会话时，规则保持原样——仅一个端口 MAC。

只有发往端口自身 MAC（或 spoof 客户端 MAC）的 discovery/session 帧才能
到达本地栈（守护进程套接字和引擎 pppd）——即 AC 对我们会话的响应（中继将
源 MAC 替换为端口 MAC，`relay.c:1052/1168/1284`）。其他 MAC 的
PADI/PADO/PADR/PADS 和 session 帧完全不会到达守护进程套接字——中继、pppd
以及设备上的任何其他组件都看不到它们。

为什么“按端口 MAC 允许”不会过滤掉我们自己的流量：引擎 pppd
（`ppp-2.5.2`，`pppd/plugins/pppoe/discovery.c:116`——“h_dest != myEth →
忽略”）和中继本身（`relay.c:882, 944, 1109, 1225, 1341`）都不会接受
目的地址为其他 MAC 的帧：AC 的响应总是发往此 MAC。

为什么使用 `ingress` 钩子，以及为什么它足够：内核在将帧交付给特定
ethertype 的套接字之前执行该钩子（`net/core/dev.c`：在解析 `ptype_base`
之前调用 `nf_ingress()`），因此守护进程的 AF_PACKET 套接字确实收不到该帧。
仍可对网段抓包：`tcpdump` 使用 `ETH_P_ALL` 监听，并在 WAN 单向过滤器之前
获得帧——这是有意设计（否则无法分析事件）。

镜像中完全没有 `egress` 环节（内核构建时未启用 `CONFIG_NETFILTER_EGRESS`，
`nf_register_net_hook` 会返回 `-EOPNOTSUPP`），而且也不需要它：中继的出站流
始终属于我们——`source` = 端口 MAC，netns 测试中的抓包会验证这一点。镜像中
已启用所需内核选项：`CONFIG_NETFILTER_INGRESS=y`、
`CONFIG_NF_TABLES_NETDEV=y`（已通过 `build_dir/.../linux-6.12.94/.config`
确认）。

**顺序与 fail-closed。**WAN 单向过滤器在 `pb_relay_apply` 和
`pb_relay_boot` 中设置，早于 ACL 和服务启动。如果无法设置 WAN 单向过滤器
（没有 `nft`、内核不支持 netdev 族），或运营商端口没有 MAC（设备尚不存在），
引擎会从 `/etc/config/pppoe` 中移除配置节，并且不启动中继——`apply`
返回 1，原因记录在 syslog（§4）。MAC 在应用时从 sysfs 获取；如果网络随后
更改端口 MAC（`option macaddr`），lan/wan hotplug 会重新设置规则
（`pb_relay_iface_event` → `pb_relay_apply`）——§5 第 1а 点的检查清单中有
“规则中的 MAC == 端口 MAC”检查。

**验证依据**（任务卡 S9，所有运行均在主机的 6.12 内核上）：

| 检查 | 内容 | 结果 |
|---|---|---|
| `tests/relay-test.sh`（mock） | WAN 单向过滤器 ruleset 生成（R15）、“WAN 单向过滤器 → ACL → 服务”顺序（R16）、配置节的单向角色及不存在 `both_interfaces`（R17）、WAN 单向过滤器失败和缺少 MAC 时的 fail-closed（R18）、默认禁用（R19）、通过单个事务重复应用（R20）、带 spoof-MAC 的集合及其重新生成（R21，任务卡 S10） | 147 项检查，0 项失败 |
| `tests/relay-wan-netns-test.sh`（实际运行的内核、真实 `nft`、真实守护进程） | 阴性对照：没有 WAN 单向过滤器时，按中继方式绑定的套接字**能看到**其他节点的 PADI/PADO/session 帧；有过滤器时看不到，而发往端口 MAC 的帧和 IPv4 可以通过；重复应用和移除；“WAN 网段上的其他客户端”场景使用真实 `pppoe-relay`：其会话和 LAN 后客户端的会话均能建立并交换数据；抓包显示网段上没有 `source` = LAN 客户端 MAC 的帧，所有带中继标签的 PADI 均从我们的端口 MAC 发出；步骤 8（S10）：集合中没有 spoof-MAC 时，BRAS 响应无法到达 macvlan，加入后可以到达，其他流量仍被过滤 | 45 项检查，0 项失败 |
| 同上，但没有守护进程二进制文件 | 场景部分跳过（SKIP），WAN 单向过滤器检查仍执行 | 33 项检查，0 项失败，1 SKIP |

场景使用的守护进程：`PB_RELAY_BIN=<路径>`（从源码构建，例如
`PB_RELAY_TARBALL=<rp-pppoe-4.0.tar.gz>`），否则使用 `PATH` 中的
`pppoe-relay`（主机系统的 `pppoe` 软件包）。

**WAN 单向过滤器并非形同虚设**（阴性对照，复制构建树 + 变异）：

| 变异 | 失败的检查 |
|---|---|
| WAN 单向过滤器规则中的 `drop` → `accept` | `relay-test` 2 FAIL，netns 套件 4 FAIL |
| 从 `pb_relay_apply` 中移除 WAN 单向过滤器调用 | `relay-test` 11 FAIL |
| 从 `pb_relay_boot`（S18）中移除 WAN 单向过滤器 | `relay-test` 4 FAIL |
| `PB_DEF_RELAY_ENABLED=1`（重新默认启用） | `relay-test` 2 FAIL |

**为什么不使用 ebtables/`-B`/自研 relay**（任务卡方案 2 和 3）：透明
L2 透传需要 WAN↔LAN 网桥——这会合并运营商 L2 域与客户端网段，并破坏
MAC 绑定（§1，早在 S6 就已否决）；基于 raw 套接字的自研 relay 则是在没有
收益的情况下重写安全敏感守护进程。WAN 单向过滤器（任务卡方案 1）保留
标准机制，并使单向性要求成为内核属性，而不是守护进程逻辑的属性。

## 8. 任务卡边界

S6 的范围包括机制、UCI 配置节、init.d/hotplug、防火墙行为（§4）和文档。
任务卡 S3 未描述 `relay` 配置节的 LuCI 表单——中继开关在任务卡 S11 中
出现：“PPPoE 透传”选项卡
（`luci-app-pppoe-bridge/htdocs/ru/luci-static/resources/view/pppoe-bridge/passthrough.js`，
docs/zh-CN/luci-plugin.md §2.3）编辑 `relay.enabled` 和 `relay.mac` 列表，
并通过 procd 触发器 `config.change` 由标准“Save & Apply”应用；
`wan_if`/`lan_if`/`maxsessions`/`timeout` 仍在 UCI 中编辑。S9 的范围包括
WAN 单向过滤器（§7）、默认“禁用”和测试；修补守护进程本身（封堵“直接
联系我们”的路径，§6 第 7 点）超出范围。

## 9. 已构建并验证的镜像

带中继的镜像（任务卡 S6，分支 `r2s-bridge/t_1fc908d6`）：

```
build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz
build/out/openwrt-25.12.5-r2s-pppoe-bridge-s6.img.gz   (同一构建，易读名称)
sha256 1182a4731fb2bb3d07b2a5048f3f68c4ec9a4dfe53163329a8c64608ff25798d
```

`build/verify_image.sh` 对其检查结果：**全部通过**。除标准项外，还检查了：
`/usr/sbin/pppoe-relay`（aarch64，0755）、`/etc/init.d/pppoe-relay`
（0755）和符号链接 `S50pppoe-relay`/`K50pppoe-relay`、`/etc/config/pppoe`
——没有活动配置节的软件包模板、`nf_tables.ko`（ACL 的 bridge 族）、
`etc/config/pppoe-bridge` 中默认启用的 `config relay` 配置节，以及构建
manifest 中的 `rp-pppoe-common`/`rp-pppoe-relay` 4.0-r2 软件包（144 个软件包）。

这是任务卡 S6 的历史镜像：其中 `relay` 配置节仍默认**启用**，并且没有
WAN 单向过滤器。任务卡 S9 之后的验证器预期相反（`option enabled '0'` +
WAN 单向过滤器），因此在此镜像上，`build/verify_image.sh` 会恰好因 S9 的
变更而失败——这是预期行为。当前镜像、sha256 和验证器运行结果见 S9 发布
任务卡。

中继逻辑已在主机上验证：`tests/relay-test.sh`——141 项检查（`uci`/`nft`/
服务 mock，R1–R20：配置节生成、ACL、WAN 单向过滤器、fail-closed、默认值），
`tests/relay-netns-test.sh`——在 netns 中实际运行的 6.12 内核上进行 20 项
检查（ACL 行为、单个 nft batch 的幂等性、损坏事务的回滚），
`tests/relay-wan-netns-test.sh`——28 项检查（单向性和使用真实守护进程的
“WAN 网段上的其他客户端”场景）。S2 引擎无回归：`tests/pppoe-engine-test.sh`
——256 项检查，0 项失败（与修改前相同的运行）。客户端网段 DHCP 测试
（`tests/dhcp-netns-test.sh`）要求主机上已构建 dnsmasq 2.93——本次运行未执行。
