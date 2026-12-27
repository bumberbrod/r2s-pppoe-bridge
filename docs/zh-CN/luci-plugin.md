# PPPoE Bridge 的 LuCI 插件（任务卡 S3）

[English](../luci-plugin.md) | [Русский](../ru/luci-plugin.md) | **简体中文**

软件包 `luci-app-pppoe-bridge` 是设备的 Web 界面，提供 PPPoE 会话、客户端
MAC 绑定、状态和管理（引擎参数、mgmt 地址池、恢复出厂设置）功能。该软件包
**完全由文本文件组成**（JS/JSON/ucode），不含 Lua，也不含需要编译的产物：
`PKGARCH=all`，由 `htdocs/ru/` + `root/` 构成。

其框架采用 LuCI 的客户端 JS 视图（`view.extend` + 基于 UCI 的 `form.Map`）
和以 **ucode** 编写的 rpcd 插件；不使用 Lua 控制器
（docs/zh-CN/research/landscape.md 第 4 条）。

## 1. 软件包组成

| 文件 | 作用 |
|---|---|
| `Makefile` | LuCI feed 中的 `luci.mk`、`PKGARCH=all`，依赖 `luci-base`、`rpcd-mod-ucode`、`ucode-mod-uci`、`ucode-mod-fs` |
| `htdocs/ru/luci-static/resources/view/pppoe-bridge/common.js` | 各选项卡共用的规则和辅助函数（会话名称、MAC、会话数量限制、输出格式） |
| `.../view/pppoe-bridge/sessions.js` | “PPPoE 会话”选项卡 |
| `.../view/pppoe-bridge/bindings.js` | “绑定”选项卡 |
| `.../view/pppoe-bridge/passthrough.js` | “PPPoE 透传”选项卡（任务卡 S11）：启用中继和 MAC ACL |
| `.../view/pppoe-bridge/status.js` | “状态”选项卡（rpcd 数据） |
| `.../view/pppoe-bridge/diagnostics.js` | “诊断”选项卡（任务卡 S8）：故障原因、引擎和 procd 状态、日志、中继、USB 设备 |
| `.../view/pppoe-bridge/management.js` | “管理”选项卡 |
| `root/usr/share/luci/menu.d/luci-app-pppoe-bridge.json` | 菜单：Services → PPPoE Bridge，六个子菜单项 |
| `root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json` | rpcd 权限（uci、ubus 对象、用于重置按钮的 file exec） |
| `root/usr/share/rpcd/ucode/pppoe-bridge.uc` | rpcd 插件：ubus 方法 `pppoe-bridge.status` 和 `pppoe-bridge.diagnostics` |
| `po/templates/pppoe-bridge.pot` | 翻译模板：选项卡、菜单和 ACL 的全部 msgid（由 `build/i18n-scan.pl` 扫描） |
| `po/ru/pppoe-bridge.po`、`po/zh_Hans/pppoe-bridge.po` | 翻译（100% 覆盖）：`luci.mk` 据此构建 `luci-i18n-pppoe-bridge-ru` 和 `-zh-cn` |

镜像中的 JS 会被压缩（`luci.mk`：`jsmin`、`LUCI_MINIFY_JS=1`）——文件名和
路径不变，因此 rootfs 中的路径相同。

## 2. 界面结构

菜单：**Services → PPPoE Bridge**（顺序 55），菜单项为“PPPoE 会话”、
“绑定”、“PPPoE 透传”（任务卡 S11）、“状态”、“诊断”（任务卡 S8）、
“管理”。

### 2.1. PPPoE 会话（`sessions.js`）

`form.Map('pppoe-bridge')` + `form.TypedSection 'session'`（命名配置节：
节名 = 会话名 = 接口名 `pppoe-<名称>`）。

* 字段：`username`（Value，必填）、`password`（Value，`password=true`，
  必填）、`enabled`（Flag，默认 `1`）、`addr_mode`（`ListValue`：
  “与全局设置相同” | `net30` | `net24` | `strict32`——空值不写入该选项，
  引擎使用 `settings.addr_mode`，默认为 `net30`，任务卡 S13）；
* “添加会话”按钮会询问名称，并使用与引擎相同的规则验证
  （`pb_valid_name`/`pb_reserved_name`）：`[A-Za-z0-9_-]`，不超过 9 个字符
  （`pppoe-<名称>` ≤ IFNAMSIZ−1），未被占用，且不属于
  `wan lan mgmt loopback globals`；已有 4 个会话时不显示按钮，而显示数量
  上限说明（2026 年 10 月 13 日决策：2–4 个会话）；
* 禁止删除已绑定 MAC 的会话，并显示提示（否则绑定会成为“悬空”绑定：
  引擎会静默忽略它，而客户端无法获得地址——原因只能在设备的 syslog 中
  看到）。

### 2.2. 绑定（`bindings.js`）

`form.TypedSection 'binding'`（匿名配置节——与 S2 架构一致）。

* `mac`——`Value`，类型为 `macaddr`，并有额外检查：MAC 必填，在所有绑定中
  唯一；写入 uci 时规范化为小写（引擎按原值比较 MAC，`pb_valid_mac` 只接受
  小写）；
* `session`——`ListValue`，可选值为**已启用**的会话（名称 + 用户名）；
  保存时检查：会话必须已启用且没有其他绑定（一个会话对应一个绑定——
  `pb_filter_bindings`）；
