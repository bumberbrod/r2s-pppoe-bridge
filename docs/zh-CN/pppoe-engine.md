# PPPoE→IP/DHCP 引擎（S2 任务卡）

[English](../pppoe-engine.md) | [Русский](../ru/pppoe-engine.md) | **简体中文**

LAN 端口后的客户端通过 DHCP **恰好获得其 PPPoE 会话的公网 IP**，
并使用该 IP 访问运营商网络，**不经过 NAT**。设备是一个“半桥”：从 ppp 接口移除
公网地址，在客户端网桥上占用 `<IP/24>.1`，按 MAC 绑定分配地址，并根据源 IP
路由客户端流量。采用了参考实现
`github.com/arcboxlabs/pppoe-half-bridge`（AGPL）的机制——**代码为自行编写**，出版物中
仅借鉴了原理（见 `docs/zh-CN/research/landscape.md` 第 3 节）。

配置决策见 `docs/zh-CN/decisions.md`（2–4 个会话，LAN 为交换机，
设备↔会话按 MAC 绑定，管理网段仅用于管理）。

PPPoE LAN↔WAN 中继（LAN 端口后的客户端与运营商建立**自己的**会话）
是同一 `eth0` 上的独立机制，见 S6/S9 任务卡：默认关闭；
启用后仅处理由 LAN 发起的会话（运营商端口上的 WAN 单向过滤器）——
`docs/zh-CN/pppoe-relay.md`。

WAN 上的客户端 MAC（S10 任务卡）：会话可以不使用端口的 MAC，而使用
所绑定客户端的 MAC——通过 `eth0` 上的 macvlan 接口 `pvmacN`；
按会话启用（`option client_mac_mode '1'`），默认关闭——见 §12。

## 1. 数据流

```
   运营商（BRAS）
        │  同一物理端口上的 N 个 PPPoE 会话（RFC 2516）
   ┌────┴───────────────────────────────────────────────┐
   │ eth0 → pppoe-wan1 (IP X1)   pppoe-wan2 (IP X2)     │
   │        │  addr flush：从 ppp 移除公网 IP            │
   │        │  ip rule from X1/32 → table 101           │
   │        │  ip rule from X2/32 → table 102           │
   │        │  （表中：default dev pppoe-wanN）          │
   │ br-lan ├── 客户端 1 的网关：块中的 /30 邻居          │
   │  (eth1)│   （net24 中为 X1/24.1）                   │
   │        ├── 客户端 2 的网关：块中的 /30 邻居          │
   └────────┴───────────────────────────────────────────┘
        │  交换机
     客户端 MAC_A（DHCP → X1：/30 掩码和邻居网关，运营商 DNS）
     客户端 MAC_B（DHCP → X2：/30 掩码和邻居网关，运营商 DNS）
```

* 客户端数据包（源地址 X1）进入路由表 101 → `default dev pppoe-wan1`。
* 返回流量到达 `pppoe-wan1`，但地址 X1 已在本地**移除** →
  内核采用客户端子网的 connected 路由（net30 中为 `X1/30`，net24 中为
  `X1.0/24`）→ 静态 ARP → 交付给客户端。两个方向均无 NAT
  （所有区域均为 `masq=0`）。
* 使用他人（未绑定）MAC 的客户端不会获得任何地址：客户端网段没有动态地址池，
  只有按 MAC 进行的静态分配。

## 2. 会话建立/拆除机制

事件由 netifd 提供：`/etc/hotplug.d/iface/99-pppoe-bridge`（变量
`ACTION` = ifup|ifdown|ifupdate|free，`INTERFACE` = 会话名称，`DEVICE` =
`pppoe-<名称>`；地址和 DNS 不通过环境传递——脚本通过
`ubus call network.interface.<名称> status` + `jsonfilter` 向 netifd 查询）。

在 `ifup`/`ifupdate` 时（`pb_session_up`）：

| # | 操作 | 命令 |
|---|---|---|
| 1 | 从 ppp 移除公网 IP（否则 dst=X 会在本地交付） | `ip -4 addr flush dev pppoe-wanN` |
| 2 | 在网桥上占用客户端网关地址 | `ip addr replace <IP/24>.1/24 dev br-lan` |
| 3 | 在会话自己的路由表中添加路由 | `ip -4 route replace default dev pppoe-wanN table 100+N` |
| 4 | 按客户端源 IP 添加规则 | `ip -4 rule del pref 2000+N`; `ip -4 rule add from <IP>/32 table 100+N pref 2000+N` |
| 5 | 会话状态（`/tmp/pppoe-bridge/session.<名称>`） | — |
| 6 | 客户端网段的 DHCP 分配（IP 变化时 bounce 租约） | 文件 `…/dnsmasq.clients.d/pppoe-bridge.conf`，重启实例 |
| 7 | 指向客户端的静态 ARP（客户端并不总是响应单播探测） | `ip neigh replace <IP> lladdr <MAC> dev br-lan nud permanent` |
| 8 | 按隧道 MTU 进行 MSS-clamp | 自有表 `inet pppoe_bridge`（见第 6 节） |
| 9 | 非对称路由：宽松 `rp_filter`、`proxy_arp` | `/proc/sys/net/ipv4/conf/<if>/{rp_filter,proxy_arp}` |

在 `ifdown`/`free` 时（`pb_session_down`）执行反向清理：按优先级删除规则
（并再次按 `from`+路由表删除），删除表内路由，**仅当没有其他活动会话通过
`<IP/24>.1` 通信时**才移除该地址（/24 中的后续通信使用邻居设备的地址——
当某会话 `ifdown` 且其地址已不再被任何人需要时，才移除该孤立地址），移除 ARP，
并在不包含此会话的情况下重新生成 DHCP 分配和 MSS-clamp。

## 2.1 断线后的重新连接（防止被 BRAS 封禁）

密码错误时，pppd 以代码 19（`AUTH_TOPEER_FAILED`）退出；如果不加延迟，
这会变成持续向 BRAS 发起 PAP/CHAP 尝试的流量，运营商会因此封禁线路。
重试间隔由 `redial_*` 和 `lcp_echo_*` 设置控制（§4 中的表格）；引擎机制如下：

* 网络通过 pppd 得知链路失效：每隔 `lcp_echo_interval` 秒发送一次 LCP echo，
  连续丢失 `lcp_echo_failure` 次后判定断线。在 UCI 网络配置节中，这两个数字
  合并为一项 `keepalive '<failure> <interval>'`——镜像中的
  `/lib/netifd/proto/ppp.sh` 正是按此顺序解析
  （`lcp_failure=${keepalive%%[, ]*}`、`lcp_interval=${keepalive##*[, ]}`），
  LuCI 表单也是如此（`luci-proto-ppp` 中的 `write_keepalive`）；
* 会话断开后，netifd **立即**重启 pppd
  （`interface_handle_config_change` → `interface_set_up`，`autostart=1`）。引擎
  收到会话 hotplug 事件（`ifdown`/`ifup-failed`），根据 netifd 状态确定原因
  （`ubus call network.interface.<会话> status`，字段 `errors[].code`），
  并设置等待时间：普通断线为 `redial_holdoff`×2^(n−1)，但不超过
  `redial_max_holdoff`；认证失败为 `redial_auth_holdoff`；
* 等待期间禁止自动建立：引擎对会话执行 `ifdown`，netifd 清除 `autostart`，
  不再拨号（`proto-shell.c: interface_set_down`）。认证失败后，netifd 自身也会
  清除 `autostart`——当 `ppp.sh` 配置节中有 `option authfail 1` 时，会调用
  `proto_block_restart`（`proto_shell_block_restart` = `autostart=false`），
  而且这发生在引擎作出决定之前；
* 等待结束后，引擎自行建立会话（`ubus call network.interface.<会话> up`）；
  成功建立（`hotplug ifup`）会清除重拨安排并将失败计数器归零；
* `errors[].code` 中的 `USER_REQUEST`（包括我们自己的 `ifdown` 也如此标记）
  不会安排重试——引擎不会“扰动”管理员已停止的会话。停止会话的标准方法是
  `option enabled '0'` 加上 `reload`：这样会清除其状态并取消已安排的等待。

重拨安排保存在 `/tmp/pppoe-bridge/redial.<会话>`
（`REDIAL_FAILS/REASON/DELAY/UNTIL/TOKEN/PID`）中，与引擎的其他状态一样，
仅保留到重启，并可在 `status` 中看到：

```
  пауза: wan1     причина auth повтор через 574 с (после него 600 с)
```

等待时间从会话自身的**初始**等待时间计算，而不是从通用设置计算：WAN 抖动时，
所有会话会同时断开；如果没有错开，它们的 PADI 会同时成批发出。编号为 i 的会话，
其初始 holdoff 为 `redial_holdoff` + (i−1)×`redial_stagger`
（编号与 policy-routing 表相同）；公式、步长依据和抖动时的行为见 §14。

密码修正后，如需立即拨号而不等待：

```sh
/etc/init.d/pppoe-bridge reload     # reload/apply 会取消等待并拨号
```

特殊情况是**链路断开后立即发生**认证失败（S18 任务卡）：PADT 未到达 BRAS
（只有一个帧，链路已断时甚至根本不会发出），BRAS 仍保留旧会话并拒绝新的登录，
而凭据显然正确——会话刚刚还在使用它们。按错误代码、文本和时序，无法将这种拒绝
与密码错误区分开，因此引擎会检查上下文（曾正常工作的会话 + 非我方请求的断线 +
凭据未更改），并从 `redial_stale_holdoff`（60 秒）开始等待，逐次加倍直至
`redial_auth_holdoff`。链路稳定时的密码错误仍使用原来的 600 秒。机制和边界见 §16。

为什么不使用 pppd 的 `persist`：pppd 自身的等待时间对所有情况只有一个
（`holdoff` 仅与 `persist` 一起生效），而链路断开和认证失败需要不同的行为。
因此，配置中的 `holdoff` 会传给 pppd（由 `ppp.sh` 代入），但重拨节奏由引擎控制。
等待计时器是独立进程（先 `sleep <等待时间>`，再建立会话），不会阻塞 init.d 或 hotplug。

幂等性：地址使用 `replace` 设置，路由使用 `replace`，规则使用 `del pref` + `add`，
状态和 dnsmasq 文件整体重写，只有内容变化时才重启 dnsmasq。重复 `ifup`
（地址变化时 netifd 发送 `ifupdate`）不会产生重复项——T6 测试已证明。

会话状态（`/tmp/pppoe-bridge/session.<名称>`）是清理残留步骤的基础，因此
`pb_state_read` 先将 `PB_ST_*` 全部清零，再读取文件：否则，当 state 文件不存在时
（竞态：“netifd 在 hotplug 写入状态之前完成了 `ifup`”；状态丢失），变量中会保留
**上一次**读取的值，步骤 0 就会删除另一个活动会话的规则和路由，而该会话自身的状态
也会与实际情况不一致（t_b6ce6e7a 复审发现 R1，验证为 T21）。

规则和路由**严格按完整选择器集合**删除（`from <IP>/32` + `table` + `pref`，
路由为 `default dev <pppoe-N> table`），而 `pb_apply_all` 先清除配置中已不存在的
会话状态，再重新建立保留下来的会话。这样，停用一个会话不会破坏另一个会话的规则：
退出会话的 `pref`/`table` 会立即分配给列表中的下一会话
（`table = 100+N`、`pref = 2000+N` 取决于已启用会话的编号）——否则按 `pref`
清理会删除迁移后会话的**新**规则，而 `session.<名称>` 状态会与实际情况不一致
（t_f110959e 评审发现 Ф3，验证为 T14）。

如果会话 IP 发生变化，则重置客户端租约（bounce）：租约文件在 dnsmasq 实例
**停止之后、启动之前**修改（停止时 dnsmasq 会用自己的租约重写该文件），随后客户端
会在 ≤30 秒内（2m 租期的一半）获得新地址。

重置租约的同时，如果旧网关地址与新地址不同（`old_gw != gw`），也会从网桥移除
该会话的旧网关地址。这不仅包括 /24 的变化，也包括同一 /24 **内部**的 IP 变化：
在 `…​.1 → …​.7` 时，网关会从 `…​.254 → …​.1`；若不移除，旧的 `…​.254` 会作为
孤立地址留在 `br-lan` 上，而 DHCP 可能把该地址分给另一个客户端（ARP 冲突，
会话无声失效）。如果该地址仍充当另一个活动会话的网关（同一 /24 中的邻居通过
同一个 `…​.1` 工作），则不会移除——t_b6ce6e7a 复审发现 М1，验证为 T22。

## 3. 文件（overlay `files/`）

| 文件 | 作用 | 权限 |
|---|---|---|
| `etc/config/pppoe-bridge` | UCI 架构：`settings`/`session`/`binding`（第 4 节） | 644 |
| `etc/pppoe-bridge.example` | 完整配置示例（两个会话、两个客户端） | 644 |
| `etc/config/network` | 客户端网桥 `br-lan`（eth1 端口）、`wan`=eth0、mgmt | 644 |
| `etc/config/dhcp` | dnsmasq 实例 `mgmt` 和 `clients`（第 5 节） | 644 |
| `etc/dnsmasq.clients.conf` | 客户端 DHCP 的静态部分：`dhcp-ignore=#known` | 644 |
| `etc/config/firewall` | `forward lan→wan`（无 NAT）、lan 区域内的 DHCP、会话位于 wan 区域 | 644 |
| `usr/lib/pppoe-bridge/common.sh` | 引擎的全部逻辑（init.d/hotplug/测试共用一套实现） | 644 |
| `etc/init.d/pppoe-bridge` | 引擎的 procd 服务（S8 任务卡）：`start_service`/`reload_service`/`stop_service`/`status_service` + `config.change` 触发器；生成 network/firewall（S18，在 netifd 之前），将中继配置节写入 `/etc/config/pppoe` 及其 ACL（S6，fail-closed），`apply`、`doctor` | 755 |
| `etc/hotplug.d/iface/99-pppoe-bridge` | 会话事件（ifup/ifupdate/ifdown/ifup-failed/free）及是否重拨的决定 | 755 |
| `etc/uci-defaults/80-pppoe-bridge` | 首次启动：在 netifd 启动前生成会话配置 | 644 |

脚本使用 `/bin/sh`（busybox ash），通过 shellcheck 检查
（`# shellcheck shell=busybox`，仅对有意按 `IFS=.` 拆分的情况禁用检查）。

设备上的命令：

