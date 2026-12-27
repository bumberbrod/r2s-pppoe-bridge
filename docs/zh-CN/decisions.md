# 开放问题的决策

[English](../decisions.md) | [Русский](../ru/decisions.md) | **简体中文**

决策人：亚历山大。日期：13.10.2026。

1. **USB-gadget / 平台。** 亚历山大的假设（13.10.2026）：
   R2S 的 MicroUSB 模拟 USB slave serial ⇒ OTG 控制器已经处于
   device 模式 ⇒ 通过 configfs 在同一端口上挂载 composite
   gadget（serial + RNDIS/CDC-ECM/NCM，由配置选择）。任务卡
   t_c945795d 检查：DTS 中的 dr_mode、仓库中的 kmod-usb-gadget-*、
   与 serial 控制台的兼容性，以及由 PC USB 供电时的功率预算。
   如果假设得到确认，则继续使用 R2S 板；否则改用带 OTG 的板卡。
2. **PPPoE 会话数量：** 按最多 2–4 个并发会话设计。
3. **LAN 端口：** 多台设备通过交换机接入，设备↔会话的绑定
   严格依据 MAC 地址。
4. **管理端口（USB-Ethernet，10.67.0.0/24）：** 仅用于管理——
   LuCI + SSH，不把来自该端口的流量路由到 PPPoE 会话中。
   设备地址为 10.67.0.1；PC 适配器通过 DHCP 获得 10.67.0.2。
5. **WiFi 管理（亚历山大补充，13.10.2026）。** 将
   USB-WiFi 适配器插入 USB-A host 端口后，自动启动开放的
   AP：SSID 为 PPPoEBridge<MAC 地址>（由“PPPoEBrigge”规范化而来），
   DHCP 使用 10.67.0.0/24 地址池，仅用于管理（Web + SSH）。
   设计细节：将 mgmt 接口（usb-gadget + wlan）桥接到同一个
   br-mgmt，并使用统一的 DHCP scope，避免地址池重叠。
6. **PPPoE pass-through relay（亚历山大补充，13.10.2026）。**
   PPPoE 帧（discovery+session）在 LAN↔WAN 之间透明转发：
   端口 2 后面的客户端可以自行建立到运营商的 PPPoE 会话，
   并与设备自身的会话并行运行。实现阶段为 S6（t_1fc908d6），默认启用。
7. **客户端寻址（亚历山大，14.10.2026）。** 两种模式，UCI
   `option addr_mode`：'net24'（默认，合成 /24，网关为 .1，适用于任意
   DHCP 客户端）和 'strict32'（严格使用 /32 + 通过 option 121/249 下发默认路由，
   适用于能够处理 off-subnet gateway 的客户端）。
8. **Redial 策略（亚历山大，14.10.2026）。** 重连周期可配置
   （holdoff/max/auth-holdoff、lcp-echo），认证失败后设置较长的等待时间，
   防止因密码错误导致 PAP/CHAP 重试洪泛而被封禁。实现阶段为 S2-ДОП
   （t_e096ec09）。
9. **LuCI 本地化（亚历山大，15.10.2026）。** 插件和基础 LuCI
   至少支持三种语言：英语（原始 msgid）、俄语、简体中文。
   使用 LuCI 标准 i18n 机制（po→lmo、i18n 软件包）。阶段 S7。
10. **故障诊断（亚历山大，15.10.2026）。** 必须能够查看故障原因：
    LuCI 中的“诊断”选项卡（pppd/引擎/dnsmasq/relay 日志及易于理解的原因说明），
    以及通过 SSH 使用的 CLI `doctor`。阶段 S8。
11. **WAN 上的客户端 MAC（亚历山大，16.10.2026）。** 引入一种模式，
    使 PPPoE 会话使用所绑定客户端的 MAC 建立（在运营商端口之上创建
    macvlan 接口 pvmacN），而不是使用 eth0 的 MAC。目的：每个会话在 WAN 上
    使用各自的 MAC，从而绕过运营商“每个 MAC/端口的会话数”限制；
    运营商的会话记录也能映射到具体设备；此外，当 BRAS 无法正确处理来自同一
    MAC 的多个会话（Host-Uniq）时，这也是一条备用路径。按会话启用
    （`option client_mac_mode '1'`），默认关闭，现有配置不变。机制、限制和竞态
    见 `docs/zh-CN/pppoe-engine.md` §12；阶段 S10。
12. **WAN→LAN 入站转发（亚历山大，17.10.2026）。** 17.10.2026 的
    实机验收表明：此前只有 lan→wan 转发，而到客户端公网 IP 的入站连接
    （SSH/VNC/ping）被 wan 区域拦截。紧急修复通过静态配置节
    `config forwarding wan_lan` 恢复了转发，但亚历山大的要求是将其做成
    **设置项**，而不是固定常量：UCI `option inbound_mode` = `all`
    （默认，“透明桥接”，即原有行为，也是 17.10 实机验证过的行为）、`none`
    （禁止入站，只允许对出站的响应）或 `ports`（只允许 `list inbound_port`
    中列出的端口/范围）。通过 LuCI 的“PPPoE 转发”选项卡（第二个配置节）
    和 SSH 下的 UCI 管理。引擎拒绝无效值并记录日志（可在 `doctor`/`status`
    中查看），输入错误时不会回退到默认值。机制和边界见
    `docs/zh-CN/pppoe-engine.md` §13；阶段 S12。
