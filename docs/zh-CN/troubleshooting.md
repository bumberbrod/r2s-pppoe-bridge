# R2S PPPoE Bridge 故障诊断（任务卡 S8）

[English](../troubleshooting.md) | [Русский](../ru/troubleshooting.md) | **简体中文**

本文说明“无法工作”时该如何处理，以及如何在一分钟内查明原因，无需通过
SSH 翻查大量历史信息。亚历山大在 15.10.2026 作出的决策：必须能从 Web 界面
和一条 SSH 命令中看到故障原因。

## 1. 查看位置

| 入口 | 命令 / 路径 | 显示内容 |
|---|---|---|
| LuCI | Services → PPPoE Bridge → **诊断** | 用文字说明最近一次故障的原因、`/etc/init.d/pppoe-bridge status` 的输出、服务在 procd 中的注册情况（`config.change` 触发器是否已安装，即“Save & Apply”是否会生效）、会话表、中继、USB gadget、按标签筛选的日志末尾 |
| SSH | `/etc/init.d/pppoe-bridge doctor` | 在终端中显示同类摘要：会话、带租约的绑定、中继、最近一次故障、日志行 |
| SSH | `logread -f \| grep -E 'pppd\|pppoe-bridge\|pppoe-relay\|dnsmasq\|netifd\|usbgadget'` | 引擎及链路各组件的实时日志流 |
| SSH | `/etc/init.d/pppoe-bridge status` | 会话、绑定、隧道、中继行、重试等待时间 |
| SSH | `ubus call service list '{"name":"pppoe-bridge"}'` | procd 掌握的服务信息：实例和触发器 |

日志位于 tmpfs，**重启后会被清除**——如果故障发生在重启前，请提前保存
`logread`，或查看 CON3 控制台（1500000）。

## 2. 原因令牌的含义

“诊断”选项卡和 `doctor` 使用下列令牌之一表示原因（两者的解析相同：
`/usr/lib/pppoe-bridge/common.sh` 中的 `pb_diag_token`，以及 rpcd 插件中的
同一套解析逻辑；`tests/procd-doctor-test.sh` 负责确保二者一致）：

| 令牌 | 发生了什么 | 查看位置 |
|---|---|---|
| `auth` | BRAS 拒绝认证（用户名/密码错误） | “PPPoE 会话”选项卡：用户名/密码；失败后引擎保持 `redial_auth_holdoff`（600 秒）的等待时间，“Save & Apply”会立即拨号。如果失败紧接在链路断开后发生，且凭据未更改，则会显示标记 `[отказ после обрыва канала: возможна залипшая сессия BRAS, короткая пауза]`：引擎按较短的等待时间重试（docs/zh-CN/pppoe-engine.md §16） |
| `timeout` | BRAS 无响应（PPPoE discovery 或 LCP 没有回应） | 运营商线缆和端口、线路是否被另一台设备占用、中继 |
| `peer` | 运营商重置了会话（LCP terminated / 超时终止） | 正常断线，引擎会自动重拨；频繁断线请联系运营商（LCP echo） |
| `decline` | 客户端拒绝所获地址（DHCPDECLINE） | `proxy_arp`（默认 `0`）、客户端网段中的第二个 DHCP/NAT |
| `dnsmasq` | 客户端网段未启动 / dnsmasq 拒绝配置 | 日志中的 `dnsmasq` 行、文件 `/tmp/dnsmasq.clients.d/pppoe-bridge.conf` |
| `relay` | PPPoE 中继未应用（通常是 MAC ACL 未建立） | `pppoe-bridge` 行、`/etc/init.d/pppoe-relay status` |
| `device` | 设备/接口不存在（USB gadget、USB-WiFi、网桥） | `/etc/init.d/usbgadget status`、`dmesg` 中的 USB 信息 |
| `none` | 最近的日志行中没有明确故障 | `doctor` 摘要中的“会话”和“中继”部分 |

## 3. 症状 → 原因 → 处理方法