* `inbound_mode`——`ListValue`“入站连接 (WAN→LAN)”，包含引擎支持的三个值
  （`all`、`none`、`ports`；`o.default = 'all'`，与 `PB_DEF_INBOUND_MODE`
  相同）；`inbound_port`——`DynamicList`“允许的目标端口”，仅在 `ports`
  模式下可见（`o.depends`），每项均由 `PB.inboundPortError` 按引擎规则
  （`pb_valid_port_spec`）验证。策略作用于**此**绑定：引擎创建规则，令
  `dest_ip` = 客户端 IP（docs/zh-CN/pppoe-engine.md §13）；
* 对于没有自身选项的绑定，表单显示**实际生效**的模式和端口：优先使用过时的
  `settings.inbound_mode`/`list inbound_port`，否则使用 `all`
  （`PB.inboundMode`/`PB.inboundPortsEffective`——与 `pb_binding_policies`
  采用相同的数据源选择逻辑）。这不只是界面修饰：带 `default='all'` 的
  `ListValue` 在 legacy-`none` 情况下会显示 `all`，并在**每次**
  “Save & Apply”时把 `all` 写入绑定（`form.js parse()` 会在
  `formvalue != cfgvalue` 时写入），从而静默地完全开放入站连接。S15 审查的
  K1 修复：`cfgvalue` 回退使 `formvalue == cfgvalue`，因此保存不会写入任何
  内容，只有明确选择模式才会设置策略（表单上方关于过时配置的横幅仍然保留）；
* 没有已启用的会话时，添加按钮替换为说明，卡片描述中提示“请先添加会话”。

### 2.3. PPPoE 透传（`passthrough.js`，任务卡 S11、S12）

中继管理（任务卡 S6）：在此选项卡出现之前，LuCI 中没有开关——只能通过
UCI/SSH 修改 `relay` 节。该选项卡是针对 `/etc/config/pppoe-bridge` 文件中
`relay` 节的 `form.NamedSection`，因此只修改引擎读取的那些选项
（`pb_relay_load`/`pb_relay_macs`），并通过标准“Save & Apply”应用
（procd 触发器 `config.change`，任务卡 S8）：选项卡自身不执行用于应用配置的
ubus 调用。

* `enabled`——“启用 PPPoE 透明透传”标志，默认**禁用**（`relay.enabled=0`，
  任务卡 S9）。没有此选项时同样禁用：引擎也是这样处理的
  （`PB_DEF_RELAY_ENABLED=0`）。如果配置中没有 `relay` 节（手动修改过文件），
  表单会在 uci 会话中创建它——只有点击“Save & Apply”后，该节才会写入磁盘；
* `mac`——`form.DynamicList`“允许的客户端 MAC（ACL）”：每项都按 MAC 验证
  （`datatype 'macaddr'` 加 `PB.relayMacError`），写入时转换为小写并以列表
  形式写入 UCI（`list mac …`）——引擎按原值比较 MAC，且只接受小写
  （`pb_valid_mac`）。**空列表表示“允许 LAN 端口上的所有客户端”，而不是
  “禁止所有客户端”**：此时引擎完全不设置 ACL（`pb_relay_acl_apply` 会移除
  表，docs/zh-CN/pppoe-relay.md §2）。表单提示明确说明这一点，否则管理员会
  误以为透传已关闭，而实际上它向所有客户端开放；
* 警告——中继工作在运营商的共享网段上，并且是单向的（任务卡 S9）：只服务
  从 LAN 发起的会话，WAN 单向过滤器会丢弃运营商端口上外来 MAC 的帧；应在
  理解这一点后启用；
* 当前状态行来自 `pppoe-bridge.status`（`relay` 字段）：配置中是否启用中继、
  `pppoe-relay` 服务是否运行（依据 `/etc/init.d/pppoe-relay status`），以及
  ACL 中有多少个地址。表单显示尚未保存的编辑草稿，而此状态行显示配置中
  实际保存并正在生效的内容。

此选项卡**不配置**入站连接 WAN→LAN（任务卡 S12、S15）：任务卡 S15 已将
策略移至每个绑定（见 §2.2“绑定”选项卡），因为客户端有多个且策略不同。
表单中不再有带 `inbound_mode`/`inbound_port` 的全局 `settings` 节——否则两个
配置来源会相互不一致。

### 2.4. 状态（`status.js`）

数据来自 rpc 方法 `pppoe-bridge.status`（见 §4），“刷新”按钮无需重新加载
页面即可重新请求数据。

会话表包含：名称（和用户名）、状态（已启动/已停止）、公网 IP、客户端网关
（`PB_ST_GW`）、运行时间（netifd）、绑定客户端的 MAC、已分配的租约
（IP + 剩余时间）、地址分配模式。名称无效的会话（`name_valid:false`——
引擎会跳过它）在表中用文字标记。如果引擎处理会话时使用的模式与配置不同
（任务卡 S13：地址无法映射到 /30 → 分配 /24——`addr.state=fallback`），
或者完全没有分配地址（与另一个活动会话的地址冲突——
`addr.state=conflict`），会话名称下方会显示引擎给出的原因文字
（`addr.reason`）。表格下方显示重拨等待行（原因、剩余时间、下一次等待
时长），前提是已设置等待；辅助说明中显示引擎状态目录和租约文件。