13. **net30 寻址模式成为新的默认值（亚历山大，17.10.2026）。**
    net24 缺陷分析：客户端获得 /24 掩码后，会把运营商的整个 /24 视为
    on-link，并直接对邻居发起 ARP；设备不响应这些 ARP（`proxy_arp=0`；
    若设为 `1`，客户端会因 ARP 冲突而拒绝所获地址——15.10.2026 实机验收），
    因此虽然可以通过隧道到达这些邻居，与运营商网段内邻居的通信却无法进行。
    strict32 能消除此缺陷，但 macOS 对选项 121/249 的支持有问题，而 macOS
    又是主要客户端。解决方案：第三种模式 `net30`——客户端获得会话 IP 和
    /30 掩码，设备占用同一 /30 块中的第二个可用地址（作为相邻网关）：
    客户端仅对网关发起 ARP，其余流量全部经由网关；掩码和网关通过普通的
    选项 1 和 3 下发，因此包括 macOS 在内的任何 DHCP 客户端都支持该模式。
    `net30` 被指定为**默认值**；`net24` 保留用于兼容，`strict32` 不变。
    已明确的边界情况：地址 `…​.0/…​.3`（模 4）无法拆分为 /30，此类会话按
    net24 处理（降级并记录日志/状态，而不是拒绝服务：否则运营商地址的
    四分之一将无法通信）；同一个 /30 块中的两个会话不兼容（一个会话的
    网关等于另一个会话的客户端地址），第二个会话不分配地址，并在日志/状态中
    说明原因；支持混合模式。阶段 S13，机制和检查见
    `docs/zh-CN/pppoe-engine.md` §5.1。
14. **入站转发改为每项绑定的独立策略（亚历山大，18.10.2026，
    在 S12 实机验收中对决策 12 的修正）。** S12 的设置是全局的
    （`settings.inbound_mode` 作用于整台设备），但客户端有多个且策略各不相同：
    一个只需要 VNC，另一个需要完全访问。亚历山大在验收时指出了这一差异。
    解决方案：将模式和端口列表移至 `binding` 配置节（`option inbound_mode`、
    `list inbound_port`；没有该选项时为 `all`，即此客户端沿用原有的
    “透明桥接”行为）。引擎在 `/etc/config/firewall` 中为每项绑定创建规则，
    其 `dest_ip` 等于该会话客户端的公网 IP（`inb_<会话编号>_<N>`）：
    `all` 创建一条 `proto 'all'` 规则（所有端口和协议，包括 ping），
    `ports` 为每个端口创建一条不带 `proto` 的规则（fw4 会展开为 tcp+udp），
    `none` 不创建规则。规则在 `ifup`/`ifupdate` 时生成（随 IP 变化而更新），
    在 `ifdown` 和删除绑定时移除。**镜像中的静态 `config forwarding wan_lan`
    已移除**——这是主要影响：wan→lan 的区域转发会一次性允许所有客户端的
    任意入站流量，从而覆盖 per-binding 策略（当一个客户端设置 `ports 5900`、
    另一个设置 `none` 时，前者的限制将毫无意义）。`build/validate_overlay.py`
    守卫已重写：镜像中存在 wan→lan 转发即视为构建错误，`lan→wan` 必须存在，
    交付配置中禁止出现 `settings.inbound_mode`。S12 遗留的配置仍可工作：
    对于没有自身选项的绑定，旧设置作为已弃用的默认值读取（记录到日志、
    `status`、`doctor`，并在“绑定”选项卡中显示警告），其 `inbound_N` 规则
    由引擎在首次生成时移除。机制见 `docs/zh-CN/pppoe-engine.md` §13，阶段 S15。
15. **WAN 抖动——错开会话重拨（亚历山大，18.10.2026，“全部采用”）。**
    `eth0` 抖动时，所有 PPPoE 会话会同时断开，而且它们的 netifd 等待时间
    原本相同：等待结束后，所有会话的 PADI 会集中发出。在限制严格的 BRAS 上，
    这会被视为洪泛；如果链路持续抖动，集中发送还会重复出现，来自本机 MAC 的
    discovery 可能被丢弃数分钟。解决方案：每个会话使用自己的初始 holdoff——
    `redial_holdoff` + (i−1)×`redial_stagger`（i 为已启用会话的编号，与
    policy-routing 表和入站规则使用的编号相同；认证失败时为
    `redial_auth_holdoff` + (i−1)×步长），随后等待时间从自身值开始按 ×2
    增长，直到 `redial_max_holdoff`。该值写入 `proto pppoe` 配置节的
    `option holdoff`，也用于引擎自己的定时器。默认步长为 3 秒，小于 pppd
    等待 PADO 的五秒时间（ppp-2.5.2 的 `PADI_TIMEOUT`），且大于一秒；
    设为 0 可关闭错开。代价是抖动后会话不会同时恢复（最多相差
    (N−1)×步长秒），这是有意为之。机制、依据和检查见
    `docs/zh-CN/pppoe-engine.md` §14，阶段 S16。