| 症状 | 原因 | 处理方法 |
|---|---|---|
| 在 LuCI 中创建会话并点击“Save & Apply”后，会话未建立；手动 reload 有效 | 引擎服务未在 procd 中注册（`config.change` 触发器未安装）：引擎不是通过 `/etc/init.d` 启动的，或者修改发生在镜像更新之前 | “诊断”选项卡 → `procd` 行：应显示 «сервис активен, триггер config.change на месте»。如果没有触发器，执行 `/etc/init.d/pppoe-bridge start`（注册服务），然后再次点击“Save & Apply” |
| 客户端无法获得地址，dnsmasq 日志中反复出现 `DHCPDECLINE` | 已启用 `proxy_arp`：设备会响应针对运营商 /24 中其他地址的 ARP 请求，客户端（macOS）因而认为所获地址已被占用（15.10.2026 实机验收） | 在 `/etc/config/pppoe-bridge` 中设置 `option proxy_arp '0'`（自 16.10.2026 起为默认值）并点击“Save & Apply”；网段中不得有第二个 DHCP/NAT |
| 客户端无法获得地址，dnsmasq 日志出现 `bad dhcp-range` / 网段配置解析错误 | 引擎未生成地址分配配置：会话未建立，或其 IP 无法拆分到 /24（八位组为 `.0`/`.255`） | “诊断” → 会话表（状态、IP）；如果是 `.0`/`.255`，请联系运营商，该地址为退化地址（docs/zh-CN/pppoe-engine.md §10） |
| 会话建立后立即断开，日志出现 `auth fail` / `PAP authentication failed` | 用户名或密码错误 | 修正用户名/密码并点击“Save & Apply”（重试等待会取消，立即开始拨号）。如果密码正确，请向运营商确认认证类型和 MAC 绑定 |
| 故障后数分钟都没有拨号（日志中没有尝试记录） | 正在执行重试等待：认证失败后为 `redial_auth_holdoff`（600 秒），断线后为 `redial_holdoff`，按 ×2 增长至 `redial_max_holdoff` | 这是为了防止 PAP/CHAP 洪泛导致 BRAS 封禁，请等待；如需立即拨号，点击“Save & Apply”或执行 `/etc/init.d/pppoe-bridge reload` |
| 线缆抖动后拨号被认证拒绝，尽管用户名/密码正确（运营商提示“已授权”），`doctor` 中有“可能存在卡住的 BRAS 会话”标记 | 任务卡 S18：PADT 未到达 BRAS（仅一个帧，链路断开时无法发出），BRAS 在自身超时前一直保留旧会话并拒绝新登录 | 无需操作：引擎按较短的 `redial_stale_holdoff`（60 秒，随后按 ×2 增长至 `redial_auth_holdoff`）重试，中断时间为数分钟而非十分钟。如果重试无效，说明 BRAS 保留会话的时间超过等待阶梯，请向运营商确认会话超时时间（docs/zh-CN/pppoe-engine.md §16） |
| WAN 抖动后（拔插/重新连接线缆、链路抖动），会话**不会同时**恢复：一个已经建立，另一个仍在等待 | 这是设计行为（任务卡 S16）：抖动时所有会话同时断开，引擎会错开首次拨号——编号为 i 的会话等待 `redial_holdoff` + (i−1)×`redial_stagger`（默认 3 秒），避免 PADI 集中发出 | 等待 `(i−1)×3` 秒；如需同时拨号，在 `/etc/config/pppoe-bridge` 中设置 `option redial_stagger '0'`，再执行 `/etc/init.d/pppoe-bridge reload`（docs/zh-CN/pppoe-engine.md §14） |
| 连续多次抖动后会话完全无法建立，日志出现 `no PADO`/`timeout`，BRAS 无响应 | BRAS 的洪泛限制器：多个会话同时集中发送 PADI（或链路抖动）被判定为攻击，来自此 MAC 的 discovery 被暂时丢弃 | 等待限制器超时解除；检查错开是否启用（`option redial_stagger '3'`，`status` 中应显示 «сдвиг 3s на сессию»）；线缆/跳线和电源可能是抖动来源（docs/zh-CN/pppoe-engine.md §14.1） |
| 会话建立后立即断开，每次尝试后的等待时间不断增加 | 链路抖动：carrier 消失的间隔短于拨号周期；引擎每次都增加等待时间（按 ×2 增长至 `redial_max_holdoff`） | 修复链路：跳线、运营商端口、电源；链路持续抖动时尝试建立会话没有意义，等待时间正是为了避免不断冲击 BRAS 而增加的 |
| 会话显示 up，但没有流量 | 运营商侧更改了会话地址，客户端仍持有旧租约 | “诊断”：对比会话 IP 与已分配租约；租约会自动更新（bounce 租约），在客户端上续订 DHCP 或重新拔插线缆 |
| 日志出现 `LCP: timeout sending Config-Requests`、`no PADO` | BRAS 无响应：运营商端口无链路、线路被占用、VLAN/端口不正确 | 检查线缆和端口 1（WAN），使用相同凭据直接通过 PC 拨号 |
| LAN 端口后的客户端无法建立自己的 PPPoE 会话 | 中继已关闭或未应用（`/etc/config/pppoe` 中没有配置节，ACL 未建立） | “诊断” → “PPPoE 中继”部分：配置节/接口/服务；在 `config relay` 中设置 `option enabled '1'`，执行 `/etc/init.d/pppoe-relay status`（docs/zh-CN/pppoe-relay.md） |
| PC 检测不到管理适配器 | gadget 未建立：没有 UDC，线缆/端口不支持数据 | `/etc/init.d/usbgadget status`、`cat /sys/class/udc`；“诊断” → “USB gadget”部分。各操作系统的详细信息见 docs/zh-CN/flashing.md §10 |
| PC 重启（睡眠）后失去访问：PC 上能看到适配器，但 `ping 10.67.0.1` 无响应 | PC 重置了 USB 总线，gadget 重新枚举，而 `usb0` 未回到 `br-mgmt`（S14 之前镜像的缺陷） | 无需操作：监控逻辑会在 ≤5 秒内恢复端口，并重新读取一次 `dropbear`/`uhttpd` 配置（docs/zh-CN/flashing.md §6.4）。检查 `logread \| grep usbgadget`（«вернулся после пере-энумерации»）、`/etc/init.d/usbgadget status` 中的 `надзор: pid …` 行；约 15 秒仍未恢复，则执行 `/etc/init.d/usbgadget restart` |
| 存在 `usb0`，但 PC 未启动适配器（端口 `carrier` 为 0） | 主机重置了总线，gadget 驱动仍处于断开状态 | 监控逻辑会自动重新 bind UDC（`logread`：«пере-bind UDC»、«UDC … привязан после пере-bind»）；如果反复发生，请检查 PC 的线缆/端口和供电（docs/zh-CN/flashing.md §10） |
| PC 重启后，PC 上的控制台 `/dev/ttyACM0` 无响应 | `ttyGS0` 上的 `login` 进程随会话一起丢失：它在 `/etc/inittab` 中配置为 `askfirst`，不会自行重启 | 监控逻辑会重新启动 `login`（`logread`：«консоль ttyGS0 без процесса»）；在 PC 上重新打开控制台 |
| 管理适配器存在，但未分配 `10.67.0.2` | `usb0` 不在 `br-mgmt` 网桥中，或者 dnsmasq 的 `mgmt` 实例未启动 | `ip -br link show br-mgmt`、`logread \| grep mgmt`、`ubus call network.interface.mgmt status` |
| Windows 显示“Unknown USB device”，macOS 未启动接口 | PC 不支持所用的模拟类别（RNDIS 与 ECM/NCM） | 切换 `option usb_mode`（`rndis` \| `ecm` \| `ncm`），再执行 `/etc/init.d/usbgadget restart`；macOS 使用 `ecm`/`ncm`（docs/zh-CN/flashing.md §4、docs/zh-CN/decisions.md 第 1 项） |
| 插入适配器后 WiFi AP 未启动 | 芯片不在支持列表中，或者端口供电不足 | `ls /sys/class/ieee80211/`；如果没有 `phy`，请更换适配器或使用供电充足的端口（docs/zh-CN/flashing.md §10、docs/zh-CN/wifi-reset.md §1.4） |
| 拔出并重新插入 WiFi 适配器后，AP 未出现 | `ACTION=remove` 未执行，或者配置节仍在已消失的适配器上保持启用 | `logread \| grep wifi-ap`：应出现 «адаптер выдернут — точка доступа погашена»，插入后应出现 «точка доступа … включена»；`uci show wireless \| grep -E 'pbap\|disabled'`——插入后我们的配置节应为 `disabled '0'`；`ps w \| grep hostapd`——不应有多余进程（docs/zh-CN/wifi-reset.md §1.5） |
| 拔出 WiFi 适配器后，`ps` 中仍有 hostapd | hostapd 僵尸进程未自行退出（下次插入时会占用 ctrl socket） | 引擎按精确 pid 清理（`logread`：«hostapd (pid N) пережил выдёргивание адаптера — остановлен»）；如果日志行存在而进程仍存活，执行 `wifi reload`；无需重启（docs/zh-CN/wifi-reset.md §1.5） |
| LAN 端口抖动后（拔插线缆、交换机、USB 适配器 `eth1` 重新枚举），客户端无法获得地址 | netifd 重建了 `br-lan`：引擎设置的网关地址和静态 ARP 丢失；dnsmasq 在此网络中没有地址时不会为地址池提供服务 | `ip addr show dev br-lan`（会话网关地址）、`ip neigh show dev br-lan`（客户端 ARP）、`ip rule show`；执行 `/etc/init.d/pppoe-bridge apply` 或 `ifup lan` 恢复（引擎会根据会话状态恢复 LAN 侧——`logread \| grep 'LAN-сторона восстановлена'`），docs/zh-CN/pppoe-engine.md §15 |
| LAN 端口抖动后，dnsmasq 日志出现 `DHCP packet received on br-lan which has no address` | 网桥没有网关地址（被 netifd 重建），DHCP 地址池未提供服务 | 这不是 dnsmasq 本身的错误，而是地址丢失的后果：执行 `/etc/init.d/pppoe-bridge apply`；无需重启实例，`--bind-dynamic` 会自动接管地址（docs/zh-CN/pppoe-engine.md §15.2–15.3） |
| “诊断”选项卡显示“诊断不可用” | rpcd 未返回响应：镜像中没有 `rpcd-mod-ucode`/`ucode`，或者插件损坏 | `ubus -v list pppoe-bridge`、`/etc/init.d/rpcd restart`；插件文件为 `/usr/share/rpcd/ucode/pppoe-bridge.uc` |
| 设备在负载下重启 | 供电问题：PC 端口输出不足，USB-WiFi 又增加了电流消耗 | 使用独立的 5 V/2 A 电源（此时 USB 管理端口不工作），使用更短/更粗的线缆（docs/zh-CN/flashing.md §10） |