空状态：如果没有会话（全新设备），显示“没有会话”的说明——这不是错误。
rpcd 错误（或 ACL 拒绝）会单独显示为一个区块，包含原因和关于
`rpcd-mod-ucode` 的提示。

### 2.5. 诊断（`diagnostics.js`，任务卡 S8）

数据来自 rpc 方法 `pppoe-bridge.diagnostics`（见 §4）。该选项卡无需 SSH
即可回答“为什么无法工作”：

* **最近一次故障**——以文字说明（将响应中的令牌映射为翻译文本：用户名/
  密码错误、BRAS 无响应、运营商重置、DHCPDECLINE、dnsmasq 错误、中继故障、
  没有设备），并提示应检查的位置；旁边显示原因来源：引擎设置的重拨等待
  （引擎自行解析 netifd/pppd 错误码），或对日志行的解析；
* **引擎状态**——原样输出 `/etc/init.d/pppoe-bridge status`，并显示服务在
  procd 中的注册状态：“服务已激活，`config.change` 触发器已就位——
  ‘Save & Apply’将重启引擎”/“没有触发器”/“procd 中没有该服务”。这是
  对 2026 年 10 月 15 日实机验收缺陷 1 的直接检查（在 LuCI 中修改配置不会
  重启引擎）；
* **会话**——名称、状态（`up` / `down` / `重拨等待`）、公网 IP、客户端
  MAC 和原因（文字说明重拨等待）；会话设备缺失时单独标记一行；
* **入站连接 WAN→LAN**（任务卡 S12、S15）——**每个**绑定的策略（模式、
  端口、客户端 IP）以及“firewall 中的规则数”列：`/etc/config/firewall`
  中实际存在多少条引擎规则 `inb_<会话>_<N>`。“策略为 `ports`，规则数为
  0”表示会话未启动（规则在 `ifup` 时创建），或者绑定策略被拒绝——原因见
  `doctor`。没有匹配绑定的规则会单独显示警告：最近的 `ifup`/`reload`
  会将其移除。过时的 `settings.inbound_mode` 配置会显示警告；
* **PPPoE 中继**——`/etc/config/pppoe` 中包含服务器和客户端接口的配置节、
  MAC 限制（ACL）、rp-pppoe-relay 服务状态；
* **USB 设备**——控制器（UDC）、接口 `usb0` 及其在 `br-mgmt` 中的端口；
* **日志**——`logread` 中按引擎标签筛选的最后几行（`pppd`、
  `pppoe-bridge`、`pppoe-relay`、`dnsmasq`、`netifd`、`usbgadget`）。

空状态（没有会话、重启后日志为空）显示说明而非错误；rpcd 不可用或 ACL
拒绝会显示包含原因和 `rpcd-mod-ucode` 提示的区块。插件与 `doctor` 的原因
解析必须一致——`tests/procd-doctor-test.sh` 负责检查这一点（将同一组日志
样本输入两个入口）。

### 2.6. 管理（`management.js`）

* `form.Map('pppoe-bridge')`，`settings` 节分为两组：“常规参数”
  （`usb_mode`、`usb_serial`、`wan_device`、`lan_device`、`mtu`、
  `dhcp_lease`、`proxy_arp`、`addr_mode`——三个选项，`net30` 排在首位并
  作为默认值）和“重新连接和链路监控”（`redial_holdoff`、
  `redial_max_holdoff`、`redial_auth_holdoff`、`lcp_echo_interval`、
  `lcp_echo_failure`——docs/zh-CN/pppoe-engine.md §4.1 要求将它们一起配置）；
* `dhcp_lease` 按与引擎相同的方式严格验证（`pb_load_settings`：数字和
  后缀 `s/m/h/d/w`），因此即使 dnsmasq 本身接受 `infinite`，表单也不允许
  该值——引擎仍会将其替换为 `2m`；
* `form.Map('dhcp')`，`mgmt` 节：管理网段地址池的 `start`/`limit`，以及
  **仅显示**设备地址（`10.67.0.1` 来自 `network.mgmt.ipaddr`——该地址还
  通过 DHCP 分配的选项 3 重复下发，不能在此表单中修改）；
* “恢复出厂设置”面板：确认 → `fs.exec('/sbin/firstboot', ['-y'])`
  → `fs.exec('/sbin/reboot')` → 等待设备通过 `10.67.0.1` 恢复访问。
  这些命令与软件包 ACL 逐字符一致（rpcd 会连同参数一起核对调用字符串）。

## 3. 软件包安装方式

在我们的构建中（build/build.sh），该软件包作为**源码树的本地软件包**：
`build.sh` 将 `luci-app-pppoe-bridge/` 从仓库复制到
`$SRC/package/luci-app-pppoe-bridge/`（构建扫描器遍历 `package/` 并展开
符号链接——无需单独 feed），`build/config.seed` 启用
`CONFIG_PACKAGE_luci-app-pppoe-bridge=y`。随后 `make` 将其作为普通 LuCI
feed 软件包构建，并把文件放入镜像（镜像中的 JS 会被压缩）。

Makefile 中一个容易遗漏的要求：**`# call BuildPackage` 行**（文件中存在，
并带说明）——`include/scan.mk` 正是通过 grep 搜索 Makefile 文本，没有该行，
软件包就不会进入 `.config`（`make defconfig` 会静默丢弃
`CONFIG_PACKAGE_luci-app-pppoe-bridge=y`）。