```sh
/etc/init.d/pppoe-bridge status     # 会话、绑定、已建立的隧道、中继
/etc/init.d/pppoe-bridge reload     # 修改 /etc/config/pppoe-bridge 之后
/etc/init.d/pppoe-bridge apply      # 仅应用到已建立的会话
/etc/init.d/pppoe-bridge doctor     # 故障诊断（S8 任务卡，§11）
/etc/init.d/pppoe-bridge stop       # 移除规则/地址/DHCP 分配
```

### 3.1 procd 服务与“Save & Apply”触发器（S8 任务卡）

init.d 脚本是 procd 服务（`USE_PROCD=1`），与标准 firewall（fw4）相同：
引擎没有自己的守护进程，procd 中的服务对象仅用于触发器。

* `start_service`——生成配置并应用（与 `reload` 相同）；在 boot 阶段
  （S18，netifd 和 firewall 之前）仅生成配置（`pb_boot_config`），
  因为尚无已启动的服务需要重新加载；
* `reload_service`——接收软件包 `pppoe-bridge` 的 `config.change` 触发器
  （`service_triggers` → `procd_add_reload_trigger`）：在 LuCI 中修改配置并点击
  “Save & Apply”会重启引擎，无需手动执行命令（ubus 事件 `config.change`
  由 rpcd 发送，CLI `uci` 不具备此能力）。在 SSH 中单独执行 `uci commit`
  不会发送事件：之后需要通过 `/etc/init.d/pppoe-bridge reload`
  （或 `reload_config`，`docs/zh-CN/flashing.md` §6）重启引擎；
* `stop_service`——`pb_teardown`；`status_service`——`pb_status`；
* `boot()`（S18）调用 procd 的 `start`，使服务和触发器在启动时就位，
  而不是等到第一次手动 `start`。

有意**不**订阅 `network` 触发器：`/etc/config/network` 中的 `proto pppoe`
配置节由引擎自行生成（`pb_gen_network`），订阅 `network` 会形成循环
`reload → pb_reload_config → uci commit network → config.change network → reload`。
自动启动符号链接未变：`S18`（在 netifd S20 之前）和 `K87`。

在主机上通过 `tests/procd-doctor-test.sh` 验证触发器（模拟 procd 环境：
注册服务、注册触发器、执行触发器命令并检查配置是否已应用）。在真实设备上，
通过实机验收检查触发器：在 LuCI 中修改会话并点击“Save & Apply”——会话自行建立。

## 4. UCI 架构 `/etc/config/pppoe-bridge`

```uci
config settings 'settings'          # 所有选项均为可选
	option wan_device 'eth0'    # 用于 PPPoE 会话的运营商端口
	option lan_device 'br-lan'  # 客户端网桥（在此设置地址 <IP/24>.1）
	option mtu '1492'           # 会话的 MTU/MRU 及发给客户端的选项 26
	option dhcp_lease '2m'      # 客户端租期（dnsmasq 最小值，见第 7 节）
	option proxy_arp '0'        # '1'——响应运营商 /24 中客户端地址的 ARP
	                            #（默认 '0'：启用后客户端会拒绝地址——§10）
	option addr_mode 'net30'    # 客户端寻址模式：net30 | net24 | strict32（§5.1）
	option redial_holdoff '5'   # 重拨前的等待时间，秒（§2.1）
	option redial_max_holdoff '300'   # 等待时间增长上限，秒
	option redial_auth_holdoff '600'  # 认证失败后的等待时间，秒
	option redial_stagger '3'         # 各会话首次重试的错开时间，秒（§14）
	option redial_stale_holdoff '60'  # 链路断开后立即拒绝时的短等待
	                                  # 逐次 ×2 直至 auth 等待（§16）
	option redial_stale_window '600'  # 用于此判断的断线“新鲜度”，秒
	option lcp_echo_interval '20'     # LCP echo 间隔，秒
	option lcp_echo_failure '5'       # 判定“链路失效”前连续丢失的 LCP echo 数
	option usb_mode 'rndis'     # S1 任务卡：管理端口 USB 模拟类别
	option usb_serial '1'       # S1 任务卡：ACM 控制台
	option inbound_mode 'all'   # S12 任务卡：WAN→LAN 入站——all | none | ports（§13）
	list inbound_port '5900'    # S12 任务卡：端口/范围，仅用于 inbound_mode 'ports'

config session 'wan1'               # 配置节名称 = 会话名称 = 接口名称
	option username 'login@provider'
	option password 'secret'
	option enabled '1'          # '0'——不建立会话（默认 '1'）
	option addr_mode 'strict32' # 可选：覆盖 settings（net30|net24|strict32，§5.1）
	option client_mac_mode '0'  # '1'——PPPoE 使用所绑定客户端的 MAC（§12）

config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'       # 此会话可对应一个 MAC
```

### 4.1 名称、类型和范围（用于 LuCI 表单，S3 任务卡）

除 `addr_mode` 外，所有选项都位于 `settings` 配置节；`addr_mode` 还可以位于
`session` 配置节（覆盖单个会话的设置）。超出范围或非数字的值不会导致引擎故障：
引擎会向 syslog 写入消息（标签 `pppoe-bridge`）并采用默认值。

| 选项 | 类型 | 范围 | 默认值 | 作用 |
|---|---|---|---|---|
| `addr_mode` | enum | `net30` \| `net24` \| `strict32` | `net30` | 客户端寻址：/30（网关为块中第二个可用地址，§5.1）、/24（网关 `<IP/24>.1`），或严格的 /32 加选项 121/249 路由 |
| `redial_holdoff` | int，秒 | 1..3600 | 5 | 断线后重试前的等待时间；每次失败后加倍（§2.1） |
| `redial_max_holdoff` | int，秒 | 1..86400 | 300 | 等待时间增长上限（若小于 `redial_holdoff`，则采用 `redial_holdoff`） |
| `redial_auth_holdoff` | int，秒 | 1..86400 | 600 | 认证失败后的等待时间（pppd exit 11/19） |
| `redial_stagger` | int，秒 | 0..60 | 3 | 各会话首次重试的错开时间：会话 i 的初始 holdoff = `redial_holdoff` + (i−1)×`redial_stagger`（WAN 抖动时错开 PADI；§14）。`0`——不错开 |
| `redial_stale_holdoff` | int，秒 | 1..86400 | 60 | 链路断开后立即发生认证失败（BRAS 残留会话）时的短等待；逐次加倍直至 `redial_auth_holdoff`（§16）。链路稳定时的密码错误不使用此短等待 |
| `redial_stale_window` | int，秒 | 1..3600 | 600 | 断线需要多“新鲜”才怀疑存在残留会话；早于该窗口则使用普通的 `redial_auth_holdoff`（§16） |
| `lcp_echo_interval` | int，秒 | 1..3600 | 20 | LCP echo 间隔 → `lcp-echo-interval` |
| `lcp_echo_failure` | int | 1..100 | 5 | 连续丢失的 LCP echo 数 → `lcp-echo-failure` |
| `mtu` | int | 576..1500 | 1492 | 会话的 MTU/MRU 及发给客户端的选项 26 |
| `dhcp_lease` | string | — | `2m` | 客户端租期（dnsmasq 最小为 2m） |
| `proxy_arp` | bool | — | `0` | 响应运营商 /24 中客户端地址的 ARP。启用会使客户端（macOS）出现 DHCPDECLINE 循环——见 §10 和 docs/zh-CN/troubleshooting.md |
| `wan_device` / `lan_device` | dev | — | `eth0` / `br-lan` | 运营商端口 / 客户端网桥 |
| `inbound_mode` | enum | `all` \| `none` \| `ports` | `all` | WAN→LAN 入站连接：全部转发 / 禁止 / 仅允许 `inbound_port` 中的端口（§13） |
| `inbound_port` | list: int \| `A-B` | 1..65535，A ≤ B | —（空） | `ports` 模式使用的端口；每条记录一个 `config rule`，不设置 `proto` → tcp+udp（§13） |
| `client_mac_mode` | bool，位于 `session` 配置节 | — | `0`（关闭） | PPPoE 会话通过 macvlan `pvmacN` 使用所绑定客户端的 MAC（§12） |

S3 表单必须将 `lcp_echo_*` 和 `redial_*` 放在同一个“重新连接”组中：
管理员会一起配置它们。写入网络配置的是
`option keepalive '<lcp_echo_failure> <lcp_echo_interval>'`——字段顺序正是如此
（`ppp.sh` 和 LuCI 的 proto-ppp 表单都把失败阈值放在首位）；表单不应提供
`lcp_echo_failure = 0`（关闭存活检测）——因为 0 超出范围，引擎仍会采用默认值。

引擎将已启用的会话以 `wan_device` 上的 `proto pppoe` 配置节写入
`/etc/config/network`，把它们添加到 firewall 的 `wan` 区域 `list network`，
并且只把带有标记 `option pbridge '1'` 的配置节视为“自己的”
（不改动同名但属于其他用途的配置节）。设备 `pppoe-<名称>` 由 netifd 创建
（ppp.sh：`ifname "${proto}-${config}"`）。

值检查：会话名称只能包含 `[A-Za-z0-9_-]`，**最多 9 个字符**，且不能使用保留名称
（`wan lan mgmt loopback globals`）；MAC 使用严格模板；无效记录会跳过，
并向 syslog 写入消息（标签 `pppoe-bridge`）。

9 个字符的上限（而不是“最多 15 个”）来自 IFNAMSIZ：会话设备名为
`pppoe-<名称>`（ppp.sh：`ifname "${proto}-${config}"`），接口名称最多有 15 个有效字符，
因此前缀和名称合计为 6+9。pppd 2.5.2 会通过 `strlcpy` 静默截断过长的 `ifname`
（options.c：`req_ifname[IFNAMSIZ]`），之后引擎找不到设备 `pppoe-<名称>`，
而两个长名称会话会合并为同一个截断名称。

登录名/密码绝不会进入 shell 命令行——只进入
`uci set network.<会话>.username=<值>`（值作为参数传给 uci，不使用 `eval`）。
`/etc/config/pppoe-bridge` 由自有解析器解析（不使用 `/lib/functions.sh`），
但遵循 libuci 规则：值放在单引号中，值内部的引号写成引号+反斜杠+两个引号。
引擎内部格式（`.sessions.gen`、状态）的字段用 TAB 分隔，而不是 `|`：
否则，形如 `login|domain` 的运营商登录名会被分隔符静默截断
（t_f110959e 评审发现 Ф1，验证为 T12）。

## 5. 客户端 DHCP

客户端网段由**独立的 dnsmasq 实例** `clients` 提供服务
（`/etc/config/dhcp` 中的 `config dnsmasq 'clients'`）：`list interface 'lan'`、
`port 0`（不提供 DNS——客户端通过选项 6 获得运营商 DNS）、独立的租约文件
`/tmp/dhcp.clients.leases`。

实例配置由三部分组成：

1. `prologue`——标准 `dnsmasq.init` 根据 UCI 生成的内容
   （`--interface=br-lan --bind-dynamic --port=0 --dhcp-authoritative …`）；
2. `/etc/dnsmasq.clients.conf`——镜像中的静态配置：
   `dhcp-ignore=#known`（其他 MAC 为 `ignored`）；
3. `/tmp/dnsmasq.clients.d/pppoe-bridge.conf`——由引擎生成：

```
dhcp-option=26,1492                                   # 客户端 MTU = settings.mtu
dhcp-range=198.51.100.4,static,255.255.255.252,2m   # net30（默认）：客户端的 /30 块
dhcp-host=02:00:00:00:00:05,198.51.100.5,set:pb_wan1
dhcp-option=tag:pb_wan1,3,198.51.100.6               # 网关为块中第二个可用地址
dhcp-option=tag:pb_wan1,6,203.0.113.53               # 会话 DNS（usepeerdns）
```

在 `net24` 模式（§5.1）下，同样的行与以前一样——/24 范围和网关 `<IP/24>.1`：

```
dhcp-range=198.51.100.0,static,255.255.255.0,2m      # net24：整个运营商 /24
dhcp-option=tag:pb_wan1,3,198.51.100.1               # 网关 = <IP/24>.1
```

在 `strict32` 模式（§5.1）下，会话记录还会增加三行——向客户端下发 /32
和默认路由：

```
dhcp-option-force=tag:pb_wan1,1,255.255.255.255      # 客户端掩码严格为 /32
dhcp-option-force=tag:pb_wan1,121,0.0.0.0/0,198.51.100.1   # RFC 3442
dhcp-option-force=tag:pb_wan1,249,0.0.0.0/0,198.51.100.1   # MS 客户端使用相同路由
```

带有 `static` 关键字的 `dhcp-range` 是允许 dnsmasq 在不创建动态地址池的情况下
处理静态分配的唯一方法（man dnsmasq：
“…mode static … tells dnsmasq to enable DHCP for the network specified, but not
to dynamically allocate IP addresses: only hosts which have static addresses
given via --dhcp-host … will be served”）。没有它，dnsmasq 会完全禁用 DHCP——
已在 2.93 上验证（日志为“started … DNS disabled”，且没有任何 DHCP 事件）。
每个唯一客户端子网都声明一个范围（net30 中每个 /30 块一个，net24 中每个 /24 一个）；
dnsmasq 自行通过选项 1 将范围掩码发给客户端，因此在 net30 中，客户端恰好获得
`255.255.255.252`（已在 netns 中用真实 `udhcpc` 验证——场景 C8）。会话标签携带
选项 3/6，`known` 标签由 dnsmasq 自行赋予 `dhcp-host` 中的 MAC。

租期：`option dhcp_lease`，默认 `2m`。dnsmasq **将最短租期限制为 2 分钟**
（实测：`60s` → 分配 120 秒，日志为“lease time 2m”）——因此配置中使用有效值，
而不是任务卡中的 60s。

### 5.1 客户端寻址模式：`net30`（默认）、`net24`、`strict32`

模式按设备设置（`settings.addr_mode`），并可按单个会话覆盖
（`config session` 中的 `option addr_mode`）。寻址计算由一个函数
`pb_addr_plan`（common.sh）完成：会话建立（br-lan 上的地址）和 dnsmasq 生成器
（分配的网络/掩码/网关）都使用它，因此分配给客户端的参数不可能与设备地址不一致。

