> [!IMPORTANT]
> **数据库迁移与服务器启动修复**：`v3.4.2-ohos-v0.0.9` 起，服务端会兼容处理历史定制版遗留的迁移记录，修复部分数据库在切换版本后导致定制版服务器无法启动的问题。切换前请先备份数据库；官方版与定制版之间的切换方法及旧版本专项修复工具见[数据库迁移与版本切换](#数据库迁移与版本切换)。

<p align="center"> 
  <br/>
  <a href="https://opensource.org/license/agpl-v3"><img src="https://img.shields.io/badge/License-AGPL_v3-blue.svg?color=3F51B5&style=for-the-badge&label=License&logoColor=000000&labelColor=ececec" alt="License: AGPLv3"></a>
  <a href="https://discord.immich.app">
    <img src="https://img.shields.io/discord/979116623879368755.svg?label=Discord&logo=Discord&style=for-the-badge&logoColor=000000&labelColor=ececec" alt="Discord"/>
  </a>
  <br/>
  <br/>
</p>

<p align="center">
  <picture>
    <img
      src="design/immich-logo-stacked-light.svg"
      alt="Immich Logo"
      width="300"
    />
  </picture>
</p>
<h3 align="center">High performance self-hosted photo and video management solution</h3>
<br/>
<a href="https://immich.app">
<img src="design/immich-screenshots.png" title="Main Screenshot">
</a>
<br/>

<p align="center">
  <a href="readme_i18n/README_ca_ES.md">Català</a>
  <a href="readme_i18n/README_es_ES.md">Español</a>
  <a href="readme_i18n/README_fr_FR.md">Français</a>
  <a href="readme_i18n/README_it_IT.md">Italiano</a>
  <a href="readme_i18n/README_ja_JP.md">日本語</a>
  <a href="readme_i18n/README_ko_KR.md">한국어</a>
  <a href="readme_i18n/README_de_DE.md">Deutsch</a>
  <a href="readme_i18n/README_nl_NL.md">Nederlands</a>
  <a href="readme_i18n/README_tr_TR.md">Türkçe</a>
  <a href="readme_i18n/README_zh_CN.md">简体中文</a>
  <a href="readme_i18n/README_zh_TW.md">正體中文</a>
  <a href="readme_i18n/README_uk_UA.md">Українська</a>
  <a href="readme_i18n/README_ru_RU.md">Русский</a>
  <a href="readme_i18n/README_bg_BG.md">Български</a>
  <a href="readme_i18n/README_pl_PL.md">Polski</a>
  <a href="readme_i18n/README_pt_BR.md">Português Brasileiro</a>
  <a href="readme_i18n/README_sv_SE.md">Svenska</a>
  <a href="readme_i18n/README_ar_JO.md">العربية</a>
  <a href="readme_i18n/README_vi_VN.md">Tiếng Việt</a>
  <a href="readme_i18n/README_th_TH.md">ภาษาไทย</a>
  <a href="readme_i18n/README_ml_IN.md">മലയാളം</a>
</p>

# HarmonyOS NEXT 鸿蒙端 Immich

本项目在 Immich 的基础上适配 HarmonyOS，并提供包含华为动态照片、HDR 和地图增强的定制服务端。客户端也可以连接版本兼容的官方服务端；定制服务端功能需要使用本项目镜像。

- [AppGallery 安装页面](https://appgallery.huawei.com/app/detail?id=com.dgh18.immich&channelId=SHARE&source=appshare)
- [AppGallery 测试版链接](https://appgallery.huawei.com/apptest/6IZcBZYZcc2)
- [华为 AppGallery Connect](https://developer.huawei.com/consumer/cn/service/josp/agc/index.html)

云图库照片能否备份取决于系统向应用提供的文件和权限；请检查照片是否已在设备上可用。自动备份需要相应相册权限，手动上传可以使用系统媒体选择器。

**2026 年 12 月 2 日：**新增独立的 [Immich 媒体工具](https://github.com/dgh1818/immich-media-tools)。如果希望使用官方 Immich 服务器，可以通过 Web 界面为外部图库中的华为动态照片配对；也可以使用 Petal Maps 预览并更新照片的逆地理编码地点。工具单独部署，不需要安装本项目的定制服务端。

## App 内置动态照片配对

鸿蒙客户端从 `3.4.2+340020021` 起内置配对工具。登录后打开 **设置 → 动态照片配对 → 查找动态照片**。用素材所属账号即可，无需服务器管理员或手机相册权限。扫描和配对会使用系统后台数据传输能力。官方 Immich `v3.4.2` 和基于该版本的定制服务端均可使用。

工具先同步当前账号的服务器素材，只列出尚未配对的候选。它在上传图库或同一外部图库中匹配形如 `IMG_日期_时间[_数字]` 的同名照片和大于 0 秒且不超过 10 秒的视频，外部图库还要求同目录。检查默认勾选的候选后，点 **配对已选择的照片** 并确认，App 会逐对在服务器上建立关联，原始文件保持原样。重新扫描时，已成功配对的照片会被跳过。

鸿蒙 4.2 及更早系统产生的动态照片，可参考上面的独立 Immich 媒体工具。

## 已实现与计划

- [x] 图片和视频 HDR 显示；图片 AI HDR 可将 SDR 照片转换为 HLG，并可在设置中开关。
- [x] 华为动态照片识别、备份和播放；部分服务端解析功能需要本项目镜像。
- [x] 照片同步、后台备份和新时间线的手动选择上传。
- [x] 手机端 Petal Maps 地图、地图详情及热力图。
- [x] 网页端可选 Petal Maps 动态地图，保留照片标记、聚类和地图交互。
- [x] 中文逆地理编码、华为投屏与分享、桌面照片小组件。
- [ ] 鸿蒙系统动态配色适配与验证。
- [ ] 探索多设备协同和一碰传。

## 与官方服务端的区别

以下以本项目 `v3.4.2-ohos-v0.0.10` 对照官方 Immich `v3.4.2` 为基准，列出主要功能与部署差异。两者使用各自的服务端镜像；官方机器学习镜像仍可按相同上游版本使用。

| 功能 | 本项目定制服务端 | 官方服务端 |
| --- | --- | --- |
| 华为动态照片 | 识别部分华为动态照片的合体文件，提取其中的视频；也为支持的分离式照片和视频提供配对与管理后台重新扫描。 | 支持已有内容标识的动态照片，以及客户端上传时显式关联的照片和视频；不提供本项目的华为专用识别和文件名回退。 |
| 动态照片文件存放 | 客户端上传时已关联的视频会移动到照片所在目录；存储模板迁移也会处理配对的视频。 | 保留官方的上传路径与存储模板行为。 |
| HDR 原图 | 可选将支持的华为 CUVA HDR JPEG 转换为 ISO HDR 兼容格式后提供给客户端，开关 `CUVA_TO_ISO_HDR` 默认关闭。 | 不包含本项目的 CUVA 转换。 |
| 网页地图和地点 | 网页可选 Petal Maps 动态地图；逆地理编码可选 Petal Maps 或高德，需要配置相应 Key。 | 使用官方网页地图与服务器内置的逆地理编码实现。 |
| 外部图库校验 | 除官方路径哈希外，可选使用文件内容哈希，并提供切换时的回填处理；默认仍使用路径哈希。 | 外部图库使用路径哈希。 |
| 存储模板 | 新配置默认启用 `{{album}}/{{filename}}`，并提供迁移进度和失败重试等处理。 | 上游默认不启用模板，默认模板为 `{{y}}/{{y}}-{{MM}}-{{dd}}/{{filename}}`。 |
| 版本切换与访问 | 提供历史定制数据库迁移兼容处理及单独诊断工具；可选仅限制外网访问 HTML 页面。 | 不包含这些定制处理；该外网限制也不阻止 API 请求，不能代替反向代理的访问控制。 |

### 外部图库内容哈希与旧版本迁移

早期为了让外部图库中的文件能够按内容去重，定制版曾调整校验值及相关数据库迁移和索引；不少用户在升级或切换服务器版本时遇到过迁移失败。从 `v3.4.2-ohos-v0.0.9` 起，已针对已知的历史迁移记录和索引兼容问题进行了修复，也提供了专项诊断工具。遇到过该问题的用户可以在**备份数据库和媒体文件后**，尝试升级到新版定制服务端；具体步骤见下方[数据库迁移与版本切换](#数据库迁移与版本切换)。

为保持与官方一致，**外部图库内容哈希默认关闭**：导入时使用路径哈希，而不是文件内容的哈希。这样即使外部图库里已有同一张照片，手机备份也可能无法按内容识别它，进而再次上传一份；官方服务端同样采用这种路径哈希行为。有需要的用户可以在定制版设置中开启内容哈希；切换时服务端会执行校验值回填。

我曾向上游提交[华为动态照片配对 PR](https://github.com/immich-app/immich/pull/33785)。维护者[提出](https://github.com/immich-app/immich/pull/33785#issuecomment-7307572480)，根据文件名配对可能带来误匹配，倾向使用媒体自身携带的内容标识，因此没有接受该方案。

我也已向华为提交工单，建议在拍摄时为照片和视频写入相同的稳定配对标识，在导出时保留，并公开可供第三方读取的格式；对于私有 MakerNote，也建议协助 ExifTool 支持解析。是否增加这些能力仍以华为回复为准。

## 服务端配置

如需 AI 协助操作，可使用[浏览器配置 Petal Maps 的 Skill](.agents/skills/immich-ohos-petal-map/SKILL.md)，或在切换官方服务端遇到已知旧迁移问题时使用[数据库迁移修复 Skill](.agents/skills/immich-ohos-migration-repair/SKILL.md)。

使用仓库中的 [Compose 模板](docker/docker-compose.yml)和[环境变量示例](docker/example.env)，并让服务端镜像与官方机器学习镜像的上游版本对应。例如当前模板分别使用 `v3.4.2-ohos-v0.0.10` 和官方 `v3.4.2`；更新时请同时核对两个版本。

在与 Compose 文件配套、提供给 `immich-server` 的 `.env` 中按需设置：

```dotenv
# 当前发布版可以在两个变量中填写同一把已开通两项服务的 API Key
PETALMAP_WEB_KEY=你的Petal_Maps_API_Key

# Petal Maps 逆地理编码
GEOCODE_WITH_PETALMAP=true
PETALMAP_GEOCODE_KEYS=你的Petal_Maps_API_Key

# 或使用高德逆地理编码
GEOCODE_WITH_AMAP=false
AMAP_GEOCODE_KEYS=

# 将支持的华为 CUVA HDR 照片转换为 ISO HDR
CUVA_TO_ISO_HDR=true
```

网页地图还需在管理后台的“地图”设置中开启“网页使用 Petal Maps”，默认关闭。支持密钥回退的新版服务端中，两个密钥都填时各自使用；只填其中一个时，两项服务共用已填的密钥。`v3.4.2-ohos-v0.0.10` 等旧版尚不支持自动回退，需要分别填写两个变量。`PETALMAP_GEOCODE_KEYS` 支持逗号分隔多把密钥，网页地图回退时使用第一把非空密钥。网页地图使用的密钥会提供给有地图读取权限的用户的浏览器，包括从逆地理编码配置回退的密钥；请按华为平台支持的方式限制密钥使用范围。手机端地图同样需要在 AppGallery Connect 中开通地图服务并使用相应签名。

在支持 HDR 的显示器上查看网页 HDR 照片时，可开启系统 HDR 和浏览器硬件加速，并在 Immich 账户的应用设置中选择显示原始照片。开启 `CUVA_TO_ISO_HDR` 后，定制服务端还可为支持的华为旧格式 HDR 照片提供转换后的原图。

## 数据库迁移与版本切换

1. 切换镜像前，先备份数据库和媒体文件，并确认备份可以恢复。
2. 从官方版切换到定制版时，选择上游版本相同或更新的定制版。新定制版会在数据库事务中清理三条已知历史迁移记录，并检查外部图库的唯一索引；如发现冲突，会中止迁移而不是自动删除照片或改写校验和。
3. 从旧定制版切换到官方版时，建议先启动本次修复后的定制版，再切换到相同或更新的官方版本。数据库一旦升级到较新版本，不能依靠删除迁移记录强行降级到旧版。
4. 如果需要从旧定制版直接切回**同版本**官方版，可使用[数据库迁移诊断和专项修复工具](docker/ohos-database-repair.py)：默认只检查；显式修复时会先创建并检查备份，只清理已知的迁移记录，并在目标版本不匹配、索引异常或数据库仍有其他连接时拒绝操作。使用步骤见[修复工具说明](docker/ohos-database-repair.md)。

服务器无法启动也可能由配置、镜像版本、数据库连接或其他原因引起；请结合启动日志判断，不要把未知迁移当成这三条历史记录删除。

## 鸿蒙端示例

<table align="center">
  <tr>
    <td>
      <img src="https://github.com/dgh1818/immich_ohos/blob/v1.137.3-merge/%E5%BE%AE%E4%BF%A1%E5%9B%BE%E7%89%87_20250830024549_88_165.jpg" alt="手机1" width="400">
    </td>
    <td>
      <img src="https://github.com/dgh1818/immich_ohos/blob/v1.137.3-merge/%E5%BE%AE%E4%BF%A1%E5%9B%BE%E7%89%87_20250830025443_89_165.jpg" alt="手机2" width="400">
    </td>
  </tr>
</table>

<p align="center">
  <img src="https://github.com/user-attachments/assets/bcd88029-4e22-4742-95ae-77477a2fc855" alt="平板1" width="800" />
</p>
<p align="center">
  <img src="https://github.com/user-attachments/assets/79e9e708-26d7-49d8-b2fc-e61859f581d3" alt="平板2" width="800" />
</p>
<p align="center">
  <img src="https://github.com/user-attachments/assets/b9087716-ef8e-4f24-b3dc-3728fc6400a6" alt="平板3" width="800" />
</p>
<p align="center">
  <img src="https://github.com/user-attachments/assets/dd8c81d6-e76b-4669-be88-2867eb94966f" alt="平板4" width="800" />
</p>
<p align="center">
  <img src="https://github.com/dgh1818/immich_ohos/blob/v1.137.3-merge/%E5%BE%AE%E4%BF%A1%E5%9B%BE%E7%89%87_20250830031325_93_165.jpg" alt="平板5" width="800" />
</p>

> [!WARNING]
> ⚠️ Always follow [3-2-1](https://www.backblaze.com/blog/the-3-2-1-backup-strategy/) backup plan for your precious photos and videos!

> [!NOTE]
> You can find the main documentation, including installation guides, at https://immich.app/.

## Links

- [Documentation](https://docs.immich.app/)
- [About](https://docs.immich.app/overview/introduction)
- [Installation](https://docs.immich.app/install/requirements)
- [Roadmap](https://immich.app/roadmap)
- [Demo](#demo)
- [Features](#features)
- [Translations](https://docs.immich.app/developer/translations)
- [Contributing](https://docs.immich.app/overview/support-the-project)

## Demo

Access the demo [here](https://demo.immich.app). For the mobile app, you can use `https://demo.immich.app` for the `Server Endpoint URL`.

### Login credentials

| Email           | Password |
| --------------- | -------- |
| demo@immich.app | demo     |

## Features

| Features                                     | Mobile | Web |
| :------------------------------------------- | ------ | --- |
| Upload and view videos and photos            | Yes    | Yes |
| Auto backup when the app is opened           | Yes    | N/A |
| Prevent duplication of assets                | Yes    | Yes |
| Selective album(s) for backup                | Yes    | N/A |
| Download photos and videos to local device   | Yes    | Yes |
| Multi-user support                           | Yes    | Yes |
| Album and Shared albums                      | Yes    | Yes |
| Scrubbable/draggable scrollbar               | Yes    | Yes |
| Support raw formats                          | Yes    | Yes |
| Metadata view (EXIF, map)                    | Yes    | Yes |
| Search by metadata, objects, faces, and CLIP | Yes    | Yes |
| Administrative functions (user management)   | No     | Yes |
| Background backup                            | Yes    | N/A |
| Virtual scroll                               | Yes    | Yes |
| OAuth support                                | Yes    | Yes |
| API Keys                                     | N/A    | Yes |
| LivePhoto/MotionPhoto backup and playback    | Yes    | Yes |
| Support 360 degree image display             | No     | Yes |
| User-defined storage structure               | Yes    | Yes |
| Public Sharing                               | Yes    | Yes |
| Archive and Favorites                        | Yes    | Yes |
| Global Map                                   | Yes    | Yes |
| Partner Sharing                              | Yes    | Yes |
| Facial recognition and clustering            | Yes    | Yes |
| Memories (x years ago)                       | Yes    | Yes |
| Offline support                              | Yes    | No  |
| Read-only gallery                            | Yes    | Yes |
| Stacked Photos                               | Yes    | Yes |
| Tags                                         | No     | Yes |
| Folder View                                  | Yes    | Yes |

## Translations

Read more about translations [here](https://docs.immich.app/developer/translations).

<a href="https://hosted.weblate.org/engage/immich/">
<img src="https://hosted.weblate.org/widget/immich/immich/multi-auto.svg" alt="Translation status" />
</a>

## Repository activity

![Activities](https://repobeats.axiom.co/api/embed/9e86d9dc3ddd137161f2f6d2e758d7863b1789cb.svg "Repobeats analytics image")

## Contributors

<a href="https://github.com/immich-app/immich/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=immich-app/immich" width="100%"/>
</a>