`luci.mk` 还会根据 `po/` 目录构建翻译软件包（见 §7）：
`po/ru/pppoe-bridge.po` → `luci-i18n-pppoe-bridge-ru`，`po/zh_Hans/…` →
`luci-i18n-pppoe-bridge-zh-cn`（语言 `zh_Hans` 使用别名 `zh-cn`——
luci.mk 中的 `LUCI_LC_ALIAS.zh_Hans`），而 `config.seed` 将它们与基础界面
翻译 `luci-i18n-base-ru` / `luci-i18n-base-zh-cn` 一起加入镜像。

在构建树上验证（2026 年 10 月 14 日）：

```
make package/luci-app-pppoe-bridge/compile
  → bin/packages/aarch64_generic/base/luci-app-pppoe-bridge-1.0.0-r1.apk
    arch noarch, depends: luci-base rpcd-mod-ucode ucode-mod-uci ucode-mod-fs
```

安装到正在运行的系统（如果需要单独安装）：将 .apk 复制到设备并执行
`apk add --allow-untrusted luci-app-pppoe-bridge-1.0.0-r1.apk`
（OpenWrt 25.12 使用 apk 软件包管理器）。软件包仅包含文本文件，无需重启：
`luci.mk` 中的 `postinst` 会清除 LuCI 模块缓存并执行
`/etc/init.d/rpcd reload`，之后 rpcd 会加载
`/usr/share/rpcd/ucode/pppoe-bridge.uc`。重要：rpcd 会忽略所有人都可写的
脚本——插件文件必须保持 `0644` 权限。

在没有 S2 引擎的独立设备上（将软件包安装到第三方 OpenWrt）：选项卡可以
工作，但那里没有 `/etc/config/pppoe-bridge` 配置——表单会将其读取为空
（“没有 settings 节”）；要创建该配置结构，请从我们的镜像复制
`/etc/config/pppoe-bridge`（该文件位于 S2 overlay 中）。

## 4. 状态 rpcd 插件和 ACL

`/usr/share/rpcd/ucode/pppoe-bridge.uc` 提供两个 ubus 方法：

```
ubus call pppoe-bridge status
{
  "ok": true, "error": null, "ubus_error": null,
  "state_dir": "/tmp/pppoe-bridge", "lease_file": "/tmp/dhcp.clients.leases",
  "settings": { "wan_device": "eth0", "lan_device": "br-lan", "mtu": "1492",
                "dhcp_lease": "2m", "addr_mode": "net30", "proxy_arp": "0" },
  "sessions": [ { "name": "wan1", "section": "wan1", "name_valid": true,
                  "username": "login@isp",
                  "enabled": true, "addr_mode": "net30",
                  "up": true, "netifd_up": true, "device_present": true,
                  "ip": "198.51.100.5", "gateway": "198.51.100.6",
                  "network": "198.51.100.4", "device": "pppoe-wan1",
                  "table": "101", "uptime": 3725,
                  "mac": "02:00:00:00:00:05",
                  "lease": { "ip": "198.51.100.5", "expires_in": 95, "hostname": null },
                  "addr": null,
                  "redial": { "reason": "auth", "delay": 600, "fails": 2,
                              "seconds_left": 574 } } ],
  "relay": { "conf": true, "enabled": false, "macs": 0,
             "server_interface": [ "wan" ], "client_interface": [ "lan" ],
             "service_available": true, "service_rc": 1,
             "service_text": "inactive" }
}
```

`relay` 字段（任务卡 S11）由与 `pppoe-bridge.diagnostics` 相同的
`relay_info()` 函数返回；“PPPoE 透传”选项卡据此显示当前状态行：
`enabled`——配置中的 `relay.enabled` 值（没有选项时为 `false`，与引擎一致），
`macs`——`list mac` 条目数（`0`——不设置 ACL，允许所有 LAN 客户端），
`service_rc`/`service_text`——`/etc/init.d/pppoe-relay status` 的响应。

名称未通过 `pb_valid_name` 验证的会话（例如，包含“../”的 `option name`——
该名称会进入 state 文件名）仍保留在响应中并带 `name_valid:false`，但不会
读取其状态和重拨等待；状态选项卡会用文字标记此类会话（引擎会跳过它）。

第二个方法用于故障诊断（任务卡 S8，“诊断”选项卡）：

