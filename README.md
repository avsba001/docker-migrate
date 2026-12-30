# docker-migrate 0.1.0 预览版

用于 Debian 13 同架构、同 Docker Engine 版本和数据根目录的原机重装。中转 Linux 只存文件。仅限本地 rootful Docker。生产迁移前请在隔离主机完成真实试恢复。

## 选择与备份

在解压目录中以 root 执行。需要 Bash、Docker CLI 和运行中的 Docker Engine。deps 可安装其余 Debian 工具。中转端需安装 rsync 和 coreutils。

```bash
./docker-migrate.sh deps
./docker-migrate.sh scan --json
./docker-migrate.sh select /root/plan.json
./docker-migrate.sh backup /root/plan.json /root/dm-001
./docker-migrate.sh push /root/dm-001 backup@relay:/srv/dm-001 22
```

上下键移动，空格切换，P 选择整个项目，I 查看挂载，A 全选（含 1Panel），N 清空，D 默认，Q 退出。回车审阅，+ 加入已识别的依赖候选，YES 保存。扫描列出所有状态，可写层字节不包含镜像或卷，备份确认前显示去重后的路径大小。请留足本地归档和快照镜像空间。

1Panel 标记根据名称、项目路径、挂载和标签推断，可能误判。Compose 默认选中，疑似 1Panel 优先不选。Docker 不记录可靠的创建工具来源，显式标签 docker-migrate.source=cli 默认选中，其他未知来源默认不选。请核对整个清单。无终端时，可用用户确认的精确名称生成计划。

```bash
./docker-migrate.sh scan --json | jq --argjson names '["app","db"]' -f plan.jq > /root/plan.json
jq . /root/plan.json
```

停止前暂停所有外部写入和面板自动任务。依赖只识别 Compose depends_on 标签等显式信息，无法推断连接字符串、宿主机进程、远端数据库、别名路径等。运行中未选容器对相同或上下级路径有可写挂载时阻断。容器停止顺序为已识别依赖的逆序。若数据库需要特殊停机流程，请先手动干净停机，记录原状态，重新选取。只接受新停止容器退出码 0 或 143，仍须核实数据库日志。没有数据库逻辑导出功能。

## 中转与恢复

准备私有目录、密钥认证及已核对的 known_hosts。push/pull 使用 rsync 校验续传，相同任务可重跑。备份包含明文环境变量、证书和业务数据，SSH 只保护传输，建议使用加密磁盘。独立保存 backup 打印的 SHA256SUMS 摘要和本工具。只恢复可信来源的归档，root 恢复可写入宿主机路径并启动高权限容器。

```bash
./docker-migrate.sh pull /root/dm-001 backup@relay:/srv/dm-001 22
./docker-migrate.sh verify /root/dm-001
sha256sum /root/dm-001/SHA256SUMS
# 对照原始摘要后再继续
./docker-migrate.sh restore /root/dm-001
```

重装前在隔离、无外联的同配置机器试恢复，避免重复执行生产任务。检查业务接口、数据库记录、已上传文件和重启行为。RPO=0 依赖完整停写、无遗漏且备份可恢复。不能仅凭摘要一致或容器运行就重装。建议额外保留独立副本。

## 恢复方式和限制

- 只对已选容器 commit 并按镜像 ID 保存快照，包含可写层。卷和绑定目录用 GNU tar 独立冷备，保留数字属主、硬链接、ACL 和扩展属性。Compose 标签指向的现存配置文件和项目 .env 一并备份，其他文件如 include、外部 secrets 需自行核实。缺失的关联文件会提示。
- 通过 Engine API 重建，容器 ID、动态 IP 和原始镜像标签不保证保留。Compose 后续重新部署会使用其声明的镜像，可能丢失只存在快照层的修改。不会恢复面板管理关系。原来未运行的容器不主动启动，重启策略仍生效。
- 支持普通本地卷、普通文件或目录绑定、内置网络和本地 bridge。拒绝自动删除容器、Swarm、特殊卷、部分命名空间共享与运行时挂载。不要选择特权容器、不受信任的挂载、宿主机系统目录或远程存储。检查未选容器是否共用配置文件及网络。已有同名自定义网络、卷、容器或目标路径会阻止恢复。先协调面板快照恢复顺序。
- push/pull 可续传。backup 和 restore 不支持中途自动回滚或继续。失败后先检查源端停机状态、目标已创建资源。禁止覆盖唯一备份。源端快照镜像和中转数据不会自动删除。

## 测试

运行 bash tests/mock.sh。在临时目录使用模拟 Docker 和 API、真实终端按键、tar、SHA-256。测试副本关闭 root 检查、ACL 及属主恢复。真实测试请使用两台干净的一次性主机，均安装依赖。源端执行 DISPOSABLE_HOST=YES bash tests/live.sh source，将 /root/dm-test 通过 push/pull 送达目标同一路径后在目标执行 DISPOSABLE_HOST=YES bash tests/live.sh target。测试会创建容器、卷及文件并保留供检查。

## GitHub Actions 集成测试

推送或手动触发 migration.yml。源和目标使用两台独立的 Ubuntu 24.04 Runner。源端生成 BusyBox 测试数据，验证疑似 1Panel 默认未选且持续运行，冷备后通过 OpenSSH 和 rsync 上传，并截短镜像文件后重传。目标端验证独立摘要、恢复容器并读取命名卷、绑定目录和可写层。两个任务分别在回环地址启动临时 sshd，使用独立密钥和固定主机公钥。两个 Runner 之间用 Actions Artifact 传递合成测试备份，保留一天。此测试不覆盖公网 SSH、Debian 13 实机或生产数据库。
