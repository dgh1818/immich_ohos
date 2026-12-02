---
name: immich-ohos-petal-map
description: Obtain and configure a Huawei Petal Maps API key for the Immich OHOS web map, server reverse geocoding, or the independent Immich Media Tools, using the user's browser.
---

# 用浏览器配置 Petal Maps

全程使用用户的本地浏览器：先查看可用浏览器和已有标签，优先使用已登录的会话；按浏览器工具文档操作，不使用 SSH、终端或绕过页面的接口。先确认用户需要 Immich OHOS 网页动态地图、Immich OHOS 服务端逆地理编码，还是独立媒体工具的逆地理编码；只有后两者需要 Site API。若用户尚未说明是否已有 Key，使用客户端的交互式选择工具询问，Codex 中优先使用 `request_user_input_async`，不可用时通过聊天询问；选项为“已有，测试现成 Key”和“没有，协助申请”。不要要求用户在问答或聊天中发送 Key。已有 Key 优先复用并测试，没有再协助申请；用户在其他 Skill 已回答过时不要重复问。仅配置媒体工具时不需要定制 Immich 服务端或修改其 Key。

在 Codex 中先检查顶层 `mcp__cua_repl.js` 是否可用；首次调用或重置后只执行 `await cua.getState()`，根据返回的浏览器和标签清单选择用户指定或已登录的本机浏览器，再按返回的文档使用 `cua.getTab(...)` 或 `cua.createBrowserTab(...)`。`functions.exec` 的 `ALL_TOOLS` 不包含所有顶层工具，不能仅因其中没有浏览器而声称不可用。其他客户端使用其提供的本地浏览器工具。

需要登录华为或 NAS 时，询问用户是使用浏览器已保存的登录信息，还是自行输入；用户选择手动登录或遇到验证码、二次验证时，将浏览器交给用户。不要索要、输出或记录密码、验证码、API Key 和 Client Secret。项目管理和凭证列表可能直接显示密钥：尽量通过页面复制并在浏览器内粘贴，避免将其写入聊天、截图或日志；如无法安全操作，让用户自行粘贴。

已有 Key 时优先在现有应用页面测试；没有测试入口时先完成部署再测试。只有需要申请 Key 或排查权限时才进入华为开发者中心，不把填入 Key 当作测试成功。

## 华为开发者中心

1. 先在开发者中心根据应用名称、包名和所属项目查找可能的 Immich 项目，向用户展示候选名称并确认；找不到或候选都不对时，请用户提供项目名、应用名或包名。不要假设项目名一定是 Immich，也不要替用户随意选择现有项目。若没有项目或应用，按用户选择创建项目并依用途选择应用平台；网页动态地图的官方准备文档使用 Web 应用。登录后可打开[开放能力管理](https://developer.huawei.com/consumer/cn/hdc-console/#/home/101653523124950014)，选择确认的应用，再进入“开放能力申请”。这里实际有“地图服务”和“定位服务”；根据用途检查已开通状态。定位服务用于设备定位，不要把它等同于服务器逆地理编码。
2. 网页动态地图使用 Map Kit JavaScript API；服务端和媒体工具的逆地理编码使用位置搜索的 Site Web API。华为[Site Web API 准备文档](https://developer.huawei.com/consumer/cn/doc/HMSCore-Guides/web-api-preparations-0000001097891749/)说明项目设置的“API管理”中开通 Site Kit；实际界面以当前控制台为准。另参照[地图准备文档](https://developer.huawei.com/consumer/cn/doc/HMSCore-Guides-V5/javascript-api-preparations-0000001078448006-V5/)，不要仅凭地图或定位开关推断逆地理编码已开通。
3. 在开发者管理的“凭证 → 项目级凭证 → API Key凭证”选择或创建相应项目的 Key，检查“应用限制”和“API限制”；不要误用 Client Secret 或静态图签名密钥。网页动态地图不需要开启、关闭或重置“静态图的签名秘钥”。如用户希望限制网站来源，先询问其实际访问 Immich 网页的域名和内网地址，再按控制台的“HTTP引荐来源网站”格式配置并验证。一把 Key 可以共用，但服务器逆地理编码请求通常没有网页 Referer，网站来源限制可能影响它；必须实测两项服务，必要时使用两把各自受限的 Key。服务开通、创建凭证、协议或付费流程遵循当前浏览器工具的确认要求。

## NAS 和 Immich

如果用户要部署独立媒体工具，请接着使用 [Immich 媒体工具部署 Skill](https://github.com/dgh1818/immich-media-tools/blob/main/.agents/skills/immich-media-tools-deploy/SKILL.md)：按需加入现有 Immich Compose，在工具的“逆地理编码”页面保存并验证 Key。下面的服务器配置只在用户也需要 Immich OHOS 自身的网页地图或逆地理编码时执行。

1. 用户登录 NAS 后，先根据项目名、容器名和镜像查找可能的 Immich 部署并请用户确认；不确定时请用户提供项目名。确认它是 Compose 项目还是单独容器，检查实际配置来源和服务状态。绿联 UGOS Pro 通常从浏览器进入“Docker → 项目 → 目标项目 → Compose配置”；群晖 DSM 从“Container Manager → 项目 → 目标项目 → 详情 → YAML Configurations”。页面名称可能随版本变化，以现场为准。单独的 `.env` 需要在 NAS 文件管理器中编辑对应文件；保留其他变量、挂载和凭据。
2. 对目前仍需两个变量的服务端，在 `immich-server` 使用的配置中设置 `PETALMAP_WEB_KEY`、`GEOCODE_WITH_PETALMAP=true` 和 `PETALMAP_GEOCODE_KEYS`。同一把 Key 可同时填入两项；不同 Key 分别填入。新版可支持单 Key 回退，先核对用户的实际镜像和文档。网页端 Key 会提供给有地图权限的浏览器，按华为支持的方式设置限制。
3. 确认配置实际传给服务端，并按 NAS 的实际部署方式应用变更。若界面只能重新部署整个 Compose 项目，先说明受影响的服务和停机范围；不要删除项目、数据库或数据卷，也不要为了配置 Key 更换镜像。进入 Immich 管理设置开启网页 Petal Maps，验证浏览器真正显示并交互地图；再用非敏感的公开坐标验证一次逆地理编码。分别报告两项结果、使用的配置方式和未完成项。
