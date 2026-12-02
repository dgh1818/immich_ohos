---
name: immich-ohos-migration-repair
description: Diagnose and repair the known legacy Immich OHOS database migration markers when switching to a compatible official Immich server, using the project's backup and repair tool.
---

# 修复旧版 Immich OHOS 迁移记录

使用仓库的 [专项修复说明](https://github.com/dgh1818/immich_ohos/blob/v2.4.1-ohos-hdr/docker/ohos-database-repair.md) 和同目录 `ohos-database-repair.py`。此工具只处理已知的三条 OHOS 历史迁移记录，不是通用数据库修复或降级工具。

1. 先读取用户实际报错、目标切换版本及当前部署，确认 PostgreSQL 容器、数据库名、用户名、数据库备份位置和所有连接该库的服务；不要推测容器名或输出密码。先确认数据库和媒体已有可恢复备份，以及目标官方服务端镜像版本与数据库相容。目标镜像必须是脚本接受的固定官方版本或 digest，且在 Docker 主机上可用。
2. 按文档执行默认只读诊断：`python3 docker/ohos-database-repair.py --container <数据库容器> --database <数据库> --user <用户> --target-image <固定官方镜像>`。记录识别出的旧记录、唯一索引、其他客户端及目标迁移一致性。脚本会创建并清理一个用于读取目标镜像迁移清单的临时容器；数据库诊断本身不写入。
3. 用户要求执行修复时，只在可以安排该数据库的停机维护、所有相关客户端已停止，且诊断显示旧记录存在、其他检查全部通过时，使用同一命令加 `--apply --backup <主机上尚不存在的备份文件>`。脚本创建 PostgreSQL 备份并检查归档目录后，在事务中重新检查条件、加锁并移除已识别的旧记录。归档可列出不等于已完成实际恢复演练。
4. 检查修复输出、迁移状态和数据库健康；只按用户指定的目标版本恢复对应服务，并核对日志。不要强制断开未知客户端、删除未知迁移或索引、修改校验值、覆盖备份，或把数据库降级。条件不满足、报错不属于此类问题或自动审核拒绝操作时，保留现场并说明具体阻碍，不尝试绕过工具检查。
