# AGENTS.md

## Upstream Alignment

- Keep changes as close to upstream as possible.
- Prefer the smallest necessary patch.
- Do not introduce unnecessary abstractions, wrappers, or local deviations from upstream behavior.
- Do not rewrite upstream logic unless required for the task.
- Immich 本体与插件都要逐行压缩相对上游版本的差异，保留上游变量名与写法，能内联的简单处理不要另起函数。OHOS 修复优先放在 ArkTS，只有平台返回值无法完整表达界面状态时才保留必要的 Dart 适配；不得为减少行数删掉已有 HDR、投屏、备份等功能。
- 每次完成上游 merge 后，分别将 Immich 本体对照目标上游 tag、各插件对照其相应的上游版本或提交重新检查 diff；删除合并重复、已失效或已被上游等效实现的改动，逐项确认剩余差异的必要性，尽量减少差异行。必要的 OHOS 特化、用户定制和跨平台功能必须保留并验证，不能为了缩短 diff 而删除。
- 插件选型优先使用功能等效、版本兼容且具备实际 OHOS 支持的社区上游实现；只有确认上游缺少必要功能、修复或平台支持时才使用 fork，并在其上保留最小必要补丁。每次评估记录候选来源、版本、未覆盖的本地功能和验证结果，避免无必要地自行维护整套插件。
- 需要子代理时默认使用 Sol；未经用户另行指定，不调用 Astra。

## NetStack 修复后的 NetworkKit 切换

- 按用户要求逐步切换：HarmonyOS 7.0 及以上使用系统传输能力，旧系统暂时保留 libcurl 兼容分支；不得仅凭 SDK/target API 判断设备实际系统版本。用户反馈 7.0.0.105 已修复 multipart 同时指定 `filePath` 与 `remoteFileName` 时整文件读入内存的问题，但不得据此宣称所有 7.0 固件均已实测。无法可靠识别系统版本或无法满足证书等配置时必须明确处理，不得悄悄丢失安全设置。
- 系统回归必须包含一个大于 2 GiB 的真实视频 multipart 上传,并确认上传进度持续推进、应用及系统网络进程无 OOM/崩溃、服务端可正确解析响应。CI、编译通过、小文件测试或只检查 OpenHarmony 源码均不能替代此真机回归。
- 切换时以以下备份分支作为 NetworkKit 实现参考:
  - `F:\immich_ohos\mobile`: `backup/networkkit-native-bridge-20260825`
  - `F:\package_flutter\ohos_http`: `backup/networkkit-native-bridge-20260825`
  - `F:\package_flutter\background_downloader_ohos`: `backup/networkkit-ohos-http-20260825`
- 不得直接把三个仓库整体重置或长期切回上述旧备份分支。应从届时各仓库的最新交付分支新建切换分支,逐项对照并迁移 NetworkKit 实现,保留备份分支创建后新增的 HDR 功能、上游合并和 bug 修复。
- 最终目标是 `ohos_http` 不再打包 libcurl、后台下载器使用系统传输能力、HDR 安装包不包含 x86 模拟器原生库；过渡期仍须打包旧系统所需的 libcurl，但已识别为 7.0 及以上的设备不得走该旧路径。不得重新引入大于 2 GiB 时改走 `request.uploadFile` 的分流。
- 迁移时必须保留并重新验证自签名 CA、跳过服务端证书校验、P12 客户端证书及密码透传;Worker 必须使用 `ApplicationContext` 对应的应用级 `filesDir`,与 `ssl_client_cert` 及 cache 目录的创建位置一致,不得退回曾经错误的 UIContext/cache 路径解析。
- 过渡期 release HAP 仍需打包旧系统使用的 libcurl；实际解包确认不含 x86 原生库和 `integration_test.har`，并在真机确认 7.0 及以上的传输没有进入 libcurl。只有移除旧系统兼容分支后，才要求解包确认不含 `libcurl.so*`。切换验证还须覆盖登录/同步、后台备份、超大视频上传和自签名服务器；验证未全部完成时不得把 NetworkKit 切换标记为完成。
- FVM `custom_3.47.9` 的 Flutter OHOS 构建工具已在本地提交 `eecbb1662a7` 修复 release 混入 `integration_test`：保留开发依赖，release 时过滤插件注册、工程依赖与 HAR 模块。切换或更新 SDK 后须确认修复仍在；若使用尚未修复的 SDK，发布构建仍需在隔离工作区临时排除该依赖及残留引用，构建后还原。无论使用哪个 SDK，都要检查 HAP 的 `ets/modules.abc` 和 `pkgContextInfo.json` 确实没有 `integration_test`，不能只检查是否有 HAR 文件。

## Flutter OHOS 引擎构建

- 当前项目使用 FVM `custom_3.47.9`，对应 WSL 引擎 `/home/dgh18/engine_3.47.9/engine`。确需重编时使用仓库自带的 `./ohos -t release`；构建 HAP 前比较 WSL、FVM 与项目 `flutter.har` 的 SHA256，不能让 Flutter 自动下载或旧产物覆盖自编译引擎。
- Windows 构建 ARM64 release HAP 时，除了检查 `libapp.so` 的 AArch64 ELF，还要核对 snapshot features 为 `arm64 ohos compressed-pointers`，并比较 HAP 内 `libflutter.so` 与当前 WSL Engine/HAR 的 SHA256。2026-11-04 的 3.44.9 问题中，普通 x64 或 Linux no-compressed-pointers 的 gen_snapshot 均不能用于 OHOS；2026-11-23 的 3.47.9 Windows 工具已生成匹配的 OHOS snapshot，只有验证不匹配时才排查或改用同版本 WSL 工具，不得随意重编或替换引擎。
- 不得仅凭文件名或工具自身是 x64，就把 Windows host_release/gen_snapshot.exe 复制到 FVM 的 OHOS 目录作为手机 AOT 工具。必须用当前 app.dill 生成产物并核对 AArch64 ELF、`arm64 ohos compressed-pointers`、工具与 Engine 的构建版本；安装前还要核对最终 HAP 内 libflutter.so 的 SHA256 与本次验证通过的 WSL Engine/HAR 一致。

## OHOS 应用版本号与装机