```
ubus call pppoe-bridge diagnostics
{
  "ok": true, "error": null, "ts": 1792170000, "ubus_error": null,
  "engine": { "available": true, "status_rc": 0,
              "status_text": "wan_device: eth0 …  релей PPPoE (S6): включён …",
              "state_dir": "/tmp/pppoe-bridge", "lease_file": "/tmp/dhcp.clients.leases" },
  "procd": { "available": true, "registered": true, "trigger": true },
  "sessions": [ { "name": "wan2", "state": "paused", "up": false, "ip": null,
                  "mac": "02:00:00:00:00:06",
                  "redial": { "reason": "auth", "delay": 600, "fails": 2, "seconds_left": 574 } } ],
  "cause": { "token": "auth", "source": "pause" },
  "log": { "lines": [ "Fri Oct 16 19:00:00 2026 daemon.warn pppd[2201]: PAP authentication failed" ],
           "error": false, "limit": 20,
           "tags": [ "pppd", "pppoe-bridge", "pppoe-relay", "dnsmasq", "netifd", "usbgadget" ] },
  "relay": { "conf": true, "enabled": true, "macs": 0,
             "server_interface": [ "wan" ], "client_interface": [ "lan" ],
             "service_available": true, "service_rc": 0, "service_text": "running" },
  "inbound": {
    "legacy": null,
    "bindings": [ { "mac": "02:00:00:00:00:05", "session": "wan1",
                    "mode": "ports", "ports": [ "5900" ],
                    "ip": "198.51.100.5", "rules": 1 } ],
    "rules": [ { "section": "inb_1_1", "name": "inbound-wan1-1",
                 "ip": "198.51.100.5", "port": "5900", "proto": null,
                 "target": "ACCEPT" } ],
    "unbound": []
  },
  "gadget": { "udc": "ff580000.usb", "netdev": true, "bridge_port": true }
}
```

`inbound` 字段（任务卡 S12、S15）——**按绑定**列出的入站策略和引擎的实际
规则：`bindings[]`——带 `mode`/`ports` 的 `config binding` 节（没有选项时
`mode: null`，选项卡显示 `all`）、会话 IP（`ip`）和按 `dest_ip` 匹配的规则
数量（`rules`）；`rules[]`——`/etc/config/firewall` 中的
`inb_<会话>_<N>` 规则；`unbound[]`——没有对应 IP 绑定的规则（最近的
`ifup`/`reload` 会将其移除）；`legacy`——遗留的过时配置
`settings.inbound_mode`（不存在时为 `null`）。“诊断”选项卡根据此字段
绘制“入站连接 (WAN→LAN)”部分。

插件有意不翻译令牌字段（`cause.token`：
`auth|timeout|peer|decline|dnsmasq|relay|device|none`、`sessions[].state`：
`up|down|paused`、`cause.source`：`pause|log|none`）——选项卡通过 `_()`
生成标签，否则这些字符串不会进入 pot/po（任务卡 S7）。这里的原因解析
重复了 `common.sh` 中 `pb_diag_token` 的逻辑（通过 SSH 执行的 `doctor`）——
`tests/procd-doctor-test.sh` 负责保证二者一致。

ACL 允许读取两个方法（`root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json`
中的 `"pppoe-bridge": [ "status", "diagnostics" ]`）：如果没有
`diagnostics` 行，选项卡会收到 rpcd 返回的“Access denied”。

数据来源（只读）：

| 内容 | 来源 |
|---|---|
| 会话/绑定组成、`settings` | 通过原生 `uci` 模块（`cursor()`）读取 `/etc/config/pppoe-bridge` |
| 公网 IP、客户端网关、设备、表、绑定 MAC | 引擎状态 `/tmp/pppoe-bridge/session.<名称>`（`PB_ST_*`，引擎会从 ppp 移除地址——无法向 netifd 查询） |
| 已设置的重拨等待 | `/tmp/pppoe-bridge/redial.<名称>` |
| 分配给客户端的租约 | `/tmp/dhcp.clients.leases`（dnsmasq 的 `clients` 实例） |
| `up`/uptime | `ubus call network.interface dump`（netifd） |
| 会话设备是否存在 | `/sys/class/net/pppoe-<名称>` |

ubus 通过**外部命令**调用（`fs.popen`），而不是同名 ucode 模块：插件保持
同步，不引入 uloop，并且可以在主机上使用替代的 `ubus`（`PB_UBUS_CMD`）
检查逻辑。ubus 不可用或返回无效数据不会导致整个响应失败：填充
`ubus_error` 字段，其余数据（包括引擎状态中的 IP）仍然保留。

变量 `PB_STATE_DIR`、`PB_DNSMASQ_LEASES`、`PB_IFACE_DIR`、`PB_UBUS_CMD`
可覆盖路径和命令——仅用于主机检查，镜像中未设置。

ACL（`root/usr/share/rpcd/acl.d/luci-app-pppoe-bridge.json`）：

* `read`：ubus `pppoe-bridge.status`；uci `pppoe-bridge`、`dhcp`、`network`
  （各个 Map 会读取这些配置）；
* `write`：uci `pppoe-bridge`、`dhcp`；`file`——严格限定为
  `/sbin/firstboot -y` 和 `/sbin/reboot`（重置按钮），另加 ubus `file exec`。

菜单项和选项卡的访问由 ACL 组 `luci-app-pppoe-bridge` 控制（menu.d 中的
`depends.acl` 字段）。

## 5. 主机检查

```
tests/luci-app-test.sh                # T1–T9, без железа и браузера
tests/procd-doctor-test.sh            # P1–P4/D1–D2/A1 (карта S8): procd-триггер, doctor, proxy_arp
tests/i18n-image-check.sh <镜像>     # переводы в собранном образе (карта S7)
```

检查内容（完整列表见脚本头部）：

* **T1** JSON（menu.d、acl.d）和 JS 语法（对每个选项卡文件执行
  node --check，文件包装在函数体中——与 LuCI 的加载方式相同）；
