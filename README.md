# ProxyTrafficMenu

在 macOS 菜单栏里查看 Clash Verge Rev 的代理流量、订阅扣量和应用排行。点击菜单栏图标，先看今天用了多少，再展开「上传、下载与对账」查哪个进程访问了哪个域名。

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
- **对账** 在同一运行会话内，用两次新鲜读数之间的本机代理量对比扣量。读数时间与采集时间相差超过 15 秒时跳过。参考倍率固定为 ×2，请按实际套餐解读。采样中断会标注。
- **日期与单位** 固定使用 Asia/Shanghai，每天 00:00 换日。界面采用二进制换算，1 GB 对应 1,073,741,824 字节。

## 本地监控与可选外部探针

默认只读取本地状态。监控按 TUN 已开启、Rule 模式和 Claude 相关连接应经过指定策略组的假设发出提醒。程序不修改分流或防火墙，也不阻断连接。策略组默认名为 `PROXY`。如果实际名称不同，请退出应用，将下面的示例替换为自己的组名后执行，再打开应用。

```sh
defaults write io.github.likeashot.ProxyTrafficMenu ExpectedGroup -string '节点选择'
```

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