- OHOS 安装版本的唯一源头是 `mobile/pubspec.yaml` 的 `version: x.y.z+<versionCode>`;只修改这里,再由 `fvm flutter build hap` 自动同步到 `mobile/ohos/AppScope/app.json5` 和最终 HAP 的 `pack.info`,不要把 AppScope 单独作为长期版本源修改。
- upstream `v3.3.5` 对应 `3.3.5+330050000`，`v3.4.2` 对应 `3.4.2+340020000`；升级 Immich 版本时，`versionName` 与对应 build number 必须一起按发布版本调整，不得沿用旧版本号。后续同一版本发布递增时仍需高于已安装设备的 build number。
- 通过 HDC 自测安装必须使用与当前应用签名密钥匹配且未过期的 `debug`/测试 profile;正式发布 profile 可能以 `9568322: signature verification failed due to not trusted app source` 拒绝侧载。发布签名仅用于正式分发,不得据此卸载已有应用。
- 当前签名文件位置(`mobile/ohos/build-profile.json5`,只记录路径,禁止记录密码):当前 `products.default.signingConfig=debug`。
  - Debug 构建签名配置引用 `certpath=C:\Users\dugua\.ohos\config\debug_ohos_wmkEtdMqYjVAd1O9t2zQX3Ye2arAEivZBm2UFrmlREk=.cer`、最新 `profile=C:\Users\dugua\.ohos\config\immich_debug_20261102Debug.p7b`、`storeFile=C:\Users\dugua\.ohos\config\debug_ohos_wmkEtdMqYjVAd1O9t2zQX3Ye2arAEivZBm2UFrmlREk=.p12`。
  - AGC 中为该应用登记的 Debug 证书文件位于 `C:\Users\dugua\Downloads\auto_debug_80086000132630559.cer.cer`(公有证书文件,不是密钥库)。
  - 发布签名材料(`signingConfigs.name=default`)为 `certpath=F:\immich_sign\immich_release.cer`、`profile=F:\immich_sign\immich_testRelease.p7b`、`storeFile=F:\immich_sign\immich_ohos.p12`。
  - `fvm flutter build hap --release` 表示 release 构建模式,不代表使用 release 签名;每次构建/安装前都要检查所选签名配置及最终包的签名类型。
- 装机前必须检查最终 HAP 内 `pack.info` 的 `version.code` 与目标设备已安装包的 `versionCode`;必须单调递增,否则 HarmonyOS 会报 `install version downgrade`。需要保留应用数据时不得先卸载,应提高 `mobile/pubspec.yaml` 的 build number 后重新构建并使用 `hdc -t <serial> install -r`。
- `versionName` 可保持上游版本号,但 OHOS build number 必须高于目标设备已有版本;改版本号后必须重新构建 HAP,不能把旧 HAP 当作新版本安装。

## AppGallery 测试版发布与更新日志

- 审核备注默认原样保留。修改更新日志、替换附件或重命名录屏均不修改备注，用户明确指定时仅改指定部分。

- 每次准备测试版或正式版时，同时更新应用内 “What's New” 的内容：启动后弹窗和设置页的 “What's New” 都使用 `mobile/lib/domain/models/feature_message.model.dart` 中的 `visibleFeatureMessageHighlights`。对照本次实际发布变更更新 OHOS 与上游版本说明及对应翻译（包括 `i18n/en.json`、`i18n/zh_Hans.json`），避免沿用旧版本内容；修改翻译源后按项目流程运行 `mise //mobile:translation` 重新生成翻译，不手改生成文件。发布新一批内容时检查并更新 `featureMessageRelease`，结合 `FeatureMessageService` 的 `seenRelease` 判断确认应展示的弹窗；同一上游版本的不同 build number 也要核对是否需要更新内容和弹窗。发布前分别核对弹窗及设置页的版本、内容和语言，并记录实际验证结果。
- AppGallery 要求上传的 `.app` 外层也有有效的发布签名；仅对其中的 HAP 签名，再用 `app_packing_tool.jar --mode app` 手工封装，并不会自动签名 APP，上传会报解析失败 `991`。2026-11-29 旧包两次及本次 340020015 一次因此失败，改用 DevEco/Hvigor 的 `SignApp` 打包签名步骤生成 `ohos-default-signed.app` 后，之前的 340020013 版本通过了解析。HAP 编译仍只用 `fvm flutter build hap --release`；打包前确认隔离发布目录的 `products.default.signingConfig` 指向发布配置 `default`，打包后用 `hap-sign-tool.jar verify-app` 单独验证 APP 外层签名和发布证书链，并核对 `pack.info` 版本与包内实际代码。DevEco 生成的签名 APP 内 HAP 可能没有独立签名，不能将外层签名验证当作内层 HAP 签名验证；应用市场会在分发时重新签名。不要将 `build-profile.json5` 中加密过的密码直接当作明文传给签名工具，也不要输出密码。
- 编写新测试版的“测试说明”时,如果用户提供上次版本的更新日志作为参考,必须把它当作已发布版本的基线,不能原样保留旧条目后再追加新条目。只写本次版本相对上次发布新增或修复的内容;提交前逐条确认每条都属于本次版本,并检查版本范围和条目没有沿用旧版文案。
- 最终点击“提交审核”前,重新核对测试说明全文、HAP 版本号/版本码、测试组、市场范围、加密选项和自测附件。AppGallery 受理后可能立即进入预审,测试说明会变为只读且页面没有撤回入口;预审通过还会自动提交应用市场审核。因此不能把提交后的预审阶段当作可编辑草稿。
- “准备提交”状态可能同时显示正在预审;以页面提示和字段是否只读判断实际阶段,不要只凭列表状态文字推断尚未提交。出现预审提示后先核实状态,不要重复提交。
- 新建正式版草稿时，自测文件可能自动继承上个正式版的附件；用户指定新视频后，只保留本次指定的视频，检查并移除草稿内继承的旧视频，再保存并复核。除非用户另有要求，邀请测试版不上传自测视频。
- 测试版和正式版均不要勾选“上架自检”;正式版按要求上传的自测视频是另一项,不要与“上架自检”混淆。

## Merging Upstream Tags (OHOS)

- 上游 merge 可能**在无任何冲突标记的情况下**覆盖掉 OHOS 本地修复(上游代码"看起来正常"就被接受)。merge 是否干净不代表安全,以下文件每次 merge 后必须人工 diff,禁止只看冲突标记。
- 教训案例:2026-06-21 `9930b0de8` merge v3.0.0-rc.0 时,上游 #27666 把 `_performPause()` 改成无条件 `stopForegroundBackup()`,静默冲掉 2026-02-08 `e92357e0f` 的修复,导致退后台备份即死,后续所有构建带病。

### 每次 merge 必查三端原生行为

- 对照上次与本次上游 tag，逐项检查本体和每个实际解析的插件，即使版本号没变也要查。沿 Dart 调用、Pigeon / MethodChannel、前后台注册器追到 Android/Kotlin、iOS/Swift 与 OHOS/ArkTS 或原生实现，核对参数类型和默认值、返回值、错误码、异步回调次数、取消、重试、资源释放和生命周期。检查上游已删除的入口是否仍有调用。
- 每项记录源码依据、平台差异、修复和回归结果。平台专用行为说明适用范围，未覆盖能力和未做的真机验证单列。v4.0.0 起特别核对登出清空全部 Cookie、跨引擎旧缓存、失败响应缓存、大图解码和取消、系统遮挡区域与网页登录回跳。