## 4. 提交问题时附带的信息

```sh
# 用一份摘要代替反复沟通
/etc/init.d/pppoe-bridge doctor

# 会话/绑定状态以及 netifd 看到的信息
/etc/init.d/pppoe-bridge status
ubus call network.interface dump

# 日志（日志位于 tmpfs——必须在重启前保存！）
logread | grep -E 'pppd|pppoe-bridge|pppoe-relay|dnsmasq|netifd|usbgadget' | tail -50

# procd 中注册的内容（Save & Apply 触发器）
ubus call service list '{"name":"pppoe-bridge"}'
```

## 5. 边界

* 设备是不带 NAT 的“半桥”：客户端已获得地址且流量不经 NAT 时，其“没有互联网”
  的问题应归因于运营商线路或客户端，而不是地址分配（通过“状态”选项卡比较
  公网 IP 与客户端地址即可验证）。
* 运营商侧原因（VLAN、MAC 绑定、限速器、因洪泛被封禁）只能通过
  `timeout`/`auth` 间接判断；准确结论需由运营商提供。
* 日志解析仅限最近 20 行和引擎标签（`pppd`、`pppoe-bridge`、`pppoe-relay`、
  `dnsmasq`、`netifd`、`usbgadget`）：其他消息请查看完整的 `logread`。
* 验收检查中“主机检查未覆盖”的项目见 docs/zh-CN/acceptance.md §4。