| 模式 | 客户端获得 | 网关（设备地址） | 适用对象 | 缺点 |
|---|---|---|---|---|
| `net30`（默认，S13 任务卡） | 带 `/30` 掩码的会话 IP | 同一 /30 块中的**第二个可用地址** | 所有 DHCP 客户端，包括 macOS | 客户端地址与 /30 中的邻居共享：同一块中的两个会话不兼容；模 4 为 `…​.0/…​.3` 的地址按 net24 处理 |
| `net24` | 带 `/24` 掩码的会话 IP | `<IP/24>.1`（IP 为 `…​.1` 时使用 `…​.254`，§7） | 旧行为、兼容性 | 客户端认为整个运营商 /24 都是 on-link，会直接 ARP 查询邻居——`proxy_arp=0` 时无法与它们通信 |
| `strict32` | 严格 `/32`（选项 1） | `<IP/24>.1`，通过选项 121/249 下发路由 | Linux（dhcpcd/systemd-networkd/NetworkManager）、较新的 Windows | macOS 对 121/249 的解析有问题；旧版 Windows 和部分嵌入式设备不支持 |

**为什么需要 net30（net24 的缺陷）。** 在 net24 中，客户端获得 /24 掩码，
并认为整个运营商 /24 都是 on-link：访问同网段邻居时，它会直接 ARP 查询对方，
而设备不响应此 ARP（`proxy_arp=0`——设为 `1` 时，客户端会因 ARP 冲突拒绝分配的地址，
2026-10-15 实机验收）。最终，虽然通过隧道可以到达运营商网段中的邻居，实际却无法通信。
`strict32` 能解决此问题（客户端不知道 /24），但受到 macOS 对选项 121/249 支持不良的阻碍，
而 macOS 是主要客户端。net30 同时解决这两种情况：客户端和网关是 /30 内部的邻居，
因此客户端只会 ARP 查询网关，其他所有流量（包括发往 /24 邻居的流量）都经过网关；
掩码和网关通过普通选项 1 和 3 下发，任何 DHCP 客户端都能理解。

**net30 机制。** /30 块包含四个地址：网络地址、两个可用地址和广播地址。
客户端占用自己的会话 IP（它必须是两个可用地址之一），设备占用同一块中的第二个可用地址：

```
会话 IP 198.51.100.25 → 块 198.51.100.24/30，设备/网关 198.51.100.26
会话 IP 198.51.100.26 → 块 198.51.100.24/30，设备/网关 198.51.100.25
```

设备在客户端网桥上设置带 /30 掩码的网关地址，dnsmasq 分配该 /30 的范围（static）
和邻居网关；返回流量通过 connected 路由 `198.51.100.24/30 dev br-lan`
（指向客户端的静态 ARP 与 net24 相同，只有掩码发生变化）。路由策略
（`ip rule from <IP>/32`）不依赖模式。

**边界情况（有意的设计决策）。**

* **地址无法纳入 /30**——最后一个八位组模 4 为 `…​.0` 或 `…​.3`
  （自身 /30 的网络地址/广播地址）。无法向客户端分配带 /30 掩码的此类地址，
  因此会话**按 net24 处理**（降级而非拒绝：否则运营商地址的四分之一将无法联网）。
  原因会写入日志、状态 `addr.<会话>` 以及“状态”/`doctor`。
* **同一 /30 块中的两个会话**（运营商向不同登录名分配了 `…​.25` 和 `…​.26`）：
  一个会话的网关与另一个会话的客户端地址重合——ARP 冲突，会话无声失效。
  引擎将计划网关地址和客户端地址与其他活动会话的状态进行比对
  （`pb_addr_conflict`），并且**不为第二个会话配置地址**（第一个建立的会话保留地址）：
  原因写入日志，状态 `addr.<会话>` = conflict，并在“状态”中显示一行。
  解决冲突后需要执行 `reload`。
* **混合模式**（一个会话为 net30，另一个为 net24/strict32）——受支持：
  只要一个会话的网关地址不与另一个会话的客户端地址重合，就没有 L3 冲突
  （同样由 `pb_addr_conflict` 检查）。单个会话自动降级到 net24 时也是如此。
  同一网关地址使用不同掩码（`.1/24` 和 `.1/30`）时，是两个不同的地址记录：
  一个会话 `ifdown` 只移除自己的记录，另一个会话的记录保留。

**在活动会话上更改模式。** `reload`/“Save & Apply” → `pb_apply_all` →
`pb_session_up` 按新模式重新计算地址：从网桥移除旧网关地址（掩码或地址不同），
设置新地址，重新生成 dnsmasq 配置，并重置客户端的服务端租约。客户端会自行续订已分配的租约，
最迟不超过 `dhcp_lease` 期限（默认 2m）——DHCP 协议无法强制提前完成此操作。

**检查。** `tests/pppoe-engine-test.sh`——T46（计算所有边界八位组的块、状态中的设备
/30 地址和掩码、dnsmasq 分配、边界 IP、活动会话模式变化及租约重算、两个 net30 会话、
同一 /30 块中的冲突、回退到 net24、混合模式）；`tests/dhcp-netns-test.sh`——C8
（netns 中真实的 `udhcpc` 获得掩码 `255.255.255.252` 和邻居网关，默认路由指向此网关，
客户端 ping 网关，设备 ping 客户端）。2026-10-18 在 dnsmasq 2.93（镜像版本）上运行：
498 项和 71 项检查，0 项失败。

`net24` 是旧行为：客户端获得带 /24 掩码的会话 IP，并将整个运营商 /24 视为“自己的”
（由 `proxy_arp` 模拟邻居，§10）。为兼容性而保留：其他会话使用 net30 时，
一个会话仍可保留在 /24。

在不能信任 /24 或 /24 已被其他地址占用的情况下，需要 `strict32`：向客户端分配
**严格的 /32**（选项 1 = `255.255.255.255`），默认路由通过选项 121（RFC 3442）
和 249（MS）下发——二者都指向 `<IP/24>.1`，即客户端网桥上的设备地址。
设备继续占用 `<IP/24>.1/24`——它既作为网关（客户端 ARP 查询此地址），也作为指向客户端的
返回 connected 路由 `X.0/24 dev br-lan`。选项 3 仍保留在分配中：忽略 121/249 的客户端
至少还能获得网关地址。

在 dnsmasq 2.93 上对变体进行实测（使用与镜像相同的二进制文件）：dnsmasq 在语法上接受
带 /32 掩码的范围，但不分配租约（“no address range available”）；因此 `dhcp-range`
的掩码仍为 /24，而 /32 通过选项 1 发给客户端——它覆盖范围掩码。选项 1/121/249
通过 `dhcp-option-force` 下发：否则，未在 parameter request list 中请求这些选项的客户端
（例如精简的嵌入式客户端）将没有默认路由——已用空 PRL 验证。dnsmasq 正常处理带 /30
掩码的范围（已在 2.93 上用真实客户端验证，C8）。

哪些客户端支持 strict32：Linux 客户端（`dhcpcd`、`systemd-networkd`、NetworkManager——
理解选项 121，并自行设置到网关的“on-link”路由）和较新的 Windows（请求 249）。
不理解 121/249 的客户端会保留 /32 地址和选项 3，无法访问网络；对这类客户端尚无明确结论——
S2-ДОП 任务卡明确写明“旧版 Windows——不理解；嵌入式——存疑”，因此该模式**按会话**设置
（`config session` 中的 `option addr_mode 'strict32'`），而 `settings.addr_mode`
是未指定模式的会话所使用的默认模式。真实客户端列入 QA 清单（§9.7）。

主机检查：`tests/dhcp-netns-test.sh`（场景 C6）——netns 中真实的 dnsmasq 2.93 和
`udhcpc`：客户端获得 `subnet=255.255.255.255`、`staticroutes=0.0.0.0/0 <网关>`、
`msstaticroutes=0.0.0.0/0 <网关>`、选项 3/6/26，并能实际 ping 通网关；
`net24` 对照中没有这些记录，掩码为 /24。

## 6. MSS-clamp

使用自有表（不修改 fw4，但 `wan` 区域仍另有 `mtu_fix 1`）：

```
table inet pppoe_bridge {
	chain mss {
		type filter hook postrouting priority mangle + 5; policy accept;
		oifname { "pppoe-wan1", "pppoe-wan2" } tcp flags syn tcp option maxseg size gt 1452 tcp option maxseg size set 1452
	}
}
```

MSS 是**不包含** IP 头（20 字节）和 TCP 头（20 字节）的有效载荷，因此上限等于
隧道 MTU − 40：MTU 1492 时为 1452（该值根据 `settings.mtu` 计算，1480 时为 1440）。
有意保留 `gt` 阈值：不能将 MSS 提高到高于对端声明的值，只降低过大的 MSS。
旧版规则（`gt 1492` / `set 1492`）对典型客户端 MSS 1460（MTU 1500）不起作用；
而一旦触发，就会产生 1492+40 = 1532 > 隧道 MTU 的报文段。

替代方案 `set rt mtu`（与 fw4 的 `zone-mssfix` 相同：内核 `nft_rt.c` 按路由返回
`mtu − 40`）会得到相同值，但依赖处理时的路由表；来自 `settings.mtu` 的常量具有确定性，
并与引擎为 `proto pppoe` 配置节设置的 MTU 一致。fw4 的 `wan` 区域仍保留 `mtu_fix 1`
（第二个独立 clamp）——自有表用于保证引擎设备（`oifname = pppoe-*`）上的处理，
且不受 firewall 修改影响。每次会话组成变化时，整张表都会以幂等方式重新生成。
表中没有 NAT/伪装。

## 7. 与 S2 任务卡字面要求的偏差（每项均有证据）

| S2 任务卡 | 实际实现 | 原因 |
|---|---|---|
| 生成文件后“SIGHUP dnsmasq” | 仅重启 `clients` 实例（`/etc/init.d/dnsmasq stop|start clients`），且仅在内容变化时 | SIGHUP **不会**重新读取配置文件（man dnsmasq 2.93：“SIGHUP does NOT re-read the configuration file”）；只重新读取 `/etc/hosts`、`/etc/ethers`、`--addn-hosts`、`--dhcp-hostsfile/-dir`、`--dhcp-optsfile/-dir`。`dhcp-range` 范围无法放入 hostsdir/optsdir，因此重启实例是唯一可靠的方法。实例启动/停止约需 0.3 秒，不影响管理网段。 |
| “会话名称最多 15 个字符” | 上限 9 个字符（`pppoe-<名称>` ≤ 15 = IFNAMSIZ−1） | pppd 2.5.2 通过 `strlcpy` 静默截断 `ifname`（options.c：`req_ifname[IFNAMSIZ]`）：设备 `pppoe-<长名称>` 被截断，`pb_apply_all` 找不到它，两个长名称会话合并为一个名称（t_f110959e 评审发现 Ф5）。验证为 T15。 |
| “客户端网关 = `<IP/24>.1`” | 如果运营商向客户端分配 /24 的第一个地址（`X.Y.Z.1`），则网关采用 `X.Y.Z.254` | 否则 `br-lan` 上的设备地址会与 `dhcp-host` 中的客户端地址重合：ARP 冲突，会话无声失效（发现 Ф6）。`.254` 不可能与客户端地址重合；`dhcp-option 3`、静态 ARP 和路由规则都从会话状态获取网关（已参数化）。验证为 T16 和 netns 测试中的 C5。 |
| “nft tcpmss clamp（MTU 1492）” | `tcp option maxseg size gt <MTU−40> … set <MTU−40>`（MTU 1492 时为 1452） | MSS 是不含 IP/TCP 头的载荷：旧的“`gt 1492` / `set 1492`”不会对典型 MSS 1460 触发，而触发时会产生 1532 > MTU 的报文段（发现 Ф4）。详见第 6 节。验证为 T19。 |
| 发给客户端的选项 26 固化在 `/etc/dnsmasq.clients.conf` | 由引擎生成（`dhcp-option=26,$PB_MTU`，取自 `settings.mtu`） | 静态 1492 无法跟随 MTU 576..1500 的设置（发现 Ф8）。验证为 T17。 |
| “按接口名称处理 hotplug” | 仅处理自己的配置节：`network.<名称>.pbridge=1` 或 `proto=pppoe` | netifd 的**任何**接口 ifup 都会调用 hotplug：名称与会话相同的其他接口（例如管理员在 `br-admin` 上配置的 static）会导致自己的地址被 `addr flush`，并在 `br-lan` 上设置网关地址和路由规则（发现 Ф2）。验证为 T13。 |
| `/tmp/dnsmasq.d/pppoe-bridge.conf` | `/tmp/dnsmasq.clients.d/pppoe-bridge.conf` | OpenWrt 中 dnsmasq 的配置目录按实例划分（`/tmp/dnsmasq.<名称>.d`）。使用公共 `/tmp/dnsmasq.d` 会使 `dhcp-ignore=#known` 也进入 mgmt 实例，而 PC 在那里没有 `dhcp-host`——PC 将无法再获得地址。 |
| `/etc/config/dhcp` 中 br-lan 上的 DHCP | 位置相同，但使用 `clients` 实例；`config dhcp` 配置节通过 `option instance` 绑定 | 来自 S1 的 `config dhcp 'lan'` 配置节带有 `ignore 1`（以及任何没有 `instance` 的配置节）会应用于**所有**实例（`dnsmasq.init` 中的 `filter_dnsmasq()`）——若不绑定，它会通过 `--no-dhcp-interface=br-lan` 禁用客户端实例的 DHCP。因此管理实例名为 `mgmt`，配置节均绑定到它。 |
| “dhcp-ignore=#known” | `dhcp-ignore=#known`（与任务卡相同）+ `dhcp-range …,static` | `#` 在 dnsmasq 中表示标签取反（完整形式为 `tag:!known`）；已在 2.93 上验证：其他 MAC 的 DISCOVER → `ignored`。仅靠该规则的保护弱于没有地址池：所有范围都仅为 `static`。 |
| “租期 60 秒” | `2m`（dnsmasq 的有效最小值） | dnsmasq 会把 60 秒限制为 120 秒——已在 2.93 上实测。 |
| “holdoff：重试前等待” | `option holdoff` 会传给 pppd，但重拨节奏由引擎控制（`redial_*`，§2.1） | pppd 对所有情况只有一个等待时间（`holdoff` 仅与 `persist` 一起生效），而链路断开与认证失败需要不同行为。不启用 `persist`：启用后 pppd 会以固定 `holdoff` 自行重试，netifd 看不到会话断开，引擎的决定（包括 `redial_auth_holdoff`）完全不会生效。 |
| “strict32：向客户端分配 /32” | `dhcp-range` 掩码仍为 /24，/32 通过选项 1 发给客户端 | dnsmasq 2.93 在语法上接受带 /32 掩码的范围，但不据此分配租约（已通过探测验证）；选项 1 覆盖范围掩码，`dhcp-range` 掩码/选项 121/249 通过 `force` 下发，使 PRL 中没有 121 的客户端也不会缺少路由。 |
| “hotplug 处理器经过行为验证” | 接线关系静态验证（T32），行为通过引擎调用（T28–T30）和探测验证 | 构建主机没有 netifd（也无法建立 pppd 会话），因此没有条件验证真实的 `ifdown/ifup-failed/free` 事件；脚本接线关系通过字符串检查固定，引擎决策通过 ubus mock 运行验证，重拨规则本身则根据镜像中 netifd/ppp.sh 对应版本的源代码推导。真实重拨列入 QA 清单（§9）。 |
| network 生成“uci-defaults 或 hotplug” | `etc/uci-defaults/80-pppoe-bridge`（首次启动）+ `init.d`（启动，S18）+ hotplug（会话事件） | uci-defaults 仅在首次启动时执行；修改配置后必须重新生成会话，因此生成逻辑位于 init.d（boot/reload），uci-defaults 保留用于“SD 卡已预写会话并完成刷写”的场景。 |
| `/etc/config/pppoe-bridge`：`config session 'wan1'..` | 文件中的架构和模板 + `/etc/pppoe-bridge.example` 中的完整示例；交付的 `session[]/binding[]` 为空 | “没有会话的新设备”是 S1 状态，由 `build/validate_overlay.py` 检查（`session[]/binding[] 必须为空`）；配置为空的设备 = 无 PPPoE 的管理模式。会话由管理员（vim）或 LuCI（S3 任务卡）添加。 |
| 客户端端口为 `eth1`（S1） | `lan` = 带 `eth1` 端口的网桥 `br-lan` | S2 任务卡说明“`<IP/24>.1 在 br-lan 上`”；网桥为地址/ARP 提供稳定的设备名称，并为未来端口预留扩展；未来 WiFi 无需改变（它进入 mgmt，2026-10-13 决策第 5 项）。 |
| 不修改 `build/` | 修改了 `build/verify_image.sh`：在 `OVL` 列表中加入新的 overlay 文件，增加对 `S18/K87pppoe-bridge` 以及 `etc/init.d/pppoe-bridge` 权限 `0755` 的检查 | 验证框架本身要求“`files/` 中的每个文件都必须在 OVL 中，否则检查会失效”——否则 S2/S5 镜像验收会失败。构建逻辑（`build.sh`、`config.seed`、DTS 补丁）未变：软件包 `ppp`、`ppp-mod-pppoe`、`ip-full`、`nftables-json`、`dnsmasq` 已在 S1 seed 中。 |

