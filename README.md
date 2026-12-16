# ProxyTrafficMenu

在 macOS 菜单栏里查看 Clash Verge Rev 的代理流量、订阅扣量、应用排行和 Claude 连接告警。点击菜单栏图标，先看今天用了多少，再展开「上传、下载与对账」查哪个进程访问了哪个域名。

<p align="center">
  <img src="docs/light.png" width="44%" alt="浅色菜单预览">
  <img src="docs/dark.png" width="44%" alt="深色菜单预览">
</p>

界面预览使用模拟数据。原生 Swift / AppKit，支持深浅色，按北京时间统计。

## 快速开始

需要 macOS 12 或更高版本、带 Swift 编译器的 Xcode 或命令行工具，以及正在运行的 Clash Verge Rev 和 Mihomo。构建脚本只使用本地工具，生成适用于当前 Mac 的临时签名应用。

```sh
git clone https://github.com/LIKEASHOT/ProxyTrafficMenu.git
cd ProxyTrafficMenu
./build.sh
open build/ProxyTrafficMenu.app
```

可将生成的应用拖入「应用程序」。程序只显示菜单栏图标。构建时自动运行离线自测。若菜单一直显示等待连接，先运行以下命令检查本机控制接口。

```sh
build/ProxyTrafficMenu.app/Contents/MacOS/ProxyTrafficMenu --check
```

程序优先访问 Clash Verge Rev 的 Unix 套接字，也支持本机回环控制接口。默认从 `~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/` 读取配置和订阅计数。无需把订阅链接填进源码。

## 如何理解用量

- **本机代理流量** 每隔约 350 毫秒从 Mihomo 读取连接快照，累计上传与下载增量。排除空链以及含 DIRECT、REJECT、REJECT-DROP、PASS 的链。短连接和睡眠期间的流量可能漏记。未归类差额可能包含直连。
- **应用与域名** 是同一批字节的两个视角，不能相加。主页显示前四名，展开最多显示 50 名。上传下载明细显示流量最高的 20 个进程与域名组合。
- **订阅扣量** 取自当前订阅的累计读数增量，按本机观察到刷新的日期入账，可能滞后或包含其他设备。计数回退时重新建立基线。
- **对账** 在同一运行会话内，用两次新鲜读数之间的本机代理量对比扣量。读数时间与采集时间相差超过 15 秒时跳过。默认按 ×1 估算。采样中断会标注。
- **日期与单位** 固定使用 Asia/Shanghai，每天 00:00 换日。界面采用二进制换算，1 GB 对应 1,073,741,824 字节。

### 调整计费倍率

在菜单栏打开「上传、下载与对账 → 参考计费倍率」，选择 ×0.5、×1、×1.5、×2、×3 或 ×5。选择会保存在本机，下次打开菜单时生效。

差额 = 订阅实际扣量 − 本机代理流量 × 参考倍率。例如，本机传输了 1 GB，订阅扣了 2 GB。选 ×1 时差额为 +1 GB，选 ×2 时差额为 0。切换倍率只会重新计算各期显示的差额，原始记录保持不变。该设置全局生效，混用不同倍率节点时只能作为参考。

## Claude Code 与 Claude 桌面端的防泄漏监控

打开「防漏监控」可查看当前连接和最近提醒。默认开启本地检查，无需启用外部探针。

| 检查项 | 插件如何判断 |
| --- | --- |
| 内核状态 | 每 15 秒检查一次，TUN 关闭、未使用 Rule 模式或无法读取内核时提醒 |
| Claude 连接 | 识别进程名 `claude`、`/Applications/Claude.app/` 下的进程，或命中下列四个域名及其子域的连接 |
| 连接链 | 对未被拒绝的连接，若链中出现 `DIRECT` 或缺少预期策略组，显示告警 |
| 可选 DNS 检查 | 检查两个核心主机的系统 IPv4 回答是否在 Fake-IP 池内，并尝试从生成配置中识别四个域名的专用 DoH 策略 |

### 配合现有网络策略使用

1. **指定分流。** 如果希望 Claude 固定出口，可为它选定稳定节点，并把以下示例合并到 Mihomo 现有的 `rules` 中，放在可能提前匹配的直连规则和 `MATCH` 之前。将 `PROXY` 换成实际存在的策略组。示例仅覆盖插件检查的四个域名后缀。

   ```yaml
   - DOMAIN-SUFFIX,anthropic.com,PROXY
   - DOMAIN-SUFFIX,claude.ai,PROXY
   - DOMAIN-SUFFIX,claude.com,PROXY
   - DOMAIN-SUFFIX,claudeusercontent.com,PROXY
   ```

2. **对齐插件的预期策略组。** 默认值为 `PROXY`。若组名不同，退出插件后执行下方命令，再重新打开。此设置只改变插件的判断条件。

   ```sh
   defaults write io.github.likeashot.ProxyTrafficMenu ExpectedGroup -string '节点选择'
   ```

3. **让 Claude Code 连接本地代理。** 可在 Claude Code 的运行环境中将 `HTTP_PROXY` 和 `HTTPS_PROXY` 指向本机 HTTP 代理端口。检查已有代理变量和 `NO_PROXY`，避免配置冲突。若要求代理中断时阻止外连，需另行配置应用防火墙，例如 LuLu，仅允许目标 CLI 访问本地代理，并独立验证阻断效果。
4. **核对实际连接。** 发起一次 Claude 请求，在 Mihomo 中检查进程、目标主机、命中规则和连接链，再核对插件显示。告警时先检查组名和分流顺序。若组内会自动切换节点，还需另行核对出口稳定性。

**监控边界**　插件只读观察 Mihomo 可见的连接，不会写入规则、设置 DNS 或阻断流量。绕过内核的直连和采样间隔内结束的连接可能不可见。其他应用访问这些域名也会被计入。无告警不能证明真实 IP 未泄漏，命中策略组也不能证明出口 IP 固定。

参考 [Claude Code 网络配置](https://code.claude.com/docs/en/network-config) 和 [Mihomo 路由规则](https://wiki.metacubex.one/config/rules/)。

## 可选外部探针

**外部探针默认关闭。** 启用后会在启动、唤醒、网络变化时及每 15 分钟尝试探测，也可在菜单中手动触发。此功能需要 `/usr/bin/python3`。请先了解以下网络行为。

- 为取得直连参考值，探针会尝试绑定物理网卡绕过隧道访问 IP 回显服务。该服务可能看到真实公网 IPv4。另有经本机代理发出的 HTTPS 对照请求。
- 探针会访问 Google DNS、ip.sb、dnscheck.tools、ip-api.com、ipinfo.io，以及小米、哔哩哔哩、Google 和 Cloudflare 的 STUN 服务。部分查询会传递解析器 IP。还会查询 Claude 相关域名的系统 DNS 回答。
- 结果反映探针自身的网络路径。不同应用可有不同的分流规则，单次探测不能证明其他进程的出口或 DNS 路径。

确认接受这些请求后，可退出应用并执行以下命令，重新启动后生效。

```sh
defaults write io.github.likeashot.ProxyTrafficMenu ActiveProbes -bool true
```

关闭时将 `true` 改为 `false` 并重启应用。

## 数据与隐私

账本保存在 `~/Library/Application Support/ProxyTrafficMenu-Community/daily.json`，包含进程名、域名或 IP、流量、订阅配置标识及历史用量。文件为本地明文，退出应用后可自行备份或删除。请勿将账本、Clash 配置、订阅地址或带有真实连接信息的截图提交到仓库或 Issue。

[MIT License](LICENSE)