### P0 命门文件(每次 merge 必查)

- 备份统计必须分别执行默认和 OHOS 的完整 `BackupRepository.getAllCounts` 查询。上游新增过滤条件时核对各分支的 JOIN、别名作用域及参数，特别是 OHOS 的 NOT EXISTS。用已选非空相册核对总计、已备份、剩余和上传候选，覆盖动态照片历史校验值、跨用户隔离和不支持的文件。检查 `processDelta` 新增的行为是否也适用于鸿蒙全量扫描，验证改名后重新判断文件格式。真机至少核对一组已知非零计数和前台备份启动，不能仅凭页面能打开判定通过。

自 v4.0.0 起，分别核对合并提交和带本地改动的工作区，标出只存在于工作区的保护逻辑。同步、配置和登出额外检查以下三项。

- `mobile/lib/domain/services/sync_stream.service.dart` 和 `mobile/lib/infrastructure/repositories/sync_api.repository.dart` 按服务器能力选择相册 V2/V3 和 pending reset。逐个处理并确认重置事件，重试时重置完成标志，只有未取消且成功处理 `syncCompleteV1` 才算同步成功。跑 `sync_stream_service_test.dart` 和 `sync_api_repository_test.dart`，覆盖断流和完成两种结果。
- 重新生成 OpenAPI 后，用官方服务器缺少 OHOS 扩展字段的响应验证 `mobile/lib/utils/openapi_patching.dart` 对 `webUsePetalMap` 和 `useContentHash` 的默认值，保留自建服务器显式配置。跑 `openapi_patching_test.dart`。
- 上游删除上传设备字段后，OHOS 动态照片 XMP 仍依赖稳定的 `StoreKey.deviceId`，检查首次登录和重试时的配对标识。核对登出 `networkApi.clearCookies()` 从 Pigeon 到 `NetworkApiImpl.ets` 的实际接线，确认切换账户后没有旧认证 Cookie。

| 文件 | 检查点 |
|---|---|
| `mobile/lib/providers/app_life_cycle.provider.dart` | `_performPause()` 里 OHOS 必须跳过 `stopForegroundBackup()`(`if (!CurrentPlatform.isOhos)` 保护是否还在);`_shouldContinueOperation()` 对 OHOS 放行 paused/hidden |
| `server/src/services/metadata.service.ts` / `server/src/utils/ohos-live-photo.ts` | OHOS 动态照片识别和提取在工具模块中，配对 `linkOhosLivePhotos` 与 rescan 子系统仍在 metadata service；`handleMetadataExtraction` 里 `checkOhosLivePhoto` 调用与 `hasOhosLivePhoto === 2 → linkOhosLivePhotos` 接线必须保留。LIVE_ 提取公式必须是 `video=[size-liveSize-40, size-extraDataSize)`(2026-10-11 修复,旧公式 end=size-40 会把 40 字节 trailer 读进视频),cinemagraph 长度按 4 字节大端读;`asset.repository.ts` 的 `findOhosLivePhotoMatch` 与 `asset-job.repository.ts` 的 rescan 查询是否保留。上游分支 `ohos-moving-photo`(已推 dgh1818/immich_ohos)是最小移植版,merge 时以本分支为准 |
| `server/src/utils/video-format-tags.ts` | metadata service 通过 `applyVideoFormatTags` 补充 ffprobe 的 QuickTime / Android 日期、坐标、设备及其他字段；合并时保留调用及对应测试。 |
| `server/src/services/external-library-checksum.service.ts` / `server/src/utils/external-library-checksum.ts` | 外部图库内容/路径哈希回填任务及共享辅助函数已独立；`server/src/services/index.ts` 必须注册该服务，两个回填任务各有且仅有一个处理器。保留开关切换、启动恢复、去重、失败重试和批次断点，以及图库导入对文件变化的检测。 |
| `server/src/cores/storage.core.ts` / `server/src/services/storage-template.service.ts` | 存储模板迁移恢复时，如果旧路径已不存在而目标仍在，使用资产记录的大小校验目标，启用哈希时仍要验证哈希；不能先读取已不存在的旧文件。权限或 I/O 错误不能视为文件不存在；复用上次目标时要避免误加 `+1`，并在旧文件重新出现或迁移记录发生变化时停止，不能覆盖目标。模板路径解析失败必须记录失败，不能误报成功并清除失败记录。 |
| `server/src/repositories/map.repository.ts` / `server/src/utils/reverse-geocode.ts` | 保留高德和 Petal Maps 逆地理编码分流与对应实现；两者同时开启时高德优先，Petal 逆地理密钥支持回退网页地图密钥。保持直辖市取区、空城市回退和服务错误返回语义。 |
| `mobile/lib/providers/backup/backup.provider.dart` | (原名 drift_backup.provider.dart,v3.3.1 线已改名)`_startOhosBackgroundTransfer/_stopOhosBackgroundTransfer/_updateOhosBackgroundTransferProgress` 三方法及调用点是否保留;`_stopOhos...` 的 `checkActiveTasks` 保护与 `isHashing` 让位是否被上游覆盖 |
| `mobile/lib/domain/services/hash.service.dart` | `_startedBackgroundTransfer` 保活启停逻辑(hash 期间长时任务续命)是否保留 |
| `mobile/lib/domain/services/background_worker.service.dart` | OHOS 分流必须仍是 `startBackupWithURLSession`(iOS 式 enqueue + 回调),不得被改成安卓式 `uploadCandidates` |
| `mobile/ohos/entry/src/main/ets/WorkSchedulerExtension/BackgroundWorker.ets` | `onWorkStart()` 必须在插件注册和 `executeDartEntrypoint()` 前调用 `engine.init(ctx, null, false)`;仅调用 `FlutterLoader.ensureInitializationComplete()` 不会 attach 当前 Engine 或建立插件注册表。启动异常与 Dart `onInitialized` 握手超时必须完成任务并销毁 Engine;每次 enqueue 必须携带唯一 `parameters` run token,`onWorkStop()` 按回传 token 匹配当前 run,旧回调不得取消新 run。DevEco 文档限制 WorkSchedulerExtensionAbility 引用 `backgroundTaskManager`,且单次回调最长 2 分钟;从该 extension 启动的 Engine 不得假定 `MessagesImplBase.startBackgroundTransfer()` 能申请长时任务,必须按 UIAbility 长时任务上下文重新确认调用边界并做真机验证 |
| `mobile/ohos/entry/src/main/module.json5` | EntryAbility 的 `backgroundModes: ["dataTransfer"]` 是否保留 |
| `mobile/ohos/.../plugins/sync/MessagesImplBase.ets` | `startBackgroundTransfer/updateBackgroundTransferProgress/stopBackgroundTransfer` 三件套 + wantAgent 回跳 + `lastLiveNotificationUpdatedAt` 节流是否保留 |
| `mobile/ohos/.../entryability/EntryAbility.ets` | 插件注册(`NativeSyncApiOhos.setup(...)` 等)是否齐全 |