## 8. 如何在主机上验证（无硬件）

```sh
tests/pppoe-engine-test.sh                    # 在 mock（uci/ip/nft/jsonfilter）上验证引擎逻辑
sudo DNSMASQ=<dnsmasq> NFT=<nft> tests/dhcp-netns-test.sh   # 在真实二进制文件上验证 DHCP/nft 行为
```

`pppoe-engine-test.sh` 用 `pb_run_*` 包装器替换外部命令（保存状态的 mock），
因此验证的是引擎逻辑而不是桩：根据已启用会话生成 `network` 配置节及其幂等性、
`wan` 区域、`ifup` 时的规则/地址/ARP、**重复 ifup 不产生重复项**（验收标准）、
严格按 MAC 分配、IP 变化（规则更新、租约重置）、`ifdown` 时完全清理、无 NAT、
`sh -n` 和 shellcheck。此外（t_f110959e 评审发现）——T12 含 `|` 和引号的登录名/密码
可无失真地传入 `network`；T13 不处理名称与会话相同的其他接口；T14 索引移动不会删除
保留会话的规则；T15 名称上限（IFNAMSIZ）；T16 IP `…​.1` → 网关 `…​.254`；
T17 选项 26 来自 `settings.mtu`；T18 丢弃无效 DNS；T19 MSS = MTU−40；
T20 唯一临时文件（`.$$`）。t_b6ce6e7a 复审增加了三项防回归检查：
T21——会话 state 文件丢失不会删除**其他**活动会话的规则和路由（hotplug 竞态）；
T22——同一 /24 内的 IP 变化不会在网桥上留下旧网关地址 `…​.254`（也不会移除邻居地址；
`ifdown` 时也检查同一不变量）；T23——拒绝地址 `…​.255`（/24 广播地址）。

S2-ДОП 任务卡增加了 T24–T32：T24——`addr_mode`（分配中没有 /32 选项）以及拒绝垃圾值并
记录日志；T25——`strict32`：选项 1 = `255.255.255.255`，121 和 249 指向会话网关
（客户端 IP 为 `…​.1` 时指向 `…​.254`），选项 3 和 DNS 保留，`dhcp-range` 掩码仍为 /24；
T26——`session.addr_mode` 双向覆盖 `settings.addr_mode`，包括带 `option name` 的配置节；
T27——网络配置节包含 `keepalive '<failure> <interval>'`（并检查 `ppp.sh` 会将其转换为
`lcp-echo-interval 20 lcp-echo-failure 5`）、`authfail 1`、`holdoff`；T28–T30——重拨：
认证失败时等待、通过 `ifdown` 抑制自动建立、活动计时器恰好建立会话一次、hotplug 突发事件
不改变期限、认证失败延长已安排的等待、等待逐次 ×2 直至 `redial_max_holdoff`、
`USER_REQUEST` 和已建立的会话不安排重试、禁用会话和 `stop` 取消等待并停止计时器；
T31——`status`；T32——“netifd 未接受拨号调用”的情况（会话不会丢失，重新安排重试）；
T33——hotplug 与引擎的接线关系。

S13 任务卡增加了 T46（net30 模式）：计算所有边界八位组的 /30 块
（`…​.24` 和 `…​.27` 无法纳入，`…​.25` → 网关 `…​.26`，`…​.26` → 网关 `…​.25`，
`…​.1` → `…​.2`，`…​.254` → `…​.253`）、状态中的设备 `/30` 地址和 `PB_ST_PLEN`、
dnsmasq 分配中的 `/30` 范围和邻居网关（不强制选项 1/121/249）、客户端边界 IP、
拨号后的新 IP（旧 /30 被移除，租约重置）、活动会话的模式变化
（`reload`：`…​.1/24` → `…​.1/30`，dnsmasq 重启，租约重置）、两个 net30 会话同时运行、
**同一** /30 块中的两个会话（第二个不配置地址，原因写入日志和状态）、地址 `…​.100`
回退到 net24、混合模式（同一设备上的 net30 + net24）、同一网关地址使用不同掩码
（`.1/24` 和 `.1/30`：`ifdown` 只移除自己的记录）。

S16 任务卡增加了 T47–T50（WAN 抖动）：T47——按会话编号错开生成 `option holdoff`
（`holdoff + (i−1)×redial_stagger`）、禁用会话时重新计算编号（与 `table`/`pref` 相同）、
`stagger 0` 不错开、初始等待受 `redial_max_holdoff` 限制、从会话自己的等待开始 ×2 增长、
auth 等待也错开；T48——在 netifd mock 上模拟 `eth0` 抖动：四个会话同时断开但等待时间
**不同**，所有会话都抑制自动建立，carrier 恢复后每个会话都在各自期限恰好拨号一次，
没有会话丢失（全部四个会话的规则和 DHCP 分配），中继的 WAN 单向过滤器在抖动期间不丢表；
T49——重拨后的 IP 变化（S2 回归）：规则、ARP、DHCP 分配和入站规则跟随新地址，租约重置；
T50——负向对照：`stagger 0` 关闭错开，设置中的垃圾值产生默认值和日志记录，未知会话按第一个
会话计算，会话不会早于自己的等待时间拨号，auth 等待不会因错开而缩短。

2026-10-19 运行（S16 任务卡）：**572 项检查，0 项失败**——原来的 S14+S15 522 项检查
加上 T47–T50（WAN 抖动：holdoff 错开、模拟 `eth0` 断开、重拨后的 IP 变化、负向对照）；
对 overlay 运行 `shellcheck` 和 `sh -n` 无警告。S16 负向对照：替换 `pb_redial_base`
（基数不含 `(i−1)×redial_stagger`，即旧行为）会使 T47/T48/T50 中 **16 项检查**失败
（holdoff 未错开、抖动时等待时间相同、auth 错开消失、会话早于自己的等待时间拨号）——
这些防回归检查确实能够失败。

S18 任务卡增加了 T52–T54（链路断开后 BRAS 的“残留”会话）：T52——失败上下文
（曾正常工作的会话 → 断线 → 认证失败）产生短等待 `redial_stale_holdoff` 而不是 auth 等待，
×2 阶梯止于 `redial_auth_holdoff`，成功建立会清除怀疑，自动建立被抑制；
T53——负向对照：会话从未工作、断线后修改密码、断线早于 `redial_stale_window`、
因 `USER_REQUEST` 停止、设置中有垃圾值 → 完整 auth 等待和默认值并记录日志；
T54——两个会话抖动：短等待相互错开，在 `status`/`doctor` 中标记，每个会话恰好拨号一次，
引擎 `stop` 清除 S18 状态。

2026-10-20 运行（S18 任务卡）：**641 项检查，0 项失败**
（`tests/pppoe-engine-test.sh`）；同时，`tests/procd-doctor-test.sh` 为 119/0，
`tests/luci-app-test.sh` 为 180/0（其中还将 pot 与源代码核对），对 `common.sh` 和测试运行
`sh -n` + `shellcheck -S warning` 无警告，`build/validate_overlay.py files/etc/config`
为 OK（带新选项的交付配置可解析，`session[]`/`binding[]` 为空）；同一树上的 netns 套件：
`tests/spoof-netns-test.sh` 30/0、`tests/relay-netns-test.sh` 20/0，
`tests/dhcp-netns-test.sh` 和 `tests/lan-flap-netns-test.sh` 跳过（树中没有已构建的 dnsmasq
二进制文件——它们在构建后的镜像上运行）。S18 负向对照：在 `pb_redial_schedule` 中禁用
`pb_stale_suspect` 检查（旧行为）——T52/T54 中 **10 项检查**失败（没有短等待和阶梯，
`status`/`doctor` 中没有标记），而 T53 仍通过：它检查的正是**不应**有短等待的情况，
因此防回归检查能够区分“怀疑成立”和“没有怀疑”，而不是强行迎合答案。

2026-10-18 运行：**498 项检查，0 项失败**（对 overlay 的所有脚本运行
`shellcheck 0.10.0 -x -S warning`——0 条警告，busybox `sh -n`）。负向对照
（S2-ДОП 任务卡）：在提交 `2fd44e9`（此任务卡之前的代码）上运行相同检查，
得到 **256 项中 67 项失败**——防回归检查确实能够失败。S13 任务卡的负向对照采用两种替换：
在 `files/etc/config/pppoe-bridge` 中将默认值由 `net30` 换成 `net24` 会使
`build/validate_overlay.py` 失败；替换 `pb_net30` 中的网关选择（始终使用块中第一个可用地址）
会使 **T46 的 12 项检查**失败（网关、网桥地址、选项 3、“状态”）。

`dhcp-netns-test.sh` 使用引擎自身生成的配置，在主机上启动真实的 `dnsmasq`
（2.93——镜像版本，由 `dl/dnsmasq-2.93.tar.xz` 构建），并在独立 netns 中运行 `udhcpc`
客户端，MSS-clamp 脚本则检查真实的 `nft -c`。2026-10-18 运行：**71 项检查，0 项失败**——
绑定的 MAC 恰好获得带选项 3/6/26 的会话 IP，租期 2m，其他 MAC 为 `ignored`，重新租约得到
相同地址，同一网桥上不同 /24 中的两个会话分别在各自子网中得到服务（wan2 客户端获得
203.0.113.9、网关 203.0.113.1 和自身会话的 DNS），IP 为 `192.0.2.1`（最后一个八位组为 1）
的客户端获得网关 `192.0.2.254`——设备地址而不是自身地址（C5）。场景 C6（S2-ДОП 任务卡）
将引擎切换到 `strict32`，重启 dnsmasq 实例（与引擎在设备上的操作相同），并通过真实协议检查：
`subnet=255.255.255.255`，`staticroutes` 和 `msstaticroutes` = `0.0.0.0/0 <网关>`，
选项 3/6/26 保留，带 /32 和经网关路由的客户端实际可看到网关（`ping`），IP 为 `…​.1`
的客户端获得指向 `…​.254` 的路由；net24 对照（C1）中掩码为 /24，没有 121/249 记录。
场景 C8（S13 任务卡）将引擎切换到 `net30`：真实的 dnsmasq 2.93 处理 `/30` 范围（static），
真实的 `udhcpc` 获得 `subnet=255.255.255.252` 和 `router=…​.6`（块中第二个可用地址，
而非客户端地址），默认路由指向此网关，客户端 ping 网关，设备按客户端在 `/30` 中的地址
ping 客户端——分配在两个方向上均可用。场景 C1–C7（net24 对照）显式设置 `addr_mode`：
交付默认值为 `net30`。

包含引擎的镜像已构建并由同一验证框架检查（S2-ДОП 任务卡之后于 2026-10-14 重新构建，
`build/build.sh all`）：
`build/out/openwrt-rockchip-armv8-friendlyarm_nanopi-r2s-squashfs-sysupgrade.img.gz`，
sha256 `bf4fb421fdb8b7055384de586450752aa3134c79d774424c4cd64529c4649561`，
`build/verify_image.sh`——“все проверки пройдены”（57 项检查，0 项失败）：所有 overlay
文件与 `files/` 逐字节且按权限一致（包括 `usr/lib/pppoe-bridge/common.sh`——带重拨和
`addr_mode` 的当前版本），符号链接 `etc/rc.d/S18pppoe-bridge` 和 `K87pppoe-bridge` 存在，
FIT 中有 DTS 补丁（`usb@ff580000`——`peripheral`），软件包组成与 S1 相同。早期镜像：
`7a653e32…` 和 `d18690b9…`——在此次 overlay 修改之前（第一个为中间重新构建运行，
第二个对应 S2-ФИКС-2 任务卡的提交 `2fd44e9`），更早的 `38f43311…` 对应提交 `577fe14`。

