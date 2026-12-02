---
name: immich-ohos-petal-map
description: Configure Huawei Petal Maps web maps and reverse geocoding for an Immich OHOS server through the Huawei developer console and the user's NAS browser interface.
---

# 用浏览器配置 Petal Maps

全程使用用户的本地浏览器：先查看可用浏览器和已有标签，优先使用已登录的会话；按浏览器工具文档操作，不使用 SSH、终端或绕过页面的接口。先了解用户要配置网页动态地图、逆地理编码或两者，以及 NAS 地址、实际运行的 Immich 项目和允许的服务中断范围。

需要登录华为或 NAS 时，询问用户是使用浏览器已保存的登录信息，还是自行输入；用户选择手动登录或遇到验证码、二次验证时，将浏览器交给用户。不要索要、输出或记录密码、验证码、API Key 和 Client Secret。项目管理和凭证列表可能直接显示密钥：尽量通过页面复制并在浏览器内粘贴，避免将其写入聊天、截图或日志；如无法安全操作，让用户自行粘贴。

## 华为开发者中心

1. 先在开发者中心根据应用名称、包名和所属项目查找可能的 Immich 项目，向用户展示候选名称并确认；找不到或候选都不对时，请用户提供项目名、应用名或包名。不要假设项目名一定是 Immich，也不要替用户随意选择现有项目。登录后可打开[开放能力管理](https://developer.huawei.com/consumer/cn/hdc-console/#/home/101653523124950014)，选择确认的应用，再进入“开放能力申请”。这里实际有“地图服务”和“定位服务”；根据用途检查已开通状态。定位服务用于设备定位，不要把它等同于服务器逆地理编码。
2. 网页动态地图使用 Map Kit JavaScript API；服务器逆地理编码使用位置搜索的 Site Web API。检查当前控制台是否还提供 Site API 或位置搜索的单独开通项，界面变化时参照[地图准备文档](https://developer.huawei.com/consumer/cn/doc/HMSCore-Guides-V5/javascript-api-preparations-0000001078448006-V5/)和[位置服务说明](https://developer.huawei.com/consumer/cn/doc/HMS-Guides/hms-site-siteserviceoverview/)，不要仅凭地图开关推断逆地理编码已开通。项目不存在时按用户授权创建项目和适合网页的应用。
3. 在开发者管理的“凭证 → 项目级凭证 → API Key凭证”选择或创建相应项目的 Key，检查“应用限制”和“API限制”；不要误用 Client Secret 或静态图签名密钥。网页动态地图不需要开启、关闭或重置“静态图的签名秘钥”。如用户希望限制网站来源，先询问其实际访问 Immich 网页的域名和内网地址，再按控制台的“HTTP引荐来源网站”格式配置并验证。一把 Key 可以共用，但服务器逆地理编码请求通常没有网页 Referer，网站来源限制可能影响它；必须实测两项服务，必要时使用两把各自受限的 Key。服务开通、创建凭证、协议或付费流程遵循当前浏览器工具的确认要求。

## NAS 和 Immich

1. 用户登录 NAS 后，先根据项目名、容器名和镜像查找可能的 Immich 部署并请用户确认；不确定时请用户提供项目名。确认它是 Compose 项目还是单独容器，检查实际配置来源和服务状态。绿联 UGOS Pro 通常从浏览器进入“Docker → 项目 → 目标项目 → Compose配置”；群晖 DSM 从“Container Manager → 项目 → 目标项目 → 详情 → YAML Configurations”。页面名称可能随版本变化，以现场为准。单独的 `.env` 需要在 NAS 文件管理器中编辑对应文件；保留其他变量、挂载和凭据。
2. 对目前仍需两个变量的服务端，在 `immich-server` 使用的配置中设置 `PETALMAP_WEB_KEY`、`GEOCODE_WITH_PETALMAP=true` 和 `PETALMAP_GEOCODE_KEYS`。同一把 Key 可同时填入两项；不同 Key 分别填入。新版可支持单 Key 回退，先核对用户的实际镜像和文档。网页端 Key 会提供给有地图权限的浏览器，按华为支持的方式设置限制。
3. 确认配置实际传给服务端，并按 NAS 的实际部署方式应用变更。若界面只能重新部署整个 Compose 项目，先说明受影响的服务和停机范围；不要删除项目、数据库或数据卷，也不要为了配置 Key 更换镜像。进入 Immich 管理设置开启网页 Petal Maps，验证浏览器真正显示并交互地图；再用非敏感的公开坐标验证一次逆地理编码。分别报告两项结果、使用的配置方式和未完成项。