### P1(merge 后抽查)

- 自 v3.4.3 起核对 `server/src/repositories/metadata.repository.ts` 的 ExifTool 参数。默认读取与视频 `-ee` 覆盖参数都必须保留 `IgnoreGroups=JSON`。保留本地 `skipEmbedded` 和侧车 `strict` 行为，合并前也要检查工作区中尚未提交的同名文件。
- 切换 NetworkKit 分支时核对 `OhosHttpPlugin.ets` 的 WebSocket 临时凭据清理、断开引擎释放及旧系统 FFI 初始化。前后台均按设备实际 `distributionOSApiVersion >= 260000` 分流，后台还需核对 XMP 文件名、host-only Cookie、Wi-Fi 断开及取消。测试时检查实际解析的插件目录及 HAR、HAP 内的分流代码，避免仅检查源码。

- Flutter beta 时间线预加载：`mobile/lib/presentation/widgets/timeline/timeline.widget.dart` 的 `scrollCacheExtent` 必须保留 `maxHeight * 6`，手机和平板共用；上游 API 变化时保留等效的视口两侧各六屏缓存。`827b83cbe2` 曾专门恢复此值，合入上游 v3.2.1 的 `acb8809b19` 将其覆盖为 `maxHeight * 2`，此后合并时要对照检查，不能只保留上游默认值。

- OHOS 实况照片保存的视频容器:`mobile/lib/repositories/download.repository.dart` 在鸿蒙端把实况视频统一下载为 `.mp4`(`42bccaaf56`),`mobile/lib/services/download.service.dart` 的 `_saveLivePhotos` 必须保持上游形状(上游 v3.4.2 该函数本就没有任何转换逻辑),**不得**按文件后缀决定转码。教训:2026-06-29 `28b564ef80` 加 `AVTranscoder` 时下载名还是上游的 `.MOV`,10-11 改成 `.mp4` 后转码分支因只认 `.mov` 被静默绕过,`v3.3.1-ohos-v0.0.1`~`v3.4.2-ohos-v0.0.10` 实际都是"只改名"。2026-12-11 定案只改名即可,依据(GitCode master):图库 `CheckMovingPhotoVideo`/`CheckMovingPhotoVideoExtension` 只把路径后缀映射成 MIME(必须是 `video/mp4`,`.mov`/`.qt` 被拒)并用 AVMetadataHelper 校验时长 `0<d≤10s`,不看容器内容;`multimedia_av_codec` 的 `type_finder.cpp` 读前 16 KiB 内容嗅探解复用器(传给 ffmpeg 的 `AVProbeData` filename 为空串),QuickTime 与 ISO 同属 `avdemux_mov,mp4,m4a,3gp,3g2,mj2` 一个插件。`plugins/VideoTranscoder` 的注册(`EntryAbility.ets`)和 `AVTranscoder` 回退(有损,HDR→SDR)均已注释;零重编码 remux(`MovRemux.ets`)留在树内未启用,启用前必须真机验证图库保存与长按播放(含 HDR),失败兜底是原样交付而非转码。离线回归 `node --test mobile/ohos/entry/src/test/node/mov_remux.test.mjs`(需 ffmpeg;`MOV_REMUX_SAMPLE` 可指向真实录像,输出只写临时目录)。merge 后核对:鸿蒙下载名仍为 `.mp4`、`_saveLivePhotos` 没有按后缀的转换分支、插件注册仍是注释状态。
- 查 OpenHarmony/鸿蒙系统源码以 GitCode 为准(`https://gitcode.com/openharmony/<repo>`,浅克隆后本地 grep;GitCode REST API 没有代码搜索):GitHub 镜像明显滞后(2026-12-11 核对 `multimedia_media_library`:GitHub master 停在 10-07 的 `ad09a5f8`,GitCode master 是当天 `7cf1ff9d`),Gitee 已弃用。媒体引擎与解复用器选择在 `multimedia_av_codec/services/media_engine/`(GitCode 上没有 `multimedia_media_engine`、`third_party_histreamer`),播放器服务在 `multimedia_player_framework`。文档支持表里没列的格式不等于不支持,结论必须有源码或真机依据。

- `mobile/lib/domain/services/device_permission.service.dart`:`_gallery()` 里 OHOS 必须保留独立早退分支 `if (CurrentPlatform.isOhos) return handler(.photos);`(与 iOS 分支平行,2026-09-18 修复)。上游 #30477(随 `acb8809b19` merge v3.2.1 进来)把守卫从旧的 `Platform.isAndroid` 反转成"非 iOS 全走 Android 路径",OHOS 上 `getAndroidSdkVersion()` 会硬调 `androidInfo`,而 OHOS fork 的 device_info_plus 返回 OHOS 形状数据,`AndroidBuildVersion._fromMap` 必抛 `type 'Null' is not a subtype of type 'String'`;登录成功后 `requestGalleryPermission()` 在 `TabShellRoute` 跳转前抛异常,表现为"退出登录后无法登录"。同文件守卫若再被上游改写,对照重构前 `gallery_permission.provider.dart` 的 OHOS 行为(非 Android → 直接 `Permission.photos`)
- `mobile/ohos/.../plugins/connectivity/ConnectivityApiImpl.ets`:`isUnmetered` 必须包含 `bearerTypes.includes(BEARER_WIFI)` 判定。OHOS 系统只给 VPN/穿戴分布式网络报 `NET_CAPABILITY_NOT_METERED`,WiFi 默认网络不报(caps 实测 `[12,15,16]`);只信 caps 会导致 WiFi 下永远被判计费 → 不开"蜂窝备份"就不上传
- 地点页地图默认位置:`mobile/lib/presentation/pages/place.page.dart` 的地图预览和点击后的 `MapRoute.initialLocation` 都必须在无当前位置时使用上海 `LatLng(31.171944, 121.549722)`;不能只改预览、全屏地图却回到 `(0, 0)` 世界视图。显式传入照片或当前位置时保留原坐标。
- OHOS 原生认证 Cookie:`mobile/ohos/entry/src/main/ets/plugins/core/URLSessionManager.ets` 不得按 Cookie jar 遍历顺序选择多 endpoint 中的 token 并广播;仅当响应更新认证 Cookie 时,以该响应的 request host 为来源同步,`setRequestHeaders` 收到的 Flutter token 是权威值,无 token 时不得保留/传播旧认证 Cookie;登出 `AuthService.clearLocalData()` 必须清空 OHOS 原生 Cookie。合并时逐项核对这些语义。上游同类问题见 immich-app/immich#30857(iOS),勿把其未修复的同步策略带入 OHOS。
- OHOS 新 Cookie 的 host-only 与默认路径必须分别保留，不能把仅限来源主机的 Cookie 发给子域；应用与 `ohos_http` 插件的读写逻辑都要对齐。历史记录没有 host-only 标志时继续兼容原有行为，多服务器认证同步不得丢失源 Cookie 的域和路径。
- `F:\package_flutter\ohos_http` 的 WebSocket 证书、认证和连接行为应对照 Android 的 OkHttp 与 iOS 的 URLSession；不要单独给 OHOS 增加其他两端没有的地址或证书限制。保留 P12、自签 CA、Cookie、失败回调和超时/关闭清理，升级插件后确认 HAR/HAP 实际包含修改，并覆盖首次登录与同步。