## 9. 仍需在硬件上验证的内容（QA/S5）

1. 运营商 BRAS：是否允许每条线路/MAC 同时建立 N 个会话
   （`landscape.md` 第 3.0 节中的风险）。
2. 真实客户端（Windows/Linux/路由器）：DHCP、接收入站连接、MTU/PMTU、
   通过 `proxy_arp` 访问运营商 /24 的“邻居”。
3. 重拨：运营商更改 IP → 客户端在 ≤30 秒内获得新地址，日志中没有重复规则
   （`/etc/init.d/pppoe-bridge status`、`ip rule show`）。
4. 第二个会话工作时停用第一个会话：第二个会话的 /24 不丢失地址，firewall 区域更新。
5. 真实隧道上的 MSS-clamp（测试中仅验证了语法/内核接受情况）。
6. 完整“2–4 个会话 + 交换机”测试台（S5——镜像验收）。
7. 真实客户端上的 `strict32`（S2-ДОП 任务卡）：Linux（dhcpcd/systemd-networkd/
   NetworkManager）、Windows 10/11、“旧版”Windows、路由器客户端和一个嵌入式客户端——
   检查客户端是否获得 /32 和路由（121/249）、是否能看到网关和外部地址，以及混合模式
   （一个会话使用 `net24`，另一个使用 `strict32`）是否正确工作。
8. 真实 BRAS 上的认证失败：错误密码 → 会话拨号频率不超过每个 `redial_auth_holdoff`
   一次（设备 syslog 中没有连续的 PAP/CHAP 尝试），`status` 中可见
   “пауза … причина auth”行；修正密码后，`/etc/init.d/pppoe-bridge reload`
   立即拨号，不等待。
9. 运营商造成的链路断开：按计时器重试（`status` 中有“пауза”行），等待逐次 ×2 直至
   `redial_max_holdoff`，客户端无需手动操作即可恢复；`lcp_echo_interval`/
   `lcp_echo_failure` 的 LCP echo 不会断开正常链路（与 BRAS 的真实行为核对：
   某些整形器会丢弃 echo）。
10. 真实客户端上的 `net30`（S13 任务卡，默认模式）：macOS（主要客户端）和 Windows——
    客户端获得掩码 `255.255.255.252` 和邻居网关，能看到网关和外部地址，运营商 /24
    中的邻居可通过网关访问（net24 中它们无法访问）；活动会话的模式变化最迟在租期届满时
    被客户端采用；同一网桥上的两个 /30 互不干扰；模 4 为 `…​.0/…​.3` 的地址按 net24
    处理（“状态”中显示一行）。

## 10. 边界

* 寻址模型按会话定义（§5.1）：`net30`（默认，S13 任务卡）——客户端获得 /30，
  设备占用块中第二个可用地址；`net24`——原来的 /24，网关为 `<IP/24>.1`；
  `strict32`——/32 + 121/249 路由。计算集中在一个函数 `pb_addr_plan`
  （内部为 `pb_net30`/`pb_net24`），会话建立和 dnsmasq 生成器都使用它。
  使用其他掩码（非 /24 派生）的运营商子网需要额外开发。设备地址与客户端地址不可能重合：
  net24 中 IP 为 `X.Y.Z.1` 时网关采用 `X.Y.Z.254`（第 7 节），net30 中采用块中第二个可用地址。
  如果一个会话的网关地址与另一个会话的客户端地址重合（包括同一 /30 块中的两个会话），
  `pb_addr_conflict` 会捕获冲突：第二个会话不配置地址，原因写入日志/状态（§5.1）。
* 引擎内部格式（`.sessions.gen`、状态文件）使用 TAB 分隔——不支持登录名/密码中的控制字符
  （PPPoE 凭据中不会出现；支持引号和 `|`，见第 4 节）。
* 最后一个八位组为 `0`（/24 网络地址）和 `255`（/24 广播地址）的会话地址无法纳入 /24：
  使用这种地址的客户端无法工作（自身就是广播地址），因此会话不会建立并会向 syslog
  写入消息，其记录也不会进入客户端网段的 DHCP 配置——否则空的 `dhcp-range` 会破坏所有客户端的
  DHCP（t_b6ce6e7a 复审备注，验证为 T23）。运营商不会分配这种地址；这是退化情况。
  net30 还增加模 4 为 `…​.0`/`…​.3` 的地址（自身 /30 的网络地址/广播地址）：
  会话不会被拒绝，而是按 net24 处理（降级，§5.1）。
* 客户端网桥上的 `proxy_arp` 模拟“共享 /24”（客户端将邻居视为 on-link）。
  **默认值为 `0`**：启用 `proxy_arp` 时，设备会响应运营商 /24 中其他地址的 ARP，
  客户端（macOS）会认为分配给它的地址已被占用——DHCPDECLINE 循环，客户端最终没有地址
  （2026-10-15 实机验收，docs/zh-CN/troubleshooting.md）。只在明确理解后果时启用
  （`option proxy_arp '1'`）。在 `net30` 模式下，客户端只把自己的 /30（自身和网关）
  视为 on-link；在 `strict32` 下只把自身地址视为 on-link——完全看不到运营商 /24 的“邻居”
  （这就是严格模式的代价）；网关 `<IP/24>.1` 位于客户端 /32 之外，因此到网关的路由由
  客户端 DHCP 栈自行设置（dhcpcd/systemd-networkd——“on-link”，Windows——根据选项 249）。
  不理解 121/249 的客户端会保留 /32 地址和选项 3——无法工作：此类客户端应保留在 `net24`
  （模式按会话设置）。
* 重试等待（§2.1）和失败计数器位于 `/tmp`，无法跨重启保留：重启后 netifd 正常建立会话，
  错误密码再次触发 `redial_auth_holdoff`。等待期间，会话的自动建立被抑制
  （netifd 中为 `autostart=false`）——如果管理员需要立即拨号，可使用引擎的
  `reload`/`apply`（或手动 `ifup <会话>`）。
* 管理网段流量不会路由到会话中（2026-10-13 决策第 4 项）：只有 `lan→wan` 转发。
* 设备建立 N 个会话，并在 main 表中获得默认路由（netifd 的标准行为）——这用于设备自身流量
  （NTP），不影响客户端：客户端路由位于独立的 100+N 表中。

## 11. 故障诊断（S8 任务卡）

无需通过 SSH 翻查历史即可看到故障原因——三个入口，全部基于同一组数据：

1. **LuCI，“诊断”选项卡**（`view/pppoe-bridge/diagnostics.js`）：
   `logread` 中标签 `pppd|pppoe-bridge|pppoe-relay|dnsmasq|netifd|usbgadget`
   的最新行，引擎状态（`/etc/init.d/pppoe-bridge status`），会话状态
   （up/down、IP、最近一次失败原因及可读文本），中继和 USB gadget 状态，
   procd 中的服务注册（`config.change` 触发器是否就位，即“Save & Apply”是否有效）。
   数据由 rpcd 插件收集（ubus 方法 `pppoe-bridge.diagnostics`）；
2. **CLI**：`/etc/init.d/pppoe-bridge doctor`——汇总（会话、带租约的绑定、中继、
   最近一次失败、日志末尾）并提示应检查的位置；
3. **docs/zh-CN/troubleshooting.md**——根据实机验收材料整理的
   “症状 → 原因 → 处理方法”表（decline 循环、DHCP `parse error`、USB-WiFi 供电不足、
   macOS 上的 RNDIS 等）。

原因标记（`auth|timeout|peer|decline|dnsmasq|relay|device|none`）由两套实现计算：
`common.sh` 中的 `pb_diag_token`（用于 `doctor`）和 rpcd 插件中的解析器（用于选项卡）；
`tests/procd-doctor-test.sh` 确保二者解析一致（同一批日志样本通过两个入口），
避免 Web 和 SSH 显示不同原因。

## 12. WAN 上的客户端 MAC：macvlan-spoof（S10 任务卡）

带 `option client_mac_mode '1'` 的会话**不在运营商端口上建立，而在 macvlan 接口
`pvmacN` 上建立**，并使用绑定到该会话的客户端 MAC。BRAS 看到的 discovery
（PADI/PADR）和会话本身都来自客户端设备的 MAC——就像客户端直接连接到线路一样。
Alexander 于 2026-10-16 作出的决策见 `docs/zh-CN/decisions.md` 第 11 项；动机是：
每个会话在 WAN 上有自己的 MAC（绕过运营商“每 MAC/端口的会话数”限制，运营商按设备
记录会话），并在 BRAS 无法正确处理来自同一 MAC 的多个会话（Host-Uniq）时，为 discovery
解复用提供备用路径。

### 12.1 生成哪些内容

对于 spoof 会话，`pb_gen_network` 向 `/etc/config/network` 添加两个配置节
（macvlan 由 **netifd 自身**以声明方式创建——引擎不执行自己的 `ip link add`）：

```uci
config device 'pvmac1'          # 名称 = pvmac + 已启用会话的编号（1..4）
	option pbridge '1'      # 引擎标记（不改动其他配置节）
	option type 'macvlan'
	option name 'pvmac1'
	option ifname 'eth0'    # settings.wan_device
	option macaddr '02:00:00:00:00:05'   # 所绑定客户端的 MAC

config interface 'wan1'
	option proto 'pppoe'
	option device 'pvmac1'  # 代替 eth0
	...
```

为什么这些就足够（已根据镜像中对应版本的源代码并在真实 6.12 内核上验证——
`tests/spoof-netns-test.sh`）：

* netifd（`devices/macvlan.c`：`system_macvlan_add` = `RTM_NEWLINK` +
  `IFLA_LINK` + `IFLA_ADDRESS`；未指定模式 → 内核默认 VEPA）会在建立 pppoe **之前**
  在运营商端口上创建 macvlan——接口会等待设备的 `DEV_EVENT_ADD`；
* `ppp.sh`（`proto_pppoe_setup "$config" "$iface"`）向 pppd 传递 `nic-pvmac1`——
  pppd 正是在 macvlan 上打开 PPPoE socket，因此 discovery/session 帧的源 MAC
  是客户端 MAC；
* 只要 macvlan 存在，内核就让运营商端口保持 promisc 模式
  （`macvlan_open` 中的 `dev_set_promiscuity`），因此 BRAS 发往客户端 MAC 的应答
  能到达 macvlan（`macvlan_handle_frame` 按目的地址处理），而端口自身的 PPPoE socket
  会忽略这些帧（pppd：`h_dest != myEth`）。

名称 `pvmacN`：N 是已启用会话中的会话编号（与表 `100+N` 和优先级 `2000+N` 相同），
因此名称在重新生成之间保持稳定，并且在 ≤4 个会话时不超过 6 个字符
（IFNAMSIZ−1 = 15——余量很大）。引擎会拒绝以 `pvmac` 开头的会话名称：
这种名称的网络配置节会与设备名称冲突。

### 12.2 验证：会话状态

模式计划由 `pb_spoof_plan`（`common.sh`）计算——它是**唯一**事实来源：配置节生成、
中继 WAN 单向过滤器的 MAC 集合（§12.6）以及 `status`/`doctor`/LuCI 行都以此为准。
每个已启用会话的状态如下：

| 状态 | 何时出现 | 引擎行为 |
|---|---|---|
| `ok` | 模式已启用，恰好一个绑定，MAC 可用 | 生成 macvlan 及其上的 pppoe 配置 |
| `waiting` | 模式已启用，但没有绑定 | **不建立**会话，这是正常的“等待绑定”状态，不是错误（完全没有网络配置节） |
| `invalid` | 有绑定，但无法与其一起启用该模式 | **不建立**会话，原因写入 syslog 和状态（`spoof.<会话>`） |
| `off` | 模式关闭（默认） | 在运营商端口上建立普通会话 |

硬性要求（违反 → `invalid`，不建立会话）：

* **恰好一个绑定**——一个会话有多个 `config binding` 时，禁止使用
  `option client_mac_mode`：无法确定应使用谁的 MAC。在普通模式下，第二个绑定仍只是被忽略并记录日志；
* 绑定 MAC 必须为 **unicast**（第一个八位组的位 0 = 0），不能是 broadcast
  （`ff:…`）、全零（`00:…`）或 R2S 自身的 MAC（`eth0`、`eth1`、`br-lan`、
  `usb0`、`br-mgmt`，以及设置中的 `wan_device`/`lan_device`——MAC 从
  `/sys/class/net/<if>/address` 读取）；
* MAC 在 spoof 会话之间必须**唯一**。如果同一 MAC 被写入两个 spoof 会话，
  则**两个会话都拒绝**（fail-closed）：选择“文件中的第一个”会是随意猜测。

处于 `waiting`/`invalid` 的会话不会在 `/etc/config/network` 中获得配置节，
因此 netifd 不会建立它；引擎还不会为它安排重拨等待
（`pb_redial_event` 检查 `pb_session_wanted`），并在它此前已建立的情况下清除残留规则/地址。

### 12.3 在活动会话上更改绑定 MAC

活动 macvlan 的 MAC 不能直接更改；当 `device` 配置节中的 `macaddr` 改变时，
netifd 会重新创建设备（`macvlan_reload` → `DEV_CONFIG_RESTART`），但这发生在网络重新加载
**之后**——此时 pppd 仍持有指向已删除设备的 socket。因此，`pb_reload_config`
（LuCI“Save & Apply”通过 procd 触发器以及 `vim` + `reload` 的公共路径，§3.1）
会执行显式重启：

1. `pb_spoof_reset_plan` 查找设备/MAC 将与计划不一致的会话（绑定改变、模式启用/禁用、
   会话组成移动了 `pvmacN` 编号、会话不再建立）；
2. 在重新生成**之前**对会话执行 `ifdown`（netifd 清除 `autostart`）；
3. `pb_gen_network` 重写 `config device`（新 MAC）和接口的 `option device`，
   执行 `network reload`——netifd 重新创建 macvlan；
4. **之后**对应当建立的会话执行 `ifup`。

`tests/pppoe-engine-test.sh`（T37）和 `tests/procd-doctor-test.sh`（P3б）确保
`ifdown → reload 网络 → ifup` 的顺序；内核行为（使用新 MAC 重新创建的 macvlan
确实能建立会话）由 `tests/spoof-netns-test.sh` 验证。如果没有任何变化，reload 不会触碰会话。

### 12.4 其他边界情况

* **删除绑定**（或将其移到另一个会话）→ 会话拆除，进入“等待绑定”状态，
  移除 macvlan 配置节，不安排重试。
