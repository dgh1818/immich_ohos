# 旧版数据库迁移诊断与专项修复

旧版 OHOS 服务端曾写入三条定制迁移记录，直接切回对应的官方镜像时，官方服务端可能因找不到这些迁移而无法启动。当前定制服务端可以在启动时处理这些记录。如果不希望先把数据库升级到新版，可以使用同目录的 `ohos-database-repair.py` 检查并清理这三条记录。

这个工具只针对上述问题，不是通用数据库修复程序。它不会删除照片、修改照片校验和、删除未知迁移或把较新数据库降级。它要求目标官方镜像中包含数据库已经执行过的其他迁移，且外部图库唯一索引符合预期；任何检查失败都会停止。

## 准备

1. 备份数据库和媒体文件，并确认已有备份可以恢复。下面工具自动生成的备份会检查归档目录，但这不等于完成了实际恢复测试。
2. 确认实际的 PostgreSQL 容器名、Immich 数据库名及用户名。停止连接这个数据库的所有 Immich 服务端容器和其他客户端，保留 PostgreSQL 容器运行。
3. 在运行工具的主机安装 Python 3 和 Docker CLI，并预先拉取准备切换到的**官方** Immich 服务端镜像。目标版本必须与数据库兼容，不能比数据库已执行的迁移更旧。

## 先诊断，再按需修复

以下以数据库容器 `immich_postgres`、数据库 `immich`、用户 `postgres` 和目标官方镜像 `v3.3.5` 为例。请根据自己的 Compose 配置和目标版本替换这些值；命令从仓库根目录执行。

```sh
docker pull ghcr.io/immich-app/immich-server:v3.3.5

# 默认只读诊断，不修改数据库
python3 docker/ohos-database-repair.py \
  --container immich_postgres --database immich --user postgres \
  --target-image ghcr.io/immich-app/immich-server:v3.3.5
```

检查结果中的 `Recognized legacy markers` 列出可识别的旧记录。如果目标镜像不包含其他已执行的迁移、迁移顺序不完整、预期的唯一索引不存在或仍有其他客户端连接，先排查原因，不要继续修复。

诊断结果符合预期时，显式执行下面的命令。`--backup` 是运行命令的主机上一个**尚不存在**的文件；请确保有足够空间，并妥善保护其中的个人数据。

```sh
python3 docker/ohos-database-repair.py \
  --container immich_postgres --database immich --user postgres \
  --target-image ghcr.io/immich-app/immich-server:v3.3.5 \
  --apply --backup ./immich-before-migration-repair.dump
```

工具会先生成 PostgreSQL 自定义格式备份并检查其归档目录，然后在事务中重新检查目标迁移、索引和连接状态，取得迁移锁后只删除已知旧记录。成功后可启动指定的官方镜像并检查日志与服务状态。若再次启动会重新写入旧记录的历史定制版，之后切回官方版前可能需要再次诊断。

如果索引不是预期的唯一索引，工具会拒绝修改。较新的定制服务端在迁移时可以尝试恢复正确索引；如果存在重复校验和，迁移会回滚并保留数据，需要结合备份和具体错误进一步排查。