- `mobile/pubspec.yaml` 的 `photo_manager` 必须使用 fork(`dgh1818/flutter_photo_manager`),锁定的实际提交须含 `68089cb`(OHOS `deleteAssets` 单次上限 300 的分片修复,在 `PhotoAssetHandler.ets` 的 deleteWithIds/moveToTrash)或之后的修复,不得换回 pub.dev 版;按用户要求不必在 pubspec 显式添加 ref,以 lock 文件记录实际解析的提交。immich 侧 `asset_media.repository.dart` 的 `deleteAll()` 保持上游原样(分片在插件 native 层)。动态照片备份链依赖 fork 的两处 OHOS 特化:`entity.isLivePhoto` 非 iOS 走 `subtype == 3`(=媒体库 `PhotoSubtype.MOVING_PHOTO`,旧固件该枚举值若不同则动态照片静默降级为纯照片) + `getFullSizeFileWithId` 里 `photoSubtype==3 && subtype==3` 时走官方 `MovingPhoto.requestContent(VIDEO_RESOURCE)` 提取伴随 mp4;升级 photo_manager 时必须逐行核对这两处还在
- `mobile/lib/repositories/upload.repository.dart`:`Platform.isOhos` 的 `OhosMultipartRequest`(filePath 直传)分支是否保留
- OHOS 动态照片配对 XMP：检查 `mobile/lib/services/ohos_live_photo_sidecar.service.dart` 及其在 `upload.repository.dart`、`foreground_upload.service.dart`、`background_upload.service.dart`、`share_intent_upload.provider.dart` 的接线；同一张动态照片的视频和照片须上传包含相同 `ContentIdentifier` 的 `sidecarData`，保留原始媒体和原有校验值，后台重试期间保留侧车并在终态清理。上游 v3.4.2 的文件过滤会用 `body.filename` 检查 XMP 扩展名，故携带侧车的上传不得先提交该字段；核对 `background_downloader_ohos` 的 `UploadTaskWorker.ets` 在此情况下使用 `displayName` 作为媒体 multipart 文件名，不能影响旧任务。合并后实测前后台上传、取消重试、重启恢复及官方服务器重新导入；当前实现尚待真机回归。
- `mobile/pubspec.yaml` + `mobile/ohos/oh-package.json5`:`background_downloader` 等 OHOS override(`../../package_flutter/...` 与 `file:./har/*.har`)是否被升级冲掉
- 投屏 / AVSession 链路:`mobile/pubspec.yaml` 的 `huawei_cast` override 必须指向 `../../package_flutter/huawei_cast`;`mobile/ohos/oh-package.json5` 必须把 `huawei_cast` override 到 `file:./har/huawei_cast.har`,`mobile/ohos/entry/oh-package.json5` 必须依赖 `file:../har/huawei_cast.har`;`mobile/ohos/entry/src/main/ets/plugins/GeneratedPluginRegistrant.ets` 必须从 `huawei_cast` 导入并注册 `HuaweiCastPlugin`。真实调用链应保持 `CastDialog → CastNotifier.connect → GCastService.connect → GCastRepository.connect → HuaweiCast.startCast`，native 插件收到远端设备连接后由 `AVCastController` 准备并启动媒体。系统播控的 `remoteControlStream` 回调必须经 `CastNotifier.play/pause/seekTo`，让活动投屏时的命令到达 `GCastService → GCastRepository → huawei_cast`；直接调用本机 `VideoPlayerNotifier` 会绕过远端控制。`mobile/ohos/entry/src/main/ets/plugins/Cast/HuaweiCastPlugin.ets` 历史副本已移除；必须核对实际依赖与 HAR，不能只看这个重复文件或只看 import。
- 视频定位链路:核对实际 override 的 `native_video_player_ohos/ohos/src/main/ets/me/albemala/native_video_player/NativeVideoPlayerViewController.ets` 和 `mobile/lib/providers/asset_viewer/video_player_provider.dart`。2026-11-04 源码回归确认:网络源不能套用本地文件的 `SEEK_CONTINUOUS`;普通 seek 超时不代表原生操作已取消，不得清掉在途标记与最后排队目标后又发竞争 seek;向后定位完成后不能用 `time <= target + 100ms` 永久过滤正常递增的 `timeUpdate`。OHOS Dart 等待定位期间须阻止旧位置覆盖，成功后须补同步实际落点。真机必须录制同一视频的前跳、后跳和连续定位，核对画面与进度持续推进;`seekDone`、AVSession 的预测进度或停止 spinner 均不能证明取数和播放已恢复。另有已抓到的原生 Range 请求约 10 秒超时问题，不能仅凭这些状态修复宣称网络卡顿已解决。
- `.github/workflows/docker.yml` + `.gitmodules` + `dgh1818/devtools`(服务端 Docker 构建,2026-09-18 恢复:`77c9deff83`+`105d46b027`)。merge 后必查:①两处 `uses:` 必须指向 `dgh1818/devtools/.github/workflows/multi-runner-build.yml@<与上游同步过的 SHA>`——上游 v4.0.0 起 `tags` 输入 required 且已删除 `dockerhub-push`,server 必须传 `tags: *tag-rules`;若 merge 后残留旧接口参数(传 `dockerhub-push` 给新接口或给旧接口传 `tags`),release 必 `startup_failure` 且 job 不创建(v3.2.1 merge 实际发生,后被误禁用掩盖)。②`DOCKERHUB_NAMESPACE: docker.io/dgh18`(上游硬编码 `altran1502`,勿带回)。③ML 三件套(retag_ml/machine-learning/success-check-ml)`if: ${{ false }}`。④mirror job `needs: [pre-job, server]` 且 matrix 只留 `image: [immich-server]`(ML 被 skip 会连带 skip mirror,ML 镜像不存在也不能进 matrix)。⑤`mobile/flutter_photo_manager`、`mobile/photo_manager_image_provider`、`mobile/third_party/jni` 是 gitlink 登记,**新增 gitlink 必须同步补 `.gitmodules` 条目**,否则 CI checkout v7 直接 `fatal: No url found for submodule path` 双平台构建全灭。devtools 本地 clone 在 `F:\devtools_dgh1818`,与 immich-app/devtools main 保持零差异(同步:`git merge upstream/main`,multi-runner-build.yml 冲突一律取上游);Docker Hub 推送由 mirror job 完成(用 `DOCKERHUB_USERNAME/TOKEN` secrets,已配);`PUSH_O_MATIC_*` 无需配置,create-workflow-token 对空 inputs 有 fallback
- `docs-build.yml`/`docs-deploy.yml`/`sdk.yml`/`fdroid.yml`(fork 无法运行的上游基础设施:文档站/npm/F-Droid,缺 secrets):2026-09-18 起从注释禁用改为**直接删除**(`3a3a2b07ae`)。注释法挡不住 push 触发——文件存在(哪怕整文件注释)GitHub 仍会用推送中的旧版执行并失败,每次 push 分支/tag 都产生一批红叉(实测)。**merge 上游后这 4 个文件会重新出现,必须重新 `git rm`**,不要再退回注释法;上游内容需要时去 immich-app/immich 查阅
- server/ 端 merge 必查(2026-09-19 v3.2.1 核查,修复 `2208c90757`):①上游 v3.2.1 起 `server/src/config.ts` 被重构并入 `server/src/dtos/config.dto.ts`(schema+defaults 同文件),fork 对旧 config.ts 的 defaults 定制必须迁到新位置——本次丢了 storageTemplate 默认值(c26d2299ee: `enabled: true` + `'{{album}}/{{filename}}`');`library.useContentHash` 属于已正确迁移的范例。②fork 的 spec 测试块易被上游 spec 重写无声覆盖,`library.service.spec.ts` 的外部库 content-hash/backfill 全套测试(~490 行)曾整块丢失而实现仍在——merge 后对 fork 改过的 `*.spec.ts` 逐个 `git diff <上游tag> HEAD -- <file>` 确认 fork hunk 还在。③Windows 本机跑 server 测试(vitest,`npx vitest --config test/vitest.config.mjs`)有固有环境噪声(上游用正斜杠字面量断言路径),storage-template/ library 的 validate 类失败与纯上游在本机的失败同族,判别回归时用纯上游 tag 的对应文件对照跑;依赖装法=仓库根 `pnpm install --frozen-lockfile`(monorepo)。④**Windows 禁忌**:git worktree 指向主仓库 node_modules 的 junction 上执行 `git worktree remove --force` 会穿透 junction 删除主仓库依赖(实测全毁,需删根 node_modules 后 `pnpm install` 全量重建)

- server schema migrations: 每次 merge 后运行 `server` 的 `sql-tools migrations verify-order`,确认所有迁移都登记在 `ORDER` 且顺序正确。旧 OHOS 版额外写入的 `1781748259837-AllowDuplicateExternalLibraryChecksums`、`1781960000000-RestoreExternalLibraryChecksumUniqueness` 和 `1782500000000-RestoreExternalLibraryPathChecksums` 不能作为新迁移重新加入：启动迁移在事务中兼容清理这三条旧记录，并验证或恢复外部图库唯一索引，以便迁移后的数据库可切回同版本上游。第三条曾出现在 `v3.0.0-ohos-rc3-v0.0.17`，迁移时必须保留它此前写入的 checksum。路径 SHA-1 必须与 `sha1('path:' + originalPath)` 一致且不能依赖额外安装 pgcrypto；合并时分别验证内容哈希开关、新上游数据库和旧 OHOS 数据库快照，保留 checksum 并验证上游回切。含冲突数据的旧非唯一索引不得静默删除或重写资产；升级失败必须回滚。
- 网页 Petal Maps：用户要求接入华为 JavaScript 动态地图，开关默认关闭；不得误用静态地图或 Tile API 替代动态 SDK。接入及以后合并时保留照片缩略图、聚类、视区筛选、详情地图与选点等原有交互，并核对坐标和缩放同步、分享链接回退及凭据安全。SDK 脚本能下载不等于地图鉴权或显示成功，必须实测动态鉴权及实际地图。
- 本地 `nest build` 不会自动清理 `server/dist`；已删除的旧迁移 JS 可能仍在生成目录中，导致本地运行误加载。验证和打包时要确认实际运行的迁移目录与源码一致，使用干净的构建输出，不能只看 `ORDER`。
- 外部图库内容哈希开启时，同一路径可能同时以内容 SHA-1 和路径 SHA-1 入库，不能只靠 checksum 唯一索引防重。`AssetRepository.createAll` 必须在同一图库的导入事务内串行化并按原始路径检查已有资产；合并后验证重复通知和并发扫描不会重复创建，同时保留不同路径同内容的路径哈希回退。不要自动删除历史重复资产。

- OHOS 网络视频取数：API 26 的 `MediaSourceLoader` 只能由已确认返回单文件的 `/assets/{id}/original`、`/assets/{id}/video/playback` 调用方显式启用，不能套用到任意 HLS/DASH 或外部 URL。controller 必须强引用 `media.MediaSource` 到对应 reset/release 完成；只保留 loader 会让 MediaSource 被回收，清掉 read 回调后永久转圈。正长度 read 收齐时原生 `respondData` 已完成请求，恰好读到文件 EOF 也不得再重复 `finishLoading`，否则会误结束下一次 read。2026-11-05 真机已验证这些边界及大于 4 GiB 的 Range；固定约 10 秒的原生 HTTP 停顿与此诊断加载器的生命周期问题须分别判断。
- 不得仅按原生缓冲公式降低 `preferredBufferDuration` 就宣称起播更快。2026-11-05 MatePad 同一 4K 视频实测从 20 改为合法值 4 后，两次停在 prepared，缓存满后无后续 read、无音频起播；只恢复 20 即恢复播放。调参必须验证首次起播、连续 seek 后的音画与持续读取，不能把 `prepare`、`play()` 返回或视频首帧回调当成真正起播。
- OHOS 网络视频虚拟 FastStart:`F:\package_flutter\native_video_player_ohos` 的 `HttpMediaSourceLoader.ets` + 新增 `MoovRelocation.ets`(2026-12-11 实现;真机只验了起播,见本条末尾)。首次请求兼作探查:按顶层盒子判断,`moov` 排在 `mdat` 之后的 MP4/QuickTime 文件被展示成 `moov` 紧跟 `ftyp`、所有 `stco/co64` 偏移加上 moov 大小、原位置变成同尺寸 `free`,服务器上的字节不动。用户要求“faststart 主要一定要对 mp4 生效”,必须 MP4 与 MOV 通吃,不能做成只认 MOV 或只认品牌。以下情况一律原样透传:已是 moov 在前、分片(`moof`)、非 ISO-BMFF、首读不在偏移 0、moov 超过一个窗口(8 MiB)、要跨的顶层盒子超过 4 个、没有 `stco/co64`、任何解析异常。合并或升级该插件后逐项核对:①找 moov 的请求必须是可选的(`requestRange(..., fatal=false)`),失败只退回原样服务,不得结束 read;②生成的字节必须按区段末尾截断后再推送,定长推送会冲过文件末尾(仿真测试抓到过);③上一条的全部约束不变,每次请求仍不超过 `RANGE_BYTES`。回归在插件仓库内跑 `node --test ohos/src/test/node/http_media_source_loader.test.mjs`(本地 Range 服务 + 桩,真实 loader 代码直接运行;需 ffmpeg,`FASTSTART_SAMPLE=<录像>` 追加真实样本,只读输入、输出只进临时目录)。2026-12-11 结果:13 项通过;两段 iPhone 4K HLG 录像(含时间码轨)整份虚拟文件与独立期望逐字节一致、ffprobe 流一致、`framemd5` 逐帧一致;新旧 loader 同读取对比 49 组中 39 组逐事件相同,其余 10 组都是尾 moov MP4 的预期变化。ArkTS 用临时宿主工程执行 `hvigorw --mode module -p module=<插件名>@default -p product=default assembleHar --no-daemon` 编译通过(`devecocli check arkts` 不认单独的插件模块目录)。应用每次构建都会由 Flutter OHOS 工具链从插件源码重新生成 `mobile/ohos/har/native_video_player.har`,下次构建即包含;真机回归必须在 API≥26 设备上覆盖尾 moov 的 MP4 与 iPhone MOV 的起播、前后 seek、连续 seek、HDR、已 faststart 文件、分片 MP4、拖到文件结尾,并在 hilog 看到 `HttpMediaSourceLoader faststart`,否则不得宣称生效。release 包里 ArkTS 的 `console.info` 默认不进 hilog,先执行 `hdc shell hilog -b I -t app`(必要时再 `hilog -Q pidoff`、`hilog -Q domainoff`),用完恢复。续播或中间起播时首读不在偏移 0,按设计原样透传、不会出现 faststart 日志,验收必须从头播放。2026-12-11 平板(API 26,340020049)实测:全新打开 348 MiB 尾 moov 视频,首读 `start=0 end=8191`,3 个请求后出现 `HttpMediaSourceLoader faststart id=1 moov=364054895+731384`,之后取数全部 206、画面正常;前后 seek、连续 seek、拖到结尾、HDR、已 faststart 文件、分片 MP4、iPhone MOV 尚未真机验证。

### 冲突解决原则

- 插件升级和上游合并必须逐项审计 `mobile/pubspec.yaml`、`pubspec.lock`、submodule 与本地 `path` 依赖，并检查各插件仓库是否有更新的 OHOS 适配分支及其实际版本。指向用户 GitHub/GitCode fork 或本地目录的插件可能包含专门修复，先检查其实际解析提交、本地未提交改动及相对原插件上游的差异，再比较候选 OHOS 新分支的源码和行为；不得仅凭版本号、分支名或依赖解析成功就替换。上游没有等效修复的补丁必须保留并适配新接口，已被上游等效修复的才可移除，并记录核查和验证结果。特别核对后台上传、视频定位、地图、动态照片、分享和 SQLite 原生库等已有 OHOS 特化；`photo_manager` 仍按上文要求使用 fork 和 lock 中的实际提交，不额外添加 ref。
- 对官方尚无完整 OHOS 适配、由本项目自行维护的插件，还要比较新版 Immich 声明的原版插件版本，以及原插件自 fork 基线以来新增的提交。确认哪些上游接口、功能和修复应随版本提升合入，再移植到现有 OHOS 适配并检查 Dart、Android/iOS 与 ArkTS/原生接口的一致性；保留仍未被上游覆盖的本地修改和必要测试，不能因 path override 能解析就忽略上游更新。
- 插件版本升级时必须逐项对照 Dart 平台通道和 Android/Kotlin、iOS/Swift 的新增配置、方法、回调、错误码与生命周期行为，在 OHOS 的 ArkTS/原生侧实现对应语义并验证，不能只升级公共 Dart 层。包括 `background_downloader` 9.5.6 的 `Config.skipExistingFiles`，以及后台上传、网络约束、取消和任务恢复；如受系统能力限制，明确记录缺口，不得声称已完整对齐。
- 更新 OHOS Pigeon 前用包含 `Uint8List` 的实际样例检查生成的 ArkTS 类型及编解码：二进制数据必须是 `Uint8Array`，不能误生成 `number[]`。如果新版生成器仍有问题，保留必要的手工修正并复核所有受影响的生成文件。

- OHOS beta 主照片时间线顶部布局:`mobile/lib/presentation/pages/dev/main_timeline.page.dart` 的同步/上传/备份/头像控件必须继续由外层 `Stack` 覆盖在网格上;OHOS 的 `Timeline` 应保留 `transparent: true` 的 `ImmichSliverAppBar` 占位,使 Memory 卡片在顶部有间距,滚动时照片可透过顶栏;不要删除顶栏,也不要恢复不透明的浅色空栏。每次 merge 人工核对该页、`mobile/lib/presentation/widgets/timeline/timeline.widget.dart` 默认 AppBar 和 `mobile/lib/widgets/common/immich_sliver_app_bar.dart` 的背景/标题/动作,并在真机检查滚动到顶与滚动后两种状态。回归来源已查明:`v3.2.1` merge (`acb8809b19`) 把 `ImmichSliverAppBar.backgroundColor` 从透明改为主题 surface、并把默认 `Timeline` AppBar 从 pinned 改为不固定;OHOS 标题此前已被本地改成空 `SizedBox.shrink`,因此该 merge 让空 AppBar 显示成顶部浅色空栏。后续 `v3.3.5` merge 未触碰这些相关文件。修复时保留 OHOS 叠加控件,不要靠重新塞回头像/备份按钮来填充空栏。

1. `app_life_cycle.provider.dart` 出现 backup/stop 相关 diff → 一律保留本分支版本,逐行对照上表
2. 上游重构 backup 编排 → 先 `git log -S "stopForegroundBackup" -- mobile/lib/providers/` 考古再决定
3. merge 后必做真机回归:开备份 → 立刻退后台锁屏 → 2 分钟内看通知进度是否推进(30 秒即可暴露 P0 问题)
4. 每次成功 merge 后,把新增命门点补进本节
5. merge 后人工走读并验证 P1 投屏链路:系统播控 play/pause/seek 在投屏状态下必须控制远端 `AVCastController`,不能只驱动本机视频播放器;成功打开系统设备选择器或看到 AVSession 播控卡片不等于远端投屏控制已打通。2026-10-10 复核发现该系统播控回调曾直接操作本机 `VideoPlayerNotifier`,绕过已接入的 `huawei_cast`;`git blame` 显示直连逻辑早于 v3.3.1 merge 存在,因此不把它误归因为 v3.3.1 新引入,但之后 merge 审计必须覆盖这条跨 Flutter/native 插件链路。

## HarmonyOS 真机录屏与证据采集

- 录制 Immich OHOS 真机用户操作时，使用 HDC 调用系统 ScreenRecorder `ServiceExtAbility`。不要使用 Android 风格的 `hdc shell screenrecord`；该命令在当前 MatePad Pro（HarmonyOS 6.1.0.135）上不可用。DevEco CLI 的 `ui screenshot` 只负责单帧截图，不能替代 MP4 录屏。
- 先确认目标设备。所有后续命令都必须通过 `-t <serial>` 指定设备，不要把某一台设备的 serial 固化到脚本或文档中：

  ```powershell
  $hdc = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
  & $hdc list targets
  ```

- 开始录屏。文件名应使用唯一值，例如 `immich-map-20260902-153000.mp4`。命令成功后，屏幕左上角必须出现系统红色录屏按钮和计时器；这是“真正开始录屏”的验收标志：

  ```powershell
  & $hdc -t <serial> shell aa start -b com.huawei.hmos.screenrecorder -a com.huawei.hmos.screenrecorder.ServiceExtAbility --ps CustomizedFileName <name>.mp4
  ```

- 停止录屏。停止时再次调用同一个 ServiceExtAbility，但不传文件名：

  ```powershell
  & $hdc -t <serial> shell aa start -b com.huawei.hmos.screenrecorder -a com.huawei.hmos.screenrecorder.ServiceExtAbility
  ```

- 查询并拉回录屏文件。`mediatool query` 返回的完整 `file://media/...` URI 是唯一可信的媒体路径；不要自行猜测或拼接媒体库路径。先创建本地证据目录，再把 query 返回的 URI 原样传给 `mediatool recv`：

  ```powershell
  & $hdc -t <serial> shell mediatool query <name>.mp4 -u
  # 将下面的 URI 替换为上一个命令实际返回的完整值
  & $hdc -t <serial> shell mediatool recv "file://media/Photo/<...>/<name>.mp4" /data/local/tmp/<name>.mp4
  & $hdc -t <serial> file recv /data/local/tmp/<name>.mp4 <local-output>.mp4
  ```

- 验收拉回的 MP4。必须确认文件非空、`duration > 0`、存在视频流，并记录设备 serial、实际安装的 HAP/Engine 版本、操作时间、复现步骤和证据文件路径：

  ```powershell
  ffprobe -v error -show_entries format=filename,duration,size:stream=index,codec_name,width,height,avg_frame_rate,nb_frames -of default=noprint_wrappers=1 <local-output>.mp4
  ```

  没有系统录屏指示器、只有几张截图帧，或 MP4 没有有效视频流时，不得称为“已完成录屏”。录屏证据应保存到 `device-test/` 等证据目录，不要提交到源码目录或 HAP 目录。

  **测试截图一律不入库**：调试/验证截图（HDR 快照、真机截图、微信图片等）禁止 `git add`，统一放 `device-test/`（已整体 ignore）。根目录图片已全局 gitignore（`/*.jpg` `/*.png` 等，根锚定不影响 `design/` 子目录）；2026-09-20 曾因此清理过 43 张误入根目录的图片（微信照片 + HDR/平板调试截图），README 引用的历史图走 `v1.137.3-merge` 旧 tag 不受影响。README 需要新截图时放 `design/` 并用相对路径引用。

  **录屏是 HDR/花屏类显示问题的首选取证手段**：`snapshot_display`/`devecocli ui screenshot` 走截屏服务，在 HDR surface 或色彩空间异常时可能产生伪影或漏掉真实显示内容；系统录屏来自合成器管线，可信。逐帧分析流程：`ffprobe` 确认流有效 → `ffmpeg -ss <秒> -t <时长> -i <rec.mp4> -vf fps=<2> frames/t_%02d.png` 抽帧 → 逐帧读图对比转场/亮度跳变。注意 `hdc file recv` 的本地目标路径必须用 Windows 反斜杠绝对路径，否则会被 MSYS 前缀拼接。
- DevEco CLI 可用于单帧截图：

  ```powershell
  devecocli ui screenshot --device <serial> --path <local-png-or-jpg>
  ```

- 如需分析“拖动进度条时手指尚未释放”的中间状态，可在单独进程执行 HDC UI `swipe`，并在该进程退出前调用 `snapshot_display` 或 `devecocli ui screenshot` 保存中间帧：

  ```text
  hdc -t <serial> shell uitest uiInput swipe <x1> <y1> <x2> <y2> <velocity>
  ```

  `velocity` 使用设备支持的有效范围（当前命令帮助给出的范围为 200–40000）。`swipe`/`drag` 用于按路径拖动；需要模拟快速惯性滚动时应使用 `fling`，不要把 `swipe` 的速度值直接当成 fling 速度：

  ```text
  hdc -t <serial> shell uitest uiInput fling <x1> <y1> <x2> <y2> 40000
  ```

  `fling` 的方向由起止坐标决定；当前设备帮助中的速度上限为 40000。可连续派发多次 fling 做深甩压力测试，并把两次命令的实际起止时间写入 metadata；脚本等待时间设为 0 只表示没有额外 sleep，HDC 命令本身仍有注入耗时。每次测试需录系统 MP4，核对录屏指示器、ffprobe 视频流和 contact sheet；白色占位格要结合逐帧比例、图片加载日志及 hitrace 判断，不能只凭某一张截图判定。

  中间帧仅用于诊断手势过程，完整用户操作仍以系统 MP4 为准。HarmonyOS UI 测试的 `swipe` 和 `fling` 命令形式应以目标设备上的 `uitest uiInput help` 为准；不要把某个应用脚本的手势次数、坐标或速度校准值当成通用值。
- 录屏、构建、安装和运行时视觉验收是不同证据层级：必须先明确实际安装的 HAP/Engine 版本，再录制实际设备上的操作；不能用构建成功或安装成功替代录屏和用户可见状态的验收。