* **客户端离线 / 租约到期**——**不触碰**会话：绑定是管理实体，不依赖客户端是否在线。
  `doctor` 会显示警告 `привязанный MAC не виден в арендах`。
* **客户端更改了 MAC**（手机/笔记本电脑上的随机化）：绑定仍指向旧 MAC →
  会话继续在 WAN 上使用**旧** MAC，使用新 MAC 的客户端不会获得 IP（binding 不匹配）——
  这是 S2 行为，不是回归。`doctor`/“诊断”会显示未知 MAC 警告。
* **来自 BRAS 的 PADT/断开**——在同一 macvlan 上执行标准 pppd redial：MAC 和设备不变，
  无需重新创建，`redial_*`（§2.1）与普通会话相同（T42）。
* **启动**——`device`/`interface` 配置节在 `pb_boot_config` 中生成
  （S18，在 netifd S20 之前），netifd 按标准顺序创建 macvlan 和 pppoe——无竞态。
* **混合模式**——普通会话保留在 `eth0` 上，与 spoof 会话并行工作
  （`eth0` 因 macvlan 进入 promisc 不会妨碍任何人：端口的 pppd 按目的地址过滤帧）；
  DHCP/L3 不变。
* **L3 不变**：DHCP 分配、policy-routing `/32`、MSS-clamp、`addr_mode` 均相同；
  LAN 上的客户端在 `br-lan` 上使用自己的真实 MAC，spoof-MAC 只存在于端口的 macvlan 上
  （L2 网段互不连接）。

### 12.5 中继的 WAN 单向过滤器（S9 ↔ S10 冲突）

中继的 WAN 单向过滤器（`docs/zh-CN/pppoe-relay.md` 中的“过滤器”一节）通过
**运营商端口 ingress** 上的 hook 执行——即在帧交付到 macvlan 之前。当规则中只有端口 MAC 时，
BRAS 发往 spoof 客户端 MAC 的应答会被丢弃，**启用的中继会断开 spoof 会话**。因此，
“允许通过”的集合根据同一模式计划构建：

```
add rule netdev pppoe_relay_wan ingress ether type { 0x8863, 0x8864 } \
	ether daddr != { <端口 MAC>, <MAC spoof1>, … } drop
```

每次应用中继时都会重建该集合——即引擎 `reload`（修改绑定）和网络事件发生时；
spoof-MAC 列表为空时，使用旧形式的规则（仅一个端口 MAC）。检查：
`tests/relay-test.sh`（R21），真实内核——`tests/relay-wan-netns-test.sh`
（步骤 8：没有 spoof-MAC 时，发往客户端 MAC 的帧无法到达 macvlan；加入后可以到达；
其他地址仍被丢弃；在真实守护进程场景中——“三者均存活”）。

### 12.6 诊断

* `status`（CLI 和“状态”选项卡）：spoof 会话显示
  `WAN-MAC <mac> (macvlan pvmacN)`，等待绑定的会话显示 `ждёт привязки`，
  拒绝的会话显示 `отказ валидации (<原因>)`；
* `doctor`（CLI）和“诊断”选项卡：macvlan 状态（设备存在/不存在）、macvlan MAC 与绑定 MAC
  是否一致（通过 sysfs），以及警告 `привязанный MAC не виден в арендах`；
* 模式状态位于 `/tmp/pppoe-bridge/spoof.<会话>`
  （`SPOOF_STATE`、`SPOOF_MAC`、`SPOOF_DEV`、`SPOOF_REASON`）——rpcd 插件按原样读取，
  ucode 中没有第二份验证逻辑；
* “诊断”/`doctor` 不替代失败原因：`invalid` 是配置拒绝（不看日志也可见），
  `waiting` 是正常等待。

### 12.7 检查

| 检查 | 覆盖内容 |
|---|---|
| `tests/pppoe-engine-test.sh` T34–T44 | 配置节生成、所有禁止条件、“等待绑定”、活动会话上的绑定更改/删除和模式关闭（ifdown→reload→ifup 顺序，`device` 恢复为运营商端口）、客户端离线、混合模式、中继的 WAN 单向过滤器、断开/redial、名称 `pvmacN`、status/doctor |
| `tests/spoof-netns-test.sh` | 真实内核：根据生成的配置节创建 macvlan、带客户端 MAC 的 PPPoE 帧（BRAS 日志 + tcpdump）、旁边的普通会话、绑定 MAC 更改 |
| `tests/relay-wan-netns-test.sh` 步骤 8 | 带 spoof-MAC 的 WAN 单向过滤器：BRAS 应答到达 macvlan，其他地址被丢弃 |
| `tests/relay-test.sh` R21 | 更改/删除绑定和关闭模式时重新生成 WAN 单向过滤器集合 |
| `tests/dhcp-netns-test.sh` C7 | DHCP 不变：spoof 会话的客户端获得自身会话的 IP |
| `tests/luci-app-test.sh`、`tests/luci-views` | 插件返回 `client_mac_mode`/`spoof`，选项卡显示 WAN-MAC、“等待绑定”和拒绝 |
| `tests/procd-doctor-test.sh` P3б | “Save & Apply”（procd 触发器）生成 macvlan 并重启会话 |
| `build/verify_image.sh`、`build/build.sh`、`build/config.seed` | 镜像中有 `kmod-macvlan`（macvlan.ko） |

### 12.8 边界

* 客户端 MAC **在 WAN 上对运营商可见**——这正是该模式的目的；在客户端网段
  （`br-lan`）中，客户端仍使用自己的 MAC，L2 网段互不连接。
* 该模式不会向运营商“隐藏”客户端，也不会改变 RADIUS 记账：从 BRAS 的角度看，
  这是使用客户端 MAC 的设备。
* 一个 MAC 对应一个 spoof 会话（唯一性）；一个客户端不能服务两个 spoof 会话。
* macvlan 的 MAC 只能通过重新创建设备来更改——因此更改绑定总是会重启会话
  （短暂断开，新 IP 按 §2 的标准 IP 更改路径处理）。
* 内核必须支持 macvlan（`kmod-macvlan`，镜像中已包含）；目标内核构建时未启用
  `CONFIG_MACVLAN`，因此该模块是必需的。

## 13. 按绑定进行 WAN→LAN 入站转发（S12、S15 任务卡）

### 13.1 目的

设备是透明桥：客户端获得会话的公网 IP，并自行负责其防火墙。当转发只有 `lan→wan` 时，
“透明性”是单向的：客户端的出站连接可用，但**发往其公网 IP 的入站连接**
（VNC/SSH/Web、ping）会被 `wan` 区域策略（`forward REJECT`）阻断。
`conntrack established/related` 只覆盖客户端发起的流的应答。该缺陷由 2026-10-17
实机验收发现（从外部完全无法访问）。

S12 任务卡将转发改为可配置项，但仍是**全局**配置（`settings.inbound_mode`
作用于整台设备）。实机验收时，Alexander 指出了不一致之处：客户端有多个，策略各不相同——
一个只需要 VNC，另一个需要完全访问。S15 任务卡将设置移到**每个**绑定中
（`docs/zh-CN/decisions.md` 第 14 项）。

### 13.2 架构

策略位于 `/etc/config/pppoe-bridge` 文件的 `config binding` 配置节中：

```uci
config binding
	option mac '02:00:00:00:00:05'
	option session 'wan1'
	option inbound_mode 'ports'     # all（无此选项） | none | ports
	list inbound_port '5900'         # 端口或范围 '8080-8090'
	list inbound_port '22'
```

| 选项 | 类型 | 值 | 行为 |
|---|---|---|---|
| `inbound_mode` | enum | `all`（无此选项） | 客户端可从外部通过任何端口和协议访问——桥的旧行为，规则带 `proto 'all'` |
| | | `none` | 绑定没有规则：禁止新的入站连接，仅允许客户端出站流的应答通过 |
| | | `ports` | 每条 `inbound_port` 记录对应一个 `config rule`（tcp+udp） |
| `inbound_port` | list | `1..65535` 或 `A-B` | 仅在 `inbound_mode 'ports'` 时读取 |

没有 `inbound_mode` 等同于 `all`（兼容性：S15 之前手动修改的配置保持旧行为）。
`ports` 模式下 `inbound_port` 为空表示“禁止入站”（等同于 `none`）——引擎会写入日志，
但不会拒绝该策略：空列表是有意义的状态。

### 13.3 引擎生成哪些内容

`pb_gen_firewall`（common.sh）在每次 `ifup`/`ifupdate`、`reload` 和 `boot` 时，
使 `/etc/config/firewall` 符合绑定策略。规则**按绑定**设置，并包含 `dest_ip` =
此会话客户端的公网 IP，因此不同客户端的规则互不重叠，策略互不影响：

```uci
# 绑定 A：inbound_mode 'ports'，inbound_port '5900'
config rule 'inb_1_1'
	option name 'inbound-A-1'
	option src 'wan'
	option dest 'lan'
	option dest_ip '198.51.100.25'   # 客户端 A 的 IP（会话 wan1）
	option dest_port '5900'
	option target 'ACCEPT'

# 绑定 B：未设置 inbound_mode → all
config rule 'inb_2_1'
	option name 'inbound-B-1'
	option src 'wan'
	option dest 'lan'
	option dest_ip '198.51.100.9'    # 客户端 B 的 IP（会话 wan2）
	option proto 'all'
	option target 'ACCEPT'
```

* 配置节名称为 `inb_<会话编号>_<规则编号>`。会话编号是其在已启用会话中的位置
  （与 policy-routing 的 `table`/`pref` 相同），因此名称在各次生成之间保持稳定。
  这是**引擎的命名空间**：绑定消失、会话拆除或端口列表缩短时，引擎会删除这些配置节。
* `option proto 'all'` 仅在 `all` 模式下设置：fw4 将 `all`（`any`/`*`）解析为
  “任何协议”（fw4.uc `parse_proto`），因此所有端口**和 ICMP**（ping）均可通过。
* 在 `ports` 模式下**不设置** `option proto`：fw4 将没有 `proto` 的 `rule`
  解析为 `tcpudp`（`parse_rule`：`proto: [ "protocol", "tcpudp", … ]`，fw4.uc），
  并创建两条规则——`tcp dport` 和 `udp dport`。这正是管理员写“开放端口 5900”时所需的行为。
* 端口/范围会规范化：去除两端空白和前导零（`' 022 '` → `22`），合并重复项
  （每个唯一端口/范围一条规则）。
* 设备本身**不会因此开放**：区域的 input 策略不变（`wan` REJECT，`lan`——仅 DHCP，
  `mgmt`——22/80/443/DHCP）。这里只涉及发往客户端的转发流量。

### 13.4 规则何时出现和消失

| 事件 | 引擎行为 |
|---|---|
| 会话 `ifup`/`ifupdate`（`pb_session_up`） | 重新计算绑定规则：`dest_ip` = 新 IP；配置变化时执行 `firewall reload` |
| 会话 `ifdown`（`pb_session_down`） | 状态不存在 → 删除此绑定的规则 |
| 删除/禁用绑定（`reload`） | 生成器发现绑定没有会话/没有 IP → 删除规则 |
| `boot`（`pb_boot_config`，S18） | 设置 `wan` 区域并删除旧架构的规则；绑定规则将在 `ifup` 时出现（需要 IP） |
| 引擎 `stop`（`pb_teardown`） | 删除所有 `inb_*` 和旧的 `inbound_N`——不留下开放规则 |

重新生成是幂等的：如果没有任何变化，`pb_gen_firewall` 返回“无更改”，不重新加载 firewall。

规则的存活时间与客户端地址完全相同。无效策略上的冻结（§13.5）不改变这一点：
`ifdown` 和 IP 变化也会删除**具有无效策略的绑定**的规则——否则 firewall 中会留下针对
失效 `dest_ip` 的 `ACCEPT`；运营商把该地址分给另一个客户端后，此规则会绕过那个客户端的策略。

### 13.5 拒绝无效策略

无效值**不会被默认值替代**——否则拼写错误可能静默开放所有入站
（`portz` → `all`），或关闭客户端（用 `0` 代替端口）。拒绝**仅作用于该绑定**：
不按其策略添加新规则，不覆盖现有规则——但客户端地址已不存在时也不会保留现有规则。
只有在会话已建立且规则的 `dest_ip` 与其当前 IP（`PB_ST_IP`）一致时，冻结才保护规则：
`ifdown` 或 IP 变化后，规则被删除，且不添加新规则（没有可按拼写错误添加的内容）——
否则 firewall 中会留下针对失效地址的 `ACCEPT`；运营商把地址分给另一个客户端后，
它会绕过那个客户端的策略。其他绑定的策略照常应用。原因写入 syslog
（标签 `pppoe-bridge`），并在 `status`/`doctor` 中重复显示：

| 值 | 拒绝原因 |
|---|---|
| `inbound_mode 'portz'` | `inbound_mode 'portz' некорректен (all\|none\|ports) — привязка <mac> (сессия <名称>)` |
| `inbound_port '0'` / `'65536'` | `inbound_port '…' некорректен (порт 1..65535 или диапазон A-B) — привязка <mac> (сессия <名称>)` |
| `inbound_port '8090-8080'` | 同上（范围起点大于终点） |
| `inbound_port '22 23'` | 同上：内部带空格的记录是一条记录，不是两个端口 |
| `inbound_port '8080-'`、`'8080-8090-1200'` | 同上（截断/多余连字符） |

一个无效端口会使该绑定的**整个**策略失效（而不是“跳过该行”）：管理员必须看到没有任何规则
被应用，而不是误以为端口已开放。`wan` 区域列表（带会话的 `list network`）的生成与入站策略是否有效无关。

查看结果：

```sh
uci show pppoe-bridge | grep -E 'inbound_mode|inbound_port'
uci show firewall | grep 'inb_'
/etc/init.d/pppoe-bridge status | sed -n '/входящие/,/dnsmasq/p'
/etc/init.d/pppoe-bridge doctor | sed -n '/входящие/,/procd/p'
logread | grep 'входящий форвардинг'
```

`status` 打印每个绑定的策略，`doctor` 打印策略**和实际规则**
（`dest_ip`、端口、proto），并在会话尚未建立时说明没有规则。

### 13.6 从 S12 架构迁移

S12 留下的配置（`settings` 配置节中的 `option inbound_mode` + `list inbound_port`）
无需修改即可继续工作：

* 旧设置作为没有自己 `inbound_mode` 选项的绑定的**已弃用默认值**读取；
  绑定自己的选项整体优先于旧设置（模式和端口列表均如此）；