* **T2** 选项卡在 LuCI 框架桩上执行，模块加载方式与 `luci.js` 相同
  （require 指令 + 顶层 `return`），全局 `E` 复现 `L.dom.create`（树中的
  Promise 属于异常，与浏览器中相同）：检查配置节/选项声明、值验证（会话
  名称、MAC、4 个会话上限、只能绑定到活动会话）、空配置和重置面板（未经
  确认不执行命令；firstboot/rpcd/reboot 失败不会显示为成功重置——浏览器
  不会跳转到 10.67.0.1）（`tests/luci-views/views-test.js`，300 项检查；
  还包括“诊断”选项卡：完整 rpcd 响应、空状态、rpcd 错误和 ACL 拒绝；
  任务卡 S11 的“PPPoE 透传”选项卡：表单、默认“禁用”、MAC 验证和规范化、
  写入 `list mac`、来自 `status.relay` 的状态行，以及不存在入站配置块
  （S15 已将其移至绑定）；“绑定”选项卡：绑定的入站策略（三种模式、默认
  `all`、端口列表根据 `depends` 显示、端口/范围验证）和 **S15 审查的 K1
  修复**——在含过时 `settings.inbound_mode`（`none` 和 `ports`+列表）的
  配置上，表单显示实际生效的模式和端口，而按 `form.js` 模拟完整 `parse()`
  不会向绑定写入 `all` 或任何其他内容）；
* **T3** 表单保存：表单值经过 `validate()`/`write()` 并进入 UCI 模型
  （模拟 `form.js` 的 `CBIAbstractValue.parse`），生成的 UCI 文件由**真实的
  S2 引擎**读取（`common.sh` 中的 `pb_sessions`/`pb_bindings`/
  `pb_session_addr_mode`）：已禁用的会话及其绑定被丢弃，会话的 `addr_mode`
  覆盖设备设置，`inbound_mode`/`inbound_port` 传递到 `pb_inbound_*`
  （任务卡 S12），模式拼写错误会被拒绝；
* **T4** 表单的范围和默认值与引擎常量核对（`common.sh`：
  `pb_uint_setting …`、`PB_DEF_*`、MTU 为 576..1500）；对于中继（S11）——
  默认“禁用”（`PB_DEF_RELAY_ENABLED=0`）以及表单字段（`Flag relay.enabled`、
  `DynamicList relay.mac`、`macaddr`、`PB.relayMacError`、将列表写入 uci 的
  自定义 `write()`）与选项卡声明一致，并检查没有自己的应用配置 ubus 调用；
  对于入站（S12）——默认 `all`（`PB_DEF_INBOUND_MODE`）与表单 `o.default`
  一致，`DynamicList inbound_port`、`o.depends('inbound_mode', 'ports')`
  以及 `common.js` 中的模式列表 `INBOUND_MODES`；
* **T5** rpcd 插件由真实的 **ucode** 执行（从镜像树构建的主机版本），使用
  替代 `uci` 模块（`tests/ucode/lib/uci.uc`）、状态/租约文件、替代 `ubus`
  和 `/sys/class/net` 树：空配置 → `ok:true, sessions:[]`；填充示例 →
  IP/网关/MAC/租约/uptime/等待；ubus 返回无效数据和 ubus 缺失 → 设置
  `ubus_error`，但不丢失响应；`session.addr_mode` 覆盖
  `settings.addr_mode`；期限不是数字的租约被丢弃（ucode 中的 `int()` 返回
  NaN，而非 null）；UCI 中的会话名不会进入 state 文件路径
  （`session.<名称>` 和 `redial.<名称>`：`name_valid:false`，不会将其他文件
  读取为状态或重拨等待）；
* **T6** “插件响应 → 状态选项卡”联动：JS 选项卡渲染真实插件返回的 JSON
  （完整验证数据架构）；
* **T7** 软件包组成：menu.d 中的选项卡都有对应文件，菜单中的选项卡顺序为
  会话 → 绑定 → 透传 → 状态 → 诊断 → 管理（按 `order` 排序），ACL 覆盖
  uci 配置以及重置按钮执行的那些命令，rpcd 插件位于
  `/usr/share/rpcd/ucode` 且不是 world-writable；
* **T8** 软件包已加入构建（`build/build.sh`、`build/config.seed`）：启用
  LuCI 语言（`CONFIG_LUCI_LANG_ru`、`CONFIG_LUCI_LANG_zh_Hans`），且
  `build.sh` 在 `make defconfig` 后核对四个翻译软件包
  （`luci-i18n-pppoe-bridge-ru`/`-zh-cn`、`luci-i18n-base-ru`/`-zh-cn`）——
  `defconfig` 会静默丢失 HIDDEN 软件包的直接符号；
* **T9** 本地化（`tests/i18n-check.py` + `msgfmt` + `po2lmo` + LuCI
  扫描器）：所有用户可见字符串都位于 `_()` 内（
  `tests/luci-views/views-test.js` 中的分词器，技术字面量来自 `RAW_OK`
  列表），源码中的 msgid 集合与 `po/templates/pppoe-bridge.pot` 一致（没有
  模板之外的字符串，也没有过时条目），`po/ru` 和 `po/zh_Hans` 覆盖 100%
  msgid 且没有 fuzzy，`%s`/`%d` 占位符未丢失，`.lmo` 可由标准 `po2lmo`
  构建且包含翻译，扫描器重新生成模板会得到相同文件。

