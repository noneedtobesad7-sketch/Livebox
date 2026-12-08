# Livebox

简体中文 · [English](README.en.md)

<img src="./screenshots/livebox_icon.png" width="120" alt="Livebox">

**在 LiveContainer 里管理侧载 App 的下载、更新与备份。**

Livebox 是 [Lolendor/LBox](https://github.com/Lolendor/LBox)（MIT，已停更）的延续分支，围绕「配合 LiveContainer 使用」这一场景重做：商店源、GitHub 绑定、更新检查、ipa 下载与归档、更新前快照、安装交接，全部按 LC 的实际安装流程设计。

> 本仓库只提供**未签名 IPA**，需要自己签名（Sideloadly / AltStore / SideStore 等）。

---

## 目录

- [为什么需要它](#为什么需要它)
- [功能](#功能)
- [环境要求](#环境要求)
- [安装与首次设置](#安装与首次设置)
- [多任务：安装和更新的前提](#多任务安装和更新的前提)
- [安装与更新的完整流程](#安装与更新的完整流程)
- [目录结构](#目录结构)
- [截图](#截图)
- [常见问题](#常见问题)
- [版本历史](#版本历史)
- [自行构建](#自行构建)
- [许可与致谢](#许可与致谢)

---

## 为什么需要它

LiveContainer 能让没越狱的设备跑改过签名的 App，但它只管「运行」。找新版、下载、留一份旧的、装回去，这些都得另找工具。

Livebox 补的就是这一段：

- 从 AltStore / SideStore / 任意 AltStore 兼容源里搜索、下载 ipa
- 给已装 App 绑定 GitHub Releases 源，比对版本并下载新包
- 下载、保留、备份、快照分开管理，更新前留一份旧版与数据
- 安装统一交给 LiveContainer 自己的安装流程（只有它打的补丁能让 App 在 LC 里启动且数据不丢）

Livebox 自己是跑在 LiveContainer 里的 guest，界面与安装交接都按这个前提设计。

## 功能

**商店**

- 顶部：**我的源文件**（下拉切换源，内置源 + 你添加的所有源）、**外链**（由外链直链生成的本地 feed）、**我的绑定**（由 GitHub 绑定生成的本地 feed）
- 搜索，排序支持名称 / 名称（倒序）/ 版本 / 更新日期
- 「同一 App 多来源时分开显示」：按 Bundle ID + 名称 + 来源 + 描述去重
- 应用详情页按钮随状态变化：**获取 → 更新 → 最新 / 安装**，已安装时右侧固定**启动**

**应用页（我的应用）**

- 四栏：**源文件 / 外链 / 已绑定 / 未绑定**
  - 源文件：只要 App 存在于「我的源文件」的任一源里就归这一栏（与安装方式无关，手动安装同样适用）
  - 外链：源里没有、但手动绑定了 ipa 直链（只比较同一 URL 的 HEAD 变化）
  - 已绑定：源里没有、但有 GitHub 绑定
  - 未绑定：以上都没有
- 行内按钮四态：**下载 → 安装 → 最新**，下载中显示进度 / 继续
- 批量：**全部更新**（只下缺的 ipa）/ **全部安装**（串行交接给 LiveContainer，装完一个再发下一个）/ **未发现更新**
- 「刷新源」只刷新包含这些 App 的源；「检查更新」拉取 GitHub Releases

**下载管理**

- 四个分段：**下载 / 保留 / 备份 / 快照**，各自显示对应目录
- 下载记录：固定高度、最新 3 条常驻可滚动，失败可重试，文件被删会标注
- 「导入本地 ipa」：同名可保留两个或替换
- 每段底部显示位置、项数与占用（递归统计）

**备份体系**

| 能力 | 作用目录 | 份数 |
|---|---|---|
| 保留最新下载 ipa | `ipa_backups/latest/` | 每个 App 保留最近 N 个版本 |
| 更新前备份当前 ipa | `ipa_backups/current/` | 每个 App 保留 N 个旧版安装包 |
| 更新前备份完整快照 | `ipa_fullsnapshots/` | 每个 App 保留 N 个快照（`.app` + 数据容器） |

- 超出份数时从最旧开始删；快照与 ipa 备份分开目录，互不剪枝
- 回退入口在长按菜单中常显：回退到旧 ipa（走 LC 安装）或回退到完整快照（文件级恢复，失败会回滚）

**其它**

- 中英双语（跟随系统 / 简体中文 / English）、深色模式
- 日志：开关、查看、导出 `app.log`（安装、轮询、归档、GitHub 刷新与限流、外链检查、图标来源、自己更新检查）
- 设置内「开源许可」页：Livebox（基于 LBox，MIT）、ZIPFoundation（MIT）、LiveContainer

## 环境要求

| 项 | 要求 |
|---|---|
| 系统 | iOS / iPadOS **17.6+**，arm64 |
| LiveContainer | **3.5.0+**（多任务模式是 3.5.0 引入的） |
| LC 安装选项 | 必须 **Keep App Extensions**（保留 `LiveProcess` 扩展） |
| 经典模式 | **不能**开（开了永远不会多任务） |
| 签名 | 自行签名；本仓库产物**未签名** |

## 安装与首次设置

1. 用 Sideloadly / AltStore / SideStore 给 `Livebox-x.y.z-unsigned.ipa` 签名并安装（建议装进 LiveContainer）。
2. 打开 Livebox，首次会提示「先完成初始设置」，点「去设置」。
3. 设置 › 选择目录：
   - **LiveContainer 目录**：LC 的数据目录（Livebox 要把 ipa 交给它安装）
   - **存储根目录**：一个你找得到的位置
4. 选好后设置里会显示四条路径：下载目录、保留目录、备份目录、快照目录。
5. 在「源」里确认内置源或添加自己的源；需要 GitHub 更新时再绑定仓库。

## 多任务：安装和更新的前提

这是 Livebox 与普通侧载管理器最大的区别。

**单任务**时 LC 的进程本身变成了 guest（也就是 Livebox），宿主 UI 不在，`livecontainer://install` 会被 LC 的 guest hook 拦下——表现是「点了没反应」或弹「重启后安装」。

**多任务**时 guest 跑在 `LiveProcess` 扩展进程里，宿主仍然活着，安装请求才会被接收并弹出安装框。

设置一次即可（二选一）：

- 在 LiveContainer 里进 **Livebox 的应用设置** → 多任务 → **是**（只影响 Livebox）
- 或 LC **设置 › Multitask** → 打开 **Auto Launch in Multitask Mode**（全局）

Livebox 会在安装前自检，不是多任务时弹引导（带「复制步骤」），设置页也显示当前状态。

## 安装与更新的完整流程

```
商店 / 应用页点「下载」   → ipa 落到 ipa_downloads，按钮变「安装」
点「安装」                → 校验 ipa → 归档到 ipa_backups/latest
                          → 备份当前版本到 ipa_backups/current（可选）
                          → 生成完整快照到 ipa_fullsnapshots（可选）
                          → 复制副本到 LC 交接目录
                          → 打开 livecontainer://install?url=…
LC 弹「覆盖更新 / 安装为新 App」→ 选覆盖以保留数据
LC 打补丁并安装           → 回到 Livebox
轮询检测到版本变化         → 刷新列表，按钮落定为「最新」
```

要点：

- 下载目录里的原件永不删除，LC 删除的只是交接副本
- 交接副本回前台清理、启动时清理 10 分钟以上的残留
- 「覆盖更新 / 安装为新 App」弹窗属于 LC，**必须你点一次**
- 批量更新串行执行；120 秒内没检测到版本变化会暂停并询问「继续下一个 / 停止」

## 目录结构

```
<你选的存储根目录>
├── ipa_downloads/            下载与导入的 ipa（安装源，不自动删除）
├── ipa_backups/
│   ├── latest/               「保留最新下载 ipa」
│   └── current/              「更新前备份当前 ipa」
└── ipa_fullsnapshots/        「更新前备份完整快照」（<App>_<版本>_<uuid>/）
```

- 三个文件区都可在下载管理里长按安装 / 删除
- 快照是目录，不是 ipa；占用统计会递归计算

## 截图

| 商店 | 应用 |
|---|---|
| ![商店](./screenshots/store.png) | ![应用](./screenshots/apps.png) |

| 下载管理 | 设置 |
|---|---|
| ![下载](./screenshots/downloads.png) | ![设置](./screenshots/settings.png) |

## 常见问题

**点安装没有反应？**
没开多任务。按上面「多任务」一节设置一次，重启 Livebox 后再试。

**装完了按钮还是「安装」？**
Livebox 会每 2 秒轮询已装版本、最长 120 秒，但只有 LC 那边点了「覆盖更新」才会变。若是滚动 tag（如 `nightly`），还要求发行日期晚于已装时间。

**提示「没有访问 ipa_downloads 的权限」**
存储根目录的授权失效（常见于覆盖安装后）。到 设置 › 选择目录 重新选一次根目录即可；2.2.0 起写入前也会主动重新获取授权。

**GitHub 检查失败 / 绑定失败**
多半是限额：未填 Token 时 60 次/小时，而且**每个已绑定仓库各算一次请求**。到 设置 › GitHub Token 填一个只读 token（Public repositories + Contents: Read-only），限额升到 5000 次/小时；也可以在「源」里关掉自动刷新或降低频率。

**下载的 ipa 不见了？**
不会。2.0.7 起下载的文件只落盘、不删、不自动装；被删除的只可能是 LC 交接目录里的副本。

**「源文件」里没有某个 App？**
按「是否存在于我的源文件」判定。确认对应源已启用并成功刷新过；源被关闭或从未拉到 JSON 时，缓存里没有它就不会命中。

**想定位问题？**
设置 › 日志 › 导出日志，把 `app.log` 发出来（主目录会替换成 `~`，token 会打码）。

## 版本历史

| 版本 | 重点 |
|---|---|
| 1.0 – 2.0 | 品牌化、双语、深色模式、GitHub 源绑定 |
| 2.0.5 | 产物统一为 `Livebox.app` / `Livebox.ipa` |
| 2.0.7 | 停止自动解压，下载文件不再被删 |
| 2.0.9 | 多任务检测与闸门、安装轮询、三态批量、日志、新图标 |
| 2.0.11 | 更新检查频率、预发行归档分通道、包内名字归档、错误日志 |
| 2.1.0 – 2.1.9 | 备份体系重构（保留/备份/快照）、设置四区、下载页三段、恢复多任务安装 |
| 2.2.0 – 2.2.1 | 下载授权兜底、开源许可页 |
| **2.3.0 – 2.3.2** | 源文件/我的绑定分组、源文件栏、商店按钮五态、两组刷新频率、单启动按钮 |
| **2.3.3 – 2.3.6** | 源文件栏批量三态与「刷新源」进度、行内「更新/安装」区分、按版本判定过期、未绑定绑定流程收敛（检查来源只扫描） |
| **2.3.7 – 2.3.13** | 备份链路补全、滚动 tag 更新修复、迁移/重命名数据安全、临时副本目录 |
| **2.4.0** | 下载管理文件区固定 3 行、内部滚动 |
| **2.4.1 – 2.4.4** | 源管理三段、github token、数据还原、绑定名称缓存 |
| **2.4.5 – 2.4.6** | 检查来源限速与失败原因、统一操作横幅、应用页计数框 |
| **2.4.7 – 2.4.9** | 绑定图标自动查找、自己更新检查、外链 |
| **2.4.10 – 2.5.4** | 界面修复与改版：管理源三组、四页标题、下载卡片、设置文案 |

完整说明见 [Releases](https://github.com/noneedtobesad7-sketch/Livebox/releases)。

## 自行构建

无需 Mac，用 GitHub Actions 出未签名包：

```
改代码 → push → Actions「Unsigned Build (Artifact)」→ 下载 Livebox-IPA.zip → 解压得 Livebox.ipa
```

- 工程 `objectVersion = 77`，需要 **Xcode 26+**；CI 默认 `macos-latest`，长期排队时改用 `macos-26`（用 Xcode 16 / iOS 18 SDK 构建会让界面退回旧样式）
- 依赖仅 SPM：ZIPFoundation 0.9.20
- Bundle ID：`NNSAD.Livebox`

## 许可与致谢

- 基于 [Lolendor/LBox](https://github.com/Lolendor/LBox)，MIT License（见 [LICENSE](./LICENSE)）
- 运行宿主：[LiveContainer](https://github.com/LiveContainer/LiveContainer)
- 解压：[ZIPFoundation](https://github.com/weichsel/ZIPFoundation)
- 图标：作者自绘
- 应用内「设置 › 开源许可」可查看以上许可说明
