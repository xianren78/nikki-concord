<div align="center">

# Nikki Concord

**OpenWrt 上 Rust Concord 内核的实验性移植与资源占用测试 · 基于 OpenWrt Nikki**

**简体中文 · [English](README.en.md)**

</div>

> **Direct** · 本分支基于官方 v0.1.0-r53。通过 build-direct.yml 构建的 APK/IPK 使用静态 musl 和 jemalloc，直接运行 `/usr/libexec/nikkic/concord`，不打包 tsnet 动态库。升级默认使用 `xianren78/nikki-concord`，可通过 `NIKKIC_UPDATE_REPO` 覆盖。版本号取自发布标签或手动构建输入。

---

## 实验性质与免责声明

> [!IMPORTANT]
> - **实验目的与非长期维护**：本项目仅为个人实验性质的技术尝试，初衷是**研究和验证 Rust 编写的 Concord 内核在 OpenWrt 低内存路由器上的实际运行效果与闪存/内存占用表现**。本项目**不是长期维护项目**，不承诺持续更新、问题修复或技术支持，随时可能停止维护或归档。如有长期使用或定制需求，建议有兴趣的开发者基于源码自行 fork 构建，或关注并等待 [OpenWrt Nikki](https://github.com/nikkinikki-org/OpenWrt-nikki) 等上游官方项目的原生整合。
> - **用途与合规声明**：本仓库仅提供开源项目的适配、构建与打包脚本，**不包含、不提供、也不推荐任何节点、订阅或第三方网络服务**。所有代码与构建产物均按「原样」（AS IS）提供，不附带任何明示或暗示担保；仅限合法合规的技术学习、性能测试与研究用途，使用者须自行评估风险并严格遵守所在地法律法规，相关后果由使用者自行承担。
> - **独立性说明**：本项目与 OpenWrt、OpenWrt Nikki、Concord、Zashboard 等上游项目无官方从属或背书关系，各上游代码的版权与开源许可均归原作者所有。

本包将 [OpenWrt Nikki](https://github.com/nikkinikki-org/OpenWrt-nikki) 的服务脚本和 LuCI 界面移植到独立命名空间（**服务 → Nikki Concord**，独立配置与 nftables 表），并集成 [Concord](https://github.com/concord-net/concord) 内核与 [Zashboard](https://github.com/Zephyruso/zashboard) 面板，用于隔离对比测试。

---

## 实验关注点

这个实验想了解，在闪存和内存有限的 OpenWrt 路由器上，运行 Rust 编写的 Concord 核心会怎样影响整套服务的资源占用和运行表现。以 Linksys E8450 为例，观察解包后的文件大小，以及服务在空载、短时并发和停压后的内存占用。

下方对比采用相同的隔离负载，记录两套部署的 RSS、请求完成情况和吞吐。结果反映这两套部署在该条件下的表现，包含核心实现和内存分配器设置的影响。本次对比未覆盖长期稳定性、CPU 开销和极限吞吐。

---

## 闪存与内存对比

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/benchmark-zh-dark.svg" />
  <source media="(prefers-color-scheme: light)" srcset="assets/benchmark-zh-light.svg" />
  <img alt="Nikki Concord 闪存与内存占用对比" src="assets/benchmark-zh-light.svg" width="100%" />
</picture>

**E8450 日常观察**：Nikki Concord r27 约 **28–34 MiB RSS**；上图空载与峰值数据来自 Linksys E8450（OpenWrt 25.12.6）约 50 秒的隔离网络压测。

<details>
<summary>查看详细对比数据与测试条件</summary>

| 对比项 | 原版 Nikki 1.26.2 + Mihomo v1.19.34 | Nikki Concord (r27) | 差异 |
| :--- | ---: | ---: | ---: |
| **闪存占用**（解压后文件合计） | **54.82 MiB** | **29.51 MiB** | **-25.31 MiB（-46.2%）** |
| **内存占用**（服务进程 RSS 合计） | 空载 **46.58 MiB** · 峰值 **79.49 MiB** | 空载 **16.23 MiB** · 峰值 **18.58 MiB** | 空载 **-30.35 MiB** · 峰值 **-60.91 MiB** |

- **测试条件**：隔离网络、48 个本地 SOCKS5 测试节点与 8 个规则集（120,290 条规则），开启 DNS Fake-IP、Fake-IP 持久化与 TUN；每秒约 20 个新建 HTTPS 请求（最高 32 并发，持续约 50 秒，共 1,000 请求均零失败，吞吐约 2.54 MiB/s）。停压 30 秒后原版为 79.50 MiB，Concord 为 18.55 MiB。

</details>

---

## 注意事项

完整协议与字段差异见 [Concord 上游兼容性说明](https://github.com/concord-net/concord/blob/3eb1c48768551095ed85057169bfd1ab760c0261/docs/compatibility.md)。

- **Tailscale 网络（`mesh.tailscale`）**：新旧 LuCI 均可在「代理配置 → Tailscale」下载并启用组件。组件独立下载，安装包保持同一包型。服务运行时切换开关会重启。启用时会在 Concord 启动阶段加载已校验的库，并在 YAML 中通过 `mesh.tailscale`（设置 `enable: true`）加入 Tailnet（已按 Concord 上游切换为 `mesh.tailscale`，不再使用旧版 `proxies: type: tailscale`）。升级后如果组件校验值变化，需在同一设置里重新下载。以 musl C 编译器和 `CONCORD_TSNET_MUSL=1 crates/tsnet/go/build.sh` 构建组件（需匹配 `crates/tsnet/go/go.mod` 指定的 Go 版本），使用加上 `--features jemalloc` 的动态 musl 核心（交叉编译 `aarch64` 须同时设置 `JEMALLOC_SYS_WITH_LG_PAGE=12` 以匹配 OpenWrt 4 KiB 页）并以 `CONCORD_TSNET_SHA256` 固定组件校验值，使用 `build-root.py --tsnet <library> --tsnet-assets <directory> --release-version <version>` 生成下载文件和包内清单。把下载文件与普通安装包放在同一 GitHub Release。
- **绕过大陆 IP**：新旧 LuCI 均在「代理配置 → 绕过」显示 CNIP 和 CNIPv6 来源，可按路由器本地时间设定每日更新。两份规则来自同一清单，分别按地址族载入。
- **本机代理与自定义防火墙**。Nikki Concord 保留 `ct mark` 的 `0x40000000` 位，用于本机 TCP TPROXY 下 Concord 出站连接的旁路，以及本机 TCP TPROXY 或 TUN 下订阅直连重试的旁路。订阅直连下载进程使用组 ID `9913`。共存的防火墙规则应保留该连接标记位，在连接标记和数据包标记之间仅复制自己使用的位。其他服务应使用自己的组 ID。
- **面板与自动分级重载**：对外监听控制器须配置 API 密钥。更新 Zashboard 时会校验 Concord 适配，不兼容的更新会保留现有面板。重载默认按变更范围自动选择热重载（节点/订阅/策略组/分流规则）、原子更新 nftables（防火墙规则）、重建路由（策略路由）或带过渡守护表的完整重启（TUN/控制器/procd 关键变更）；此前关闭旧版 `fast_reload` 的用户在升级后也会默认进入自动模式，如需每次重载都强制完整重启，可在界面开启「始终完整重启」（`option force_restart '1'`）。

---

## 上游项目与许可

| 项目 | 作用 | 说明 |
| :--- | :--- | :--- |
| [**OpenWrt Nikki**](https://github.com/nikkinikki-org/OpenWrt-nikki) | 服务脚本与 LuCI 基础实现 | 仓库保留用于构建的 v1.26.2 源码与对应许可，并适配合入 v1.27.0 的 TUN 重建路由恢复 hotplug、nftables set flags 与 sysupgrade 缓存保留修复 |
| [**Concord**](https://github.com/concord-net/concord) | Rust 网络内核 | 固定上游提交与本项目补丁位于 `core/`，第三方许可随源码保留 |
| [**Zashboard v3.30.0**](https://github.com/Zephyruso/zashboard/releases/tag/v3.30.0) | 内置网页面板 | 仓库保留原有许可与第三方声明 |