* 日志会写入一行，`status`/`doctor` 和 LuCI 的“绑定”选项卡会显示警告，
  以促使管理员将设置移到绑定中；
* 引擎在第一次生成时就删除旧架构的 `inbound_N` 规则；
* 有意**不**进行“就地”迁移（reload 时将选项写入绑定）：引擎不修改用户配置，
  且交付配置中已不再有 `settings.inbound_mode`（由 `build/validate_overlay.py` 检查）。

### 13.7 一致性与应用

* 镜像中**没有**静态 `wan→lan` 转发。区域 forwarding 会立即允许发往**所有**客户端的
  **任何**入站流量，并覆盖 per-binding 策略。检查脚本 `build/validate_overlay.py`
  将 `wan→lan` 转发视为构建错误，要求 `lan→wan`，并禁止交付配置中出现
  `settings.inbound_mode`/`inbound_port`。旧架构或旧镜像留下的 `wan_lan` 配置节
  会在第一次生成时删除。
* **应用**采用标准方式：LuCI 中的 `Save & Apply`（procd 触发器 `config.change`，§3.1）、
  SSH 中的 `uci commit` + `/etc/init.d/pppoe-bridge reload`，或设备启动。
  只有生成内容发生变化时才重新加载 firewall。
* **LuCI**——“绑定”选项卡：每个绑定有模式下拉列表和动态端口列表，后者仅在 `ports`
  模式下可见；表单使用与引擎相同的规则检查端口，并显示有关已弃用
  `settings.inbound_mode` 设置的警告（`docs/zh-CN/luci-plugin.md` §2.3）。
* **诊断**——rpcd 插件的 `diagnostics` 方法返回 `inbound`
  （带模式/端口/IP 和规则计数器的 `bindings`、`rules`、`unbound`、`legacy`）；
  “诊断”选项卡显示“入站连接（WAN→LAN）”部分。

### 13.8 检查

| 检查 | 覆盖内容 |
|---|---|
| `tests/pppoe-engine-test.sh` T45 | 两个具有**不同**策略的客户端（A `ports 5900`，B `all`）：规则按 `dest_ip` 限定且互不重叠；会话 IP 变化更新 `dest_ip`；端口列表缩短会删除多余规则；`none` 和空 `ports` 删除规则；删除绑定和 `ifdown` 删除规则；仅拒绝具有无效策略的自身绑定（不修改 firewall，原因写入日志/`status`/`doctor`，十种端口拼写错误）；冻结不跨会话保留：`ifdown` 和 IP 变化也会删除无效策略绑定的规则，不添加新规则（K1 修复）；从 `settings` 迁移；删除 `inbound_N` 规则；镜像配置没有规则且没有静态转发；`status`/`doctor` 显示策略和实际状态 |
| `tests/luci-views/views-test.js` B | 绑定表单：`inbound_mode`（默认 `all`，三个值）、`inbound_port`（`depends('inbound_mode','ports')`）、端口/范围检查、从配置节读取策略、已弃用设置警告 |
| `tests/luci-views/views-test.js` C2 | “诊断”选项卡显示入站部分：绑定策略和规则列 |
| `tests/luci-app-test.sh` T3 | 引擎读取表单保存的策略（`aa:bb:cc:dd:ee:ff|wan3|ports|22 8080-8090`），没有选项的绑定为 `all`，并拒绝模式拼写错误 |
| `tests/luci-app-test.sh` S5 | rpcd `diagnostics` 返回 `inbound.bindings`（模式、端口、`rules`）和 `inbound.rules`（规则端口） |
| `tests/procd-doctor-test.sh` D1 | `doctor` 显示绑定策略的拒绝原因及其生效端口 |
| `tests/procd-doctor-test.sh` P2 | boot 阶段（S18，在 firewall 之前）删除 `wan_lan` 和旧的 `inbound_N`，不重新加载尚未启动的 firewall，且不在没有 IP 时添加规则 |
| `build/validate_overlay.py` | 没有静态 `wan→lan`，存在 `lan→wan`，没有 `settings.inbound_mode`/`inbound_port`；值格式 |

### 13.9 边界

* 这**不是 DNAT，也不是向另一台主机转发端口**：规则允许通过客户端自己的公网 IP
  访问网桥后的客户端。不支持“WAN 端口 → 另一个 LAN 地址”的重定向
  （客户端没有私有地址——设备中完全没有 NAT）。
* `ports` 仅在指定端口上开放 TCP/UDP。此模式下 ICMP（ping）不能通过——
  诊断链路需要 `all` 或单独的 `proto icmp` 规则。
* 策略绑定到客户端 IP：会话未建立时没有规则；IP 变化时，规则在同一个 `ifup`
  中迁移到新地址。
* 更改模式不会断开已建立的连接：conntrack 记录会保留到超时。`none` 之后的新连接无法通过。
* 该模式不替代客户端防火墙：设备只是停止过滤发往客户端的转发流量；
  客户端监听什么、向谁应答，由客户端自行决定。

## 14. WAN 抖动：会话重拨错开（S16 任务卡）

### 14.1 `eth0` 抖动时发生什么

抖动是运营商端口短暂丢失 carrier：重新插拔跳线、链路接触不良、上游设备重启。过程如下：

1. carrier 丢失 → netifd 拆除此端口上**所有**会话的 PPPoE 接口
   （包括 macvlan spoof 会话——它们也挂在同一个 `eth0` 上），并对每个会话发送 hotplug
   `ifdown`（S16 任务卡的动因：`eth0` 抖动时所有会话同时断开）；
2. 引擎 hotplug 在每次 `ifdown` 时执行 `pb_session_down`（移除网关地址、规则、路由、ARP、
   DHCP 分配、MSS-clamp）和 `pb_redial_event`；
3. `pb_redial_event` 安排等待并抑制自动建立（会话 `ifdown` → netifd 中
   `autostart=false`）——否则 netifd 会立即开始拨号；
4. carrier 恢复：每个计时器在各自期限通过 `ubus call network.interface.<会话> up`
   建立自己的会话；
5. 会话建立（运营商可能分配不同 IP）→ hotplug `ifup` 重新生成地址、规则、DHCP 分配
   和入站规则（§2、§13）。

S16 任务卡要解决的缺陷：所有会话的等待时间相同，抖动后所有会话的 PADI 会同时成批发出。
四个 PADI 并不多，但链路接触不良时会反复出现突发，BRAS 的泛洪限制器可能开始在数分钟内
丢弃来自此 MAC 的 discovery：会话将完全无法建立。防止封禁的等待机制（S2-ДОП）没有覆盖
这种情况——它不会错开同时开始的会话。

### 14.2 机制：每个会话自己的 holdoff

公式（i 为**已启用**会话的编号，1..N：与 policy-routing 表 `100+i` 和入站规则使用相同编号，
因此在重新生成之间保持稳定）：

```
普通断线：  base_i = min(redial_holdoff      + (i−1) × redial_stagger, redial_max_holdoff)
auth 失败： base_i =      redial_auth_holdoff + (i−1) × redial_stagger

第 n 次尝试前的等待：  delay_i(n) = min(base_i × 2^(n−1), redial_max_holdoff)
```

也就是说，会话的初始 holdoff 错开 (i−1) 个步长，之后等待时间从**自己的** base_i
开始 ×2 增长——不会出现“追赶”其他会话的情况。以默认值（`redial_holdoff` 5、
`redial_stagger` 3、上限 300）和四个会话为例：

| 会话 | 第 1 次等待 | 第 2 次 | 第 3 次 | 第 4 次 | … |
|---|---|---|---|---|---|
| wan1 | 5 | 10 | 20 | 40 | … 直至 300 |
| wan2 | 8 | 16 | 32 | 64 | … 直至 300 |
| wan3 | 11 | 22 | 44 | 88 | … 直至 300 |
| wan4 | 14 | 28 | 56 | 112 | … 直至 300 |

值写入的位置：

* `proto pppoe` 配置节中的 `option holdoff`——此会话的初始 holdoff。
  `ppp.sh` 将其传给 pppd（`holdoff N`），如果以后把会话切换到 `persist`，它会生效（§7）；
  同时，它也是配置中可见的意图说明；
* 引擎自己的计时器（`pb_redial_delay` 使用会话基数）——实际控制重拨节奏的是它，
  因为 pppd 未启用 `persist`（§7）。

为什么默认步长为 3 秒：

* pppd 等待 PADO **5 秒**（ppp-2.5.2 `pppd/plugins/pppoe/pppoe.h` 中的 `PADI_TIMEOUT`；
  每次失败后 discovery 超时加倍——`discovery.c`）。小于此窗口的步长会把下一会话的第一个
  PADI 放在前一会话的等待期内：BRAS 不会看到同一时刻的一批帧，而恢复仍保持在相同时间量级；
* 步长大于一秒，使相邻会话的帧不会落入 BRAS 的同一个处理间隔；
* 在基础等待为 5 秒时，四个会话错开 9 秒——对泛洪限制器有明显作用，对客户端则几乎无感。

该值可配置（`0..60`）：`0` 关闭错开——恢复旧行为。

### 14.3 抖动期间的中继 WAN 单向过滤器

抖动不会移除过滤器的 netdev 表：只有中继关闭和引擎 `teardown` 时才调用
`pb_relay_wan_guard_clear`，会话事件只修改 MSS-clamp 的 `inet` 表。carrier 恢复后，
wan/lan hotplug（`pb_relay_iface_event` → `pb_relay_apply`）在一个事务中重新设置过滤器——
不存在“过滤器已移除、规则尚未就位”的窗口（§13.7，S9）。

### 14.4 诊断

* `status`：行 `переподключение: пауза 5s ×2 до 300s, сдвиг 3s на сессию,
  после отказа аутентификации 600s`；
* 行 `пауза: wan_i причина fail повтор через N с`——抖动时各会话期限**不同**，
  这是正常的（错开），不是故障；
* 如果需要同时拨号（例如 BRAS 不能很好处理拉长的恢复过程）：
  `option redial_stagger '0'` + `reload`；
* 一个会话已建立，而相邻会话仍在等待——这是设计行为；等待
  `(i−1)×redial_stagger` 秒或执行引擎 `reload`。

### 14.5 检查

| 检查 | 覆盖内容 |
|---|---|
| `tests/pppoe-engine-test.sh` T47 | 生成：各会话的 `option holdoff` 不同且单调（`holdoff + (i−1)×stagger`），禁用会话时重新计算编号（与 `table`/`pref` 相同），`stagger 0` 不错开，初始等待受 `redial_max_holdoff` 限制，从会话自己的等待开始 ×2 增长，auth 等待带错开 |
| `tests/pppoe-engine-test.sh` T48 | 模拟抖动（netifd mock）：所有四个会话进入 down，等待不同且单调，全部抑制自动建立，carrier 恢复后每个会话在各自期限恰好拨号一次，没有会话丢失（全部四个会话的规则和 DHCP 分配），中继的 WAN 单向过滤器经受住抖动 |
| `tests/pppoe-engine-test.sh` T49 | 重拨后的 IP 变化（S2 回归）：规则、ARP、DHCP 分配和入站规则跟随新地址，无旧记录，租约重置 |
| `tests/pppoe-engine-test.sh` T50 | 负向对照：`stagger 0` 关闭错开，设置中的垃圾值 → 默认值和日志记录，未知会话不错开，会话不早于自己的等待时间拨号，auth 等待不因错开而缩短 |

### 14.6 边界

* 错开是**确定性的**（按会话编号），不是随机 jitter：可复现、可验证。代价是并非同时断开的会话
  也按自己的编号而不是按断开顺序获得等待时间。
* `redial_max_holdoff` 会使后续尝试的等待时间相等（公式中的 `min()`）：几次加倍后都会达到上限。
  这是上限的属性，不是缺陷：关键是错开第一次突发。
* 错开不改变失败计数器和“是否重试”的决定——只改变第一次尝试的时间。
* 认证失败也会错开（`redial_auth_holdoff` + (i−1)×步长）：防封禁能力不会减弱
  （等待不短于基础值），但相邻会话的第一次尝试会晚几秒。
* 等待期间，会话的自动建立被抑制；如需提前拨号——执行引擎 `reload`/`apply`
  或手动 `ifup <会话>`（§2.1）。

## 15. LAN 端口抖动时的生存能力（S17 任务卡）

### 15.1 什么会丢失，什么不会

客户端端口抖动包括重新插拔电缆、交换机重启、USB 适配器 `eth1`（RTL8153）重新枚举。
逐项分析（已在 `tests/lan-flap-netns-test.sh` 的真实内核上验证）：

| 对象 | 抖动时的结果 | 原因 |
|---|---|---|
| 客户端租约 | **保留** | 文件 `$PB_DNSMASQ_LEASES`（tmpfs），丢失 carrier 时 dnsmasq 不会重写它 |
| dnsmasq 实例 `clients` | **保留** | procd 下的独立进程（`respawn`），`--bind-dynamic` 自行跟踪接口地址；仅在配置变化时重启 |
| 分配配置 | **保留** | 文件 `$PB_DNSMASQ_FILE`，由引擎生成 |
| `br-lan` 上的网关地址 | **丢失 carrier 时保留** | 管理状态为 up 的设备不会因 carrier 丢失而失去地址 |
| policy-routing（`ip rule` + 表 `100+i`） | **保留** | 规则和路由不绑定 carrier |
| 客户端静态 ARP | 随端口一起**被内核移除**（即使 `nud permanent`） | 网桥最后一个端口离开时的内核行为；通信不会中断——第一个返回数据包通过普通 ARP 解析 |
| **重新创建** `br-lan` 后的地址和 ARP | **消失** | `br-lan` 是 netifd 设备：netifd 随最后一个端口删除网桥并重新创建，而网关地址和 ARP **仅**由引擎设置（UCI 中没有） |

最后一行就是此任务卡存在的原因。没有网关地址时，dnsmasq 不处理该范围：它在此网络中没有地址，
客户端什么也得不到（日志为 `DHCP packet received on br-lan which has no address`；
已在 netns 中验证）。没有静态 ARP 时，返回流量通过普通 ARP 查找客户端——可以工作，
但会失去对不响应单播探测的客户端的保护（§2）。

### 15.2 机制：`pb_lan_reconcile`

恢复不是依据配置，而是依据**已建立会话的状态**
（`$PB_STATE_DIR/session.*`：IP、网关、掩码、绑定 MAC、路由表、pref）：