任务卡 S8 单独检查（`tests/procd-doctor-test.sh`，见脚本头部）：在
`rc.common`/`procd.sh` mock 上模拟 procd 环境（mock 与镜像源码核对：钩子
名称、关闭服务时调用 `service_triggers`、触发器命令公式）——注册
`pppoe-bridge` 服务、带 `/etc/init.d/pppoe-bridge reload` 命令的
`config.change` 触发器、不订阅 `network`（无循环）、不重启网络的 boot
阶段、执行触发器命令（“Save & Apply”应用配置修改）、没有
`service_triggers` 的变体（监控检查失败）、`stop`/`apply`/`status` 命令、
`doctor` 场景（没有会话 / auth-fail / timeout）、`doctor` 与 rpcd 插件对
同一日志样本的原因解析一致，以及默认 `proxy_arp=0`（引擎、表单、插件、
示例）并验证为 `0` 时不写入 sysctl，为 `1` 时写入。

单独的镜像检查（需要已构建的 sysupgrade，`tests/i18n-image-check.sh`）：
从 rootfs 提取 `/usr/lib/lua/luci/i18n` 目录的 `.lmo`，构建主机模块
`luci.core`（与 `luci.mk` 安装到设备的代码相同，即 `lib/luci.c` +
`lib/lmo.c`），并**使用 LuCI 自身代码翻译选项卡字符串**：`ru` → 俄语，
`zh-cn` → 中文；对照——没有目录的语言（`de`）使字符串保持英语
（`translate()` → null，而 UI 代入 msgid：ucode `dispatcher.uc`，
`_: (...args) => translate(...args) ?? args[0]`）。由此在无需浏览器和硬件
的范围内，覆盖验收项“选择 RU/ZH 会同时翻译插件和基础界面”。

运行依赖：`node`（Debian：`apt-get install nodejs`）和主机版 ucode 构建
（在镜像树中执行 `make package/utils/ucode/host/compile`——脚本会自行执行；
可用 `LUCI_TEST_NO_UCODE_BUILD=1` 禁用）。没有这些依赖时，T2/T5/T6 检查
标记为 SKIP，而不是“通过”。

2026 年 10 月 14 日运行（S3 + 审查修复 t_8917cdb5 和 t_b35e9d8d）：
`luci-app-test.sh` **83 项检查，0 项失败，0 项 SKIP**，选项卡
（`tests/luci-views`）另有 **163 项检查，0 项失败**。

2026 年 10 月 16 日运行（任务卡 S7——本地化）：`luci-app-test.sh`
**119 项检查，0 项失败，0 项 SKIP**（其中 T9/i18n 为 13 项检查，选项卡为
**165 项检查，0 项失败**）；镜像中有 `luci-i18n-pppoe-bridge-ru`/`-zh-cn`
（1.0.0-r1）和 `luci-i18n-base-ru`/`-zh-cn`，镜像 sha256 为
`7ad0e8bbc59cc6ffe4153999d0753058913c417e6395314886287b32f815aa19`（
`build/verify_image.sh` 步骤 2б/5——121 项检查，0 项失败；
`tests/validate_image.sh`——180/0；负向对照 `validate_image-negative.sh`
——17/0，四个变异镜像，包括没有 `pppoe-bridge.ru.lmo` 的镜像；
`tests/i18n-image-check.sh`——13/0（LuCI 代码使用镜像自身目录翻译选项卡
字符串：ru 15/15，zh-cn 15/15，对照——没有目录的语言保持英语）。

## 6. 本地化（EN / RU / ZH）

LuCI 规则：**代码中的源文本为英语**，同时作为 `msgid`；翻译存放在独立
文件中，由翻译目录加载。任务卡 S7 之前选项卡中的俄语文本已全部移至
`po/ru`——管理员选择俄语时，会看到与以前相同的措辞。

| 内容 | 位置 | 构建方 |
|---|---|---|
| 翻译模板（msgid） | `po/templates/pppoe-bridge.pot` | `build/i18n-pot.sh` → LuCI feed 的 `build/i18n-scan.pl`（xgettext + msguniq） |
| RU 翻译 | `po/ru/pppoe-bridge.po` | `luci.mk` → 软件包 `luci-i18n-pppoe-bridge-ru`，文件 `/usr/lib/lua/luci/i18n/pppoe-bridge.ru.lmo` |
| ZH（简体）翻译 | `po/zh_Hans/pppoe-bridge.po` | `luci.mk` → `luci-i18n-pppoe-bridge-zh-cn`，文件 `pppoe-bridge.zh-cn.lmo` |
| LuCI 基础界面 | feed 软件包 `luci-i18n-base-ru`、`luci-i18n-base-zh-cn` | `build/config.seed` 将它们加入镜像（`base.ru.lmo`、`base.zh-cn.lmo`） |

进入模板的内容包括：选项卡中 `_('…')` 内的字符串、`menu.d` 标题（菜单项
由同一个软件包翻译）以及 `acl.d` 中的 ACL 描述。

在 LuCI 中的工作方式：加载器确定请求语言（依据 `/etc/config/luci` 的
`determine_request_language`，否则依据 `HTTP_ACCEPT_LANGUAGE`），翻译目录
（ucode `dispatcher.uc`）加载 `/usr/lib/lua/luci/i18n` 中的**所有**
`*.<语言>.lmo`。因此只需一个翻译软件包，无需在选项卡中注册任何内容。
Web 界面中的语言列表根据 `/etc/config/luci` 文件的 `languages` 节构建：
翻译软件包的 `uci-defaults`（`etc/uci-defaults/luci-i18n-<名称>-<语言>`）
会填充该节——没有它们，语言不会出现在下拉列表中。

