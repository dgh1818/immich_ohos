# Immich OHOS 服务端部署

使用与目标版本对应的本项目 [Compose 模板](docker-compose.yml)和[环境变量示例](example.env)。新安装时，将 `example.env` 复制为同目录下的 `.env`，设置媒体和数据库目录，并将示例数据库密码改为自己的密码。已有安装升级时保留原 `.env`、存储路径和密钥，不要直接覆盖。

`IMMICH_SERVER_VERSION` 指定本项目的服务器镜像，`IMMICH_VERSION` 指定官方机器学习镜像。两者应使用相同的上游 Immich 版本，例如 `v3.4.2-ohos-v0.0.10` 对应 `v3.4.2`。更新前阅读[本项目发布说明](https://github.com/dgh1818/immich_ohos/releases)，并先备份数据库和媒体文件。

网页花瓣地图、逆地理编码和 HDR 转换的环境变量说明见[项目 README](../README.md#服务端配置)。修改 `.env` 后需要重建相应容器，单纯重启容器不会更新环境变量。数据库切换和历史迁移问题见[专项修复说明](ohos-database-repair.md)。

无 root 模板见 [docker-compose.rootless.yml](docker-compose.rootless.yml)；使用前请按实际 UID/GID 配置目录权限。