1. 网关地址 `addr replace <网关>/<掩码> dev <lan_device>`——如果不存在；
2. 客户端静态 ARP（`neigh replace <IP> lladdr <MAC> nud permanent`）；
3. 路由 `default dev <隧道> table 100+i` 和规则 `from <IP>/32 lookup 100+i`——
   如果丢失（仅在不存在时添加规则：`ip rule add` 不会去重）；
4. DHCP 分配：`pb_apply_dnsmasq`（文件未变——不触碰实例）；
5. dnsmasq 进程监控——`pb_dnsmasq_ensure`（§15.3）；
6. `lan_device` 上的 `rp_filter=2`（以及已启用时的 `proxy_arp`）——
   重新创建的网桥会将 sysctl 重置为默认值；
7. MSS-clamp（`pb_nft_apply`）。

该函数是幂等的：每一步都先检查实际状态（`pb_lan_addr_present`、`pb_lan_rule_present`、
`pb_lan_route_present`），只写入缺失项。重复调用不会复制地址和规则，也不会重启任何服务。

调用点是 `/etc/hotplug.d/iface/99-pppoe-bridge`：当拥有 `settings.lan_device` 的接口
发生 `ifup`/`ifupdate` 时（镜像中 `lan` → `br-lan`；名称通过 `pb_iface_for_dev`
查找，与中继相同）。在 `ifdown`/`free` 时，引擎只写一行日志：会话状态保留，
由下一次建立负责恢复。不触碰其他接口（`pb_lan_iface_event`）。

### 15.3 dnsmasq：为什么抖动时不重启它

`clients` 实例是独立进程（`/etc/init.d/dnsmasq` → procd，`respawn`），
带 `--bind-dynamic`：接口地址出现/消失时，dnsmasq 自行打开/关闭 socket，无需重启。
因此，只有生成的文件发生变化（`pb_gen_dnsmasq` 返回 0）时，`pb_lan_reconcile`
才重启服务，而抖动不会改变配置。租约保存在文件中，即使重启也能保留。
dnsmasq 自身也没有网桥事件重启：`dnsmasq.init` 中的 `add_interface_trigger`
只订阅带 `ignore 0` 的 `config dhcp` 配置节，而镜像中的 `config dhcp 'lan'`
为 `ignore '1'`（客户端网段的 DHCP 由 `clients` 实例而不是 `lan` 配置节处理）。

监控函数 `pb_dnsmasq_ensure` 解决另一个漏洞：procd 只会重启**崩溃的**进程，
通过命令停止的实例（应用过程被中断、手动 `stop`）或被 OOM 杀死的实例不会自行恢复。
检查 pid 文件 `/var/run/dnsmasq/dnsmasq.clients.pid` + 进程名（`comm = dnsmasq`），
避免重启后的 pid 被误认为属于其他进程；不存在时执行 `start clients`。
租约在文件中，因此启动不会丢失任何内容。

### 15.4 诊断

* `status`：行 `dnsmasq: инстанс 'clients', конфигурация …`；恢复后，日志写入
  `lan: LAN-сторона восстановлена по состоянию сессий (адресов N, ARP N, правил N; сессий N)`；
* 网桥缺少地址可在 `doctor`/日志中通过 dnsmasq 行
  `DHCP packet received on br-lan which has no address` 看出（这不是 dnsmasq 故障——
  原因标记仍为 `none`，通过恢复地址修复，§15.2）；
* 手动检查：`ip addr show dev br-lan`（网关地址）、`ip neigh show dev br-lan`
  （客户端 ARP）、`ip rule show` 和 `ip route show table 101`（policy-routing）；
* 如需手动恢复 LAN 侧而不等待事件：`/etc/init.d/pppoe-bridge apply`
  （根据活动会话重新应用地址、ARP、规则和 sysctl）——或在已加载库的 shell 中调用
  `pb_lan_reconcile`（hotplug 也执行此操作，并额外监控 dnsmasq 进程）；

### 15.5 检查

| 检查 | 覆盖内容 |
|---|---|
| `tests/pppoe-engine-test.sh` T51 | 网桥抖动（netifd mock）：根据状态恢复网关地址和 ARP，恢复规则和路由；租约和分配文件不变，不重启 dnsmasq 实例；重复调用逐位不产生任何变化；已拆除的会话不会恢复；监控能启动已停止的实例而不触碰活动实例；hotplug 仅在网桥事件时调用恢复 |
| `tests/lan-flap-netns-test.sh` | 真实内核：netns 中真实的 dnsmasq 和 udhcpc。C1——引擎构建 LAN 侧，绑定的 MAC 获得会话 IP；C2——忽略其他 MAC；C3——端口抖动：dnsmasq 不退出（pid 相同），地址/规则/路由和租约经受住 carrier 丢失，恢复后再次分配租约，通过恢复机制还原 ARP；C4——重新创建的网桥：**负向对照**（不恢复时客户端什么也得不到，dnsmasq 日志中有“which has no address”）；C5——恢复：再次分配同一租约，dnsmasq 未重启（bind-dynamic 已采用地址） |

### 15.6 边界

* `pb_lan_reconcile` 不创建网桥：如果 `br-lan` 尚不存在，它会写一行日志并推迟恢复——
  netifd 创建网桥后事件会到来。
* netifd **不会**将 carrier-only 事件交给 `hotplug.d`
  （`interface-event.c`：“no hotplug.d calls for link up”），而 `force_link '1'` 时，
  接口不会因 carrier 丢失而拆除。因此，抖动时丢失的静态 ARP 会在下一次接口事件
  （`ifup`/`ifupdate`）或 `reload`/`apply` 时恢复——不是立即恢复。这不影响通信
  （使用普通 ARP），但对不响应 ARP 探测的客户端存在一个窗口。如果实机验收表明 USB 适配器
  重新枚举后 netifd 也不发送 `ifupdate`，解决办法是在监控中周期性调用 `pb_lan_reconcile`
  （函数已支持：没有状态时为 no-op，重复调用不会复制任何内容）。
* 恢复依赖 `/tmp/pppoe-bridge/session.*`。重启后没有状态——但也没有需要恢复的内容：
  会话会重新建立并自行生成 LAN 侧。
* policy-routing 规则在恢复期间进行切换（仅在不存在时 `rule add`）——
  活动会话不存在无规则的窗口。

## 16. 链路断开后 BRAS 的“残留”会话（S18 任务卡）

### 16.1 BRAS 侧发生什么

PPPoE 会话在 BRAS 上一直存在，直到被显式断开：会话仍存在时，BRAS 会把使用相同登录名的
新登录视为第二个连接。移除会话的标准方法是 PADT 帧，但它**没有保证**：

* PADT 是单个不重传的帧（`ppp-2.5.2`，`pppd/plugins/pppoe/common.c`：
  `sendPADT` → `sendPacket`——一次 `send(2)`；错误只会以 `error sending pppoe packet`
  写入日志，而 `Sent PADT` 无论如何都会打印，因此无法根据日志判断帧是否发出）；
* 链路断开时，帧不会离开设备（没有 carrier，无法传输）；如果线路已经挂起，pppd 甚至不会
  发送 PADT：`pppd/auth.c:753`——`if (devfd >= 0 && the_channel->disconnect)`，
  注释为“XXX we may not be able to do this if the line has hung up!”。
  如果运营商接口已重新创建/关闭（抖动、设备 `ifdown`），通道已经关闭——不会调用
  `disconnect`；
* `kill -9` pppd、卸载 `pppoe` 模块、断电——同样不会有 PADT。

结果：BRAS 会将旧会话保留到**自己的**超时（自身一侧的 LCP echo + RADIUS accounting），
并拒绝我们使用相同登录名发起的新拨号——2026-10-18 在实机上观察到，表现为“已授权”的认证失败。
由此造成的停机以分钟而非秒计。

### 16.2 为什么无法根据拒绝本身识别原因

| 特征 | “BRAS 保留旧会话” | “密码错误” | 可区分？ |
|---|---|---|---|
| pppd 代码 | 19 `EXIT_AUTH_TOPEER_FAILED`（`pppd/pppd.h:112`） | 相同的 19 | **否** |
| netifd 代码 | `AUTH_TOPEER_FAILED`（`ppp.sh`：`19) AUTH_TOPEER_FAILED`） | 相同 | **否** |
| 日志行 | `PAP authentication failed`（`pppd/upap.c:519`）/ `CHAP authentication failed` | 相同 | **否** |
| BRAS 文本 | `Remote message: …`（`pppd-private.h:533`——打印 Auth-Nak 消息） | 也是 `Remote message`，通常为空 | **否**：文本任意，取决于厂商和 RADIUS `Reply-Message`，不能解析 |
| 时序 | LCP 后立即 Auth-Nak | LCP 后立即 Auth-Nak | **否** |

此场景没有其他代码：“已占用”和“密码错误”都是 PAP/CHAP-Nak。因此，S18 任务卡**不会**
假装能够识别拒绝，也不会引入 BRAS 文本解析。区分的不是拒绝，而是**上下文**（见 16.3）。

### 16.3 机制：根据本地上下文使用短等待

引擎在 `/tmp/pppoe-bridge/stale.<会话>` 中为每个会话记录三个事实。
**只有**当曾正常工作的会话非因我方请求而断开时（会话曾有地址，且断开原因不是
`USER_REQUEST`），才会创建该文件，因此正常设备上完全不存在 S18 状态。

| 键 | 何时写入 | 用途 |
|---|---|---|
| `STALE_BROKE_AT` | 曾正常工作的会话断开时，在 `pb_session_down` 中 | 会话**曾工作**（有地址），且非因我方请求断开——正是在这种情况下 PADT 可能未到达 |
| `STALE_CREDS` | 同上 | 断线时登录名和密码的指纹（`md5`）：会话刚刚用于成功认证的凭据不可能突然变成错误。密码本身不写入 `/tmp` |
| `STALE_N` | 安排短等待时 | 此次断开后已使用多少次短等待 |

只有同时满足以下条件，认证失败才被视为类似残留会话：

1. 存在曾正常工作会话的断线标记（`STALE_BROKE_AT`），且不早于
   `redial_stale_window`（默认 600 秒）——“最近的抖动”；
2. 自断线以来登录名和密码**未更改**（`STALE_CREDS`）。

此时按自己的阶梯计算等待时间：

```
base = redial_stale_holdoff + (i−1) × redial_stagger        （默认 60 秒）
cap  = redial_auth_holdoff + (i−1) × redial_stagger         （默认 600 秒）
delay(n) = min(base × 2^(n−1), cap)                          n——短等待的序号
```

也就是说，默认值下为 **60、120、240、480、600、600…**：怀疑成立时不是只进行一次直接尝试，
而是进行多次，直到 BRAS 释放旧会话，之后行为恢复为原来的（`redial_auth_holdoff`）。
成功建立（`pb_session_up` 删除文件）和新的断线都会将短等待计数器归零。

为什么这不会增加发往 BRAS 的 PAP/CHAP 泛洪（任务卡的主要要求）：阶梯**收敛**到
`redial_auth_holdoff`，即只增加四次短等待（第一个会话为 60、120、240、480 秒；
第 i 个会话的每次等待都增加 (i−1)×`redial_stagger`），从第五次等待开始，间隔与以前完全相同。
链路稳定时的密码错误、从零开始的首次拨号、凭据修改和早于窗口的断线完全不会获得短等待——
它们仍像以前一样使用 `redial_auth_holdoff`（600 秒）。另外，`USER_REQUEST`
（管理员停止会话、引擎 `reload`/`apply`、我们为抑制自动建立而执行的 `ifdown`）
不视为断线——不设置标记。

### 16.4 诊断

* 日志（`logread | grep pppoe-bridge`）：`сессия wan1: отказ аутентификации
  после обрыва канала — короткая пауза 60 с (подозрение на залипшую сессию
  BRAS, попытка 1)`；
* `status` 和 `doctor` 在等待行后追加标记 `[отказ после обрыва
  канала: возможна залипшая сессия BRAS, короткая пауза]`；
* `status` 中的策略行还显示新参数：
  `… после обрыва канала — короткая 60s ×2 до неё, окно 600s`。

### 16.5 检查

| 检查 | 覆盖内容 |
|---|---|
| `tests/pppoe-engine-test.sh` T52 | 上下文：会话曾工作 → 断线（`HANGUP`，普通等待 `redial_holdoff`）→ 认证失败产生**短**等待 `redial_stale_holdoff`，而不是 auth 等待；1→2→4 阶梯止于 auth 等待且不再增长；成功建立删除状态（怀疑清除），正常建立不创建文件；短等待期间也抑制 netifd 自动建立 |
| `tests/pppoe-engine-test.sh` T53 | 负向对照：（a）会话从未工作——完整 auth 等待；（b）断开后修改密码——完整；（c）断线早于窗口——完整；（d）`USER_REQUEST`——不是断线，其后的失败——完整；（e）`redial_stale_holdoff`/`redial_stale_window` 中的垃圾值 → 默认值并写入日志 |
| `tests/pppoe-engine-test.sh` T54 | 两个会话抖动：短等待不同（带 `redial_stagger` 错开），`status`/`doctor` 显示标记，等待结束后每个会话恰好拨号一次，引擎 `stop` 清除 S18 状态 |

### 16.6 边界

* **不会**重新发送 PADT：旧会话的 session-id 没有可靠地保存在任何地方
  （它只存在于 pppd 日志中，源代码为 `Send PADT`），而 shell 引擎无法发送原始 0x8863 帧。
  该任务卡处理的是症状——恢复延迟，而不是原因。
* 如果 BRAS 保留旧会话的时间超过阶梯长度（60+120+240+480 ≈ 900 秒），所有剩余尝试都使用
  `redial_auth_holdoff`——即与任务卡之前一样，最长停机 10 分钟。可由运营商侧
  （会话超时）解决，或有意识地减小 `redial_auth_holdoff`。
* 不解析 BRAS 的拒绝文本（`Remote message:`）——它是任意的。
* 怀疑依据本地事实。如果凭据在运营商侧（而不是配置中）被更改，引擎仍认为它们是“自己的”，
  并会给出最多三次短等待——这是有意的代价：约 7 分钟内 3 次尝试，而不是 10 分钟内 1 次。
* `redial_stale_holdoff`/`redial_stale_window` 可通过 UCI 配置
  （与 S16 的 `redial_stagger` 相同）；LuCI 表单中没有它们的字段——这是单独的工作。