代码字符串规则（由 §5 的运行检查保障）：

* 所有用户可见字符串只能通过 `_('…')`；不使用
  `'часть ' + 'продолжение'` 这类拼接：字符串写成一个字面量，变量替换使用
  `.format()`（`%s`、`%d`），否则短语的一部分会进入单独的 `msgid`，导致
  翻译被拆分；
* `_()` 之外的多词字面量只允许是技术字符串（LuCI 加载指令、CSS 类），
  且必须明确列入 `tests/luci-views/views-test.js` 的 `RAW_OK` 列表；
* rpcd 插件不返回界面文本：rpcd 上下文中没有 `_()`（翻译目录位于 LuCI
  Web 加载器中），因此 `pppoe-bridge.uc` 返回数据和代码（`redial.reason`：
  `auth|fail|stop|up`、`name_valid`、`enabled`），选项卡负责生成标签。
  插件中唯一的字符串是诊断字段 `ubus_error`（供
  `ubus call pppoe-bridge status` 和 syslog 使用，不显示在 UI 中）。

### 如何添加语言

1. 将模板复制到语言目录：
   `mkdir -p po/<lang> && cp po/templates/pppoe-bridge.pot po/<lang>/pppoe-bridge.po`。
   目录是 luci.mk 中 `LUCI_LANGUAGES` 的语言代码（`ru`、`de`、`zh_Hans`、…），
   文件名是不带 `luci-app-` 的软件包名（`pppoe-bridge`）：luci.mk 根据这两项
   生成软件包名和 `.lmo` 文件名。
2. 为**所有** msgid 填写 `msgstr`，保留 `%s`/`%d` 占位符（否则
   `tests/i18n-check.py` 和 `msgfmt --check` 会失败）。
3. 将翻译加入镜像：在 `build/config.seed` 中设置
   `CONFIG_PACKAGE_luci-i18n-pppoe-bridge-<alias>=y`（别名为
   `LUCI_LC_ALIAS.<lang>`，`zh_Hans` 对应 `zh-cn`），把符号加入
   `build/build.sh` 的核对列表（在 `make defconfig` 之后，如果 `.config`
   中没有该符号就会失败），并将文件 `<basename>.<alias>.lmo` 和
   `etc/uci-defaults/luci-i18n-pppoe-bridge-<alias>` 加入
   `build/verify_image.sh`（步骤 2б）和 `tests/validate_image.sh`
   （步骤 2б）的列表。
4. 运行 `tests/luci-app-test.sh`：T9 检查每种语言 100% 覆盖、
   `msgfmt --check`、使用标准 `po2lmo` 构建 `.lmo` 以及模板的时效性。

基础界面翻译是独立的 feed 软件包（`luci-i18n-base-<alias>`）：没有它们，
选择 RU/ZH 只会翻译插件而不会翻译 LuCI 本身，因此镜像中两类软件包都包含
（见上表）。

## 7. 边界和仍需实机验收的内容

* 此任务卡未进行浏览器验收（构建主机上既没有设备，也没有 LuCI 测试台）：
  LuCI 框架由桩替代，JS 使用 `node` 检查。真实设备上的“保存并应用”点击
  路径属于 QA/S5。
* 通过“添加”按钮创建的会话会立即进入配置（`handleAdd` → `map.save`），
  而用户名/密码在保存表单时必填——也就是说，配置中可能出现“半填写”的
  配置节（引擎会看到它并尝试拨号；重拨受 `redial_*` 等待机制保护）。只要
  存在这样的配置节，LuCI 就不会允许保存表单，直到填写用户名和密码。
* UI 有意不提供会话重命名：名称就是 UCI 节名，`binding.session` 和设备名
  `pppoe-<名称>` 都依赖它；重命名需要手动修改
  `/etc/config/pppoe-bridge` + 对引擎执行 `reload`。
* 通过表单更改 `wan_device`/`lan_device`/`mtu` 和 `usb_mode` 不会重启设备：
  参数由引擎在 `reload` 时应用（“保存并应用”按钮），而 `usb_mode` 在下次
  重启时应用（任务卡 S1）。
* 表单不修改 `/etc/config/network`（显示 mgmt 地址除外）：客户端网关地址、
  路由规则和 MSS-clamp 完全由 S2 引擎负责。
* 在 `net24` 和 `strict32` 下检查真实客户端（Windows/Linux/路由器）、真实
  BRAS、通过按钮实际恢复出厂设置——需要在硬件上完成（QA/S5，
  docs/zh-CN/pppoe-engine.md §9）。
* “PPPoE 透传”选项卡（任务卡 S11）：主机上已检查表单（具体写入 uci 的
  内容）、引擎对已保存配置的解析（`pb_relay_load`、`pb_relay_macs`）、带
  `relay` 字段的 `status` 响应和三种语言。实际点击“保存并应用”并启动、
  停止 `pppoe-relay` 服务——需要在设备上验收（QA）：应用路径本身是标准
  procd 触发器 `config.change`（任务卡 S8）和 `pb_relay_apply`
  （任务卡 S6/S9），选项卡没有单独调用。