16. **LAN 端口抖动和 WiFi 热插拔时的持续可用性（亚历山大，18.10.2026）。**
    “拔插客户端网线”“重启交换机”“拔出/插入 USB-WiFi”等正常操作不应要求
    重启设备，也不应丢失地址分配状态。解决方案：（1）在客户端网桥接口事件中，
    通过 `pb_lan_reconcile` 函数根据已建立会话的状态恢复引擎的 LAN 侧配置
    （网关地址、静态 ARP、policy-routing、sysctl）（`hotplug.d/iface`，任务卡
    S17）——netifd 重建 `br-lan` 时不会恢复这些记录，而没有网关地址时
    dnsmasq 不会为地址池提供服务；（2）dnsmasq 的 `clients` 实例在抖动时
    不重启（`--bind-dynamic` 会接管地址），守卫 `pb_dnsmasq_ensure` 仅在进程
    确实退出时启动它，从而不丢失租约文件；（3）拔出 WiFi 适配器会关闭射频
    （`wifi down`）、禁用我们的 AP 配置节，并按精确 pid 清理 hostapd 僵尸进程
    （按配置路径 `/var/run/hostapd-<phy>.conf` 查找，而不是按 cmdline 子串查找——
    27.09.2026 事件）；重新插入后，在同一射频配置节上再次启动 AP（绑定依据为
    USB 端口的 `path`，`phy` 名称可能改变）。明确的边界：netifd 不会在 hotplug.d
    中发出仅 carrier 变化的事件（“no hotplug.d calls for link up”），因此抖动时
    丢失的静态 ARP 会在最近的一次接口事件/reload 时恢复，而不是立即恢复；
    在此期间通信不会中断（使用普通 ARP）。如果实机验收表明 USB 适配器重新枚举后
    netifd 也不发送 `ifupdate`，则修复方式是由监控逻辑周期性调用同一函数。
    机制和检查见 `docs/zh-CN/pppoe-engine.md` §15、
    `docs/zh-CN/wifi-reset.md` §1.5，阶段 S17。
17. **抖动后 BRAS 上“卡住”的会话——缩短恢复等待时间
    （亚历山大，18.10.2026）。** 实机观察：链路抖动时（以及重启会话时，
    如果运营商设备已经离线），PADT 无法到达 BRAS，BRAS 会保留旧会话直到
    自身超时，并拒绝新的认证（“已授权”）。我们的 `auth_holdoff`=600 会把
    数分钟的中断延长到十分钟。也不能通过增加尝试洪泛来缩短恢复时间，否则会被
    BRAS 封禁。
    故障分析（ppp-2.5.2）：“已占用”和“密码错误”通过同一条路径返回——
    PAP/CHAP-Nak → `PAP authentication failed` → pppd exit 19 →
    `AUTH_TOPEER_FAILED`。返回码和时序都无法区分二者；BRAS 文本仅作为
    `Remote message` 输出，且内容任意（RADIUS `Reply-Message`），不能作为触发条件。
    因此识别的不是失败类型，而是上下文：会话刚刚使用相同的凭据正常工作，
    并且并非应我们的请求而断开——这意味着 BRAS 很可能仍保留旧会话。
    解决方案：此情况下的等待时间从 `redial_stale_holdoff`（60 秒）开始，
    逐步加倍直到 `redial_auth_holdoff`（60、120、240、480、600……），断线的
    “新鲜度”窗口为 `redial_stale_window`（600 秒）。链路稳定时的错误密码、
    首次从零拨号、修改凭据以及超出窗口的断线，仍使用原来的 600 秒。
    等待阶梯最终收敛到 `redial_auth_holdoff`，也就是只增加四次较短的等待
    （60、120、240、480 秒），随后恢复原来的 600 秒间隔；不会增加 PAP/CHAP
    洪泛。
    另外明确记录（任务卡第 2 项）：正常终止时 pppd 确实会发送 PADT
    （`PPPOEDisconnectDevice` → `sendPADT`），但这只是一个不重传的帧，
    链路已断开时无法发出；如果线路已经挂起，pppd 也不会发送（`auth.c:753`，
    “XXX we may not be able to do this if the line has hung up!”）；即使发送失败，
    日志中也会打印 `Sent PADT`。我们不重复发送 PADT：无法可靠保存上一个会话的
    session-id，而且 shell 引擎没有发送原始 0x8863 帧的手段。机制、检查和边界见
    `docs/zh-CN/pppoe-engine.md` §16，阶段 S18。
