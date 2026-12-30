# docker-migrate 0.2.0 预览版

用于 Debian 12 与 13 同架构、同 Docker 数据根目录的双向迁移及原机重装。适用于本地 rootful Docker。两端只需同一版本的 docker-migrate.sh，所有 jq 规则均已内嵌。仍需安装 jq 命令。在两台机器上以 root 运行。仅需手动转移一个 .tar.zst 备份文件。

**备份不包含 Docker 镜像**。仅记录原镜像 ID、引用与仓库摘要。恢复时先检查本机镜像，缺失时按摘要拉取并验证 ID，绝不回退到浮动标签。私有仓库请先登录。没有仓库摘要的本地构建镜像须提前在 B 准备相同 ID 的镜像。重装前先在 B 核实全部镜像可获取。

Docker Engine 版本不同时提示风险，按目标 API 恢复。工具要求目标 API 至少 1.41，旧 API 对多网络、卷子路径、网关优先级和禁用 IPv4 等不兼容配置会提前拦截。版本检查不能确认所有驱动及功能兼容。请先试恢复，不要仅因版本差异降级生产 Docker。旧版单文件包的 engine 记录可直接读取。

## A 服务器打包

```bash
curl -fL https://raw.githubusercontent.com/avsba001/docker-migrate/main/docker-migrate.sh -o docker-migrate.sh
bash docker-migrate.sh deps
bash docker-migrate.sh backup
```

deps 安装 Debian 工具，Docker Engine 和 CLI 需预先安装。backup 直接打开容器选择界面。在当前目录生成 docker-backup-日期-时间.tar.zst。也可事先保存计划并指定新文件路径。

```bash
bash docker-migrate.sh scan --json
bash docker-migrate.sh select /root/plan.json
bash docker-migrate.sh backup /root/plan.json /root/site.tar.zst
```

上下键移动，空格切换，P 选择整个项目，I 查看挂载，A 全选（含 1Panel），N 清空，D 默认，Q 退出。回车审阅，+ 加入已识别的依赖候选，YES 保存。扫描列出所有状态，可写层字节不包含镜像或卷，备份确认前显示去重后的路径大小。请留足本地归档空间。

1Panel 标记根据名称、项目路径、挂载和标签推断，可能误判。Compose 默认选中，疑似 1Panel 优先不选。Docker 不记录可靠的创建工具来源，显式标签 docker-migrate.source=cli 默认选中，其他未知来源默认不选。请核对整个清单。无终端时，可用用户确认的精确名称生成计划。

```bash
bash docker-migrate.sh plan app db > /root/plan.json
jq . /root/plan.json
```

停止前暂停所有外部写入和面板自动任务。依赖只识别 Compose depends_on 标签等显式信息，无法推断连接字符串、宿主机进程、远端数据库、别名路径等。运行中未选容器对相同或上下级路径有可写挂载时阻断。容器停止顺序为已识别依赖的逆序。若数据库需要特殊停机流程，请先手动干净停机，记录原状态，重新选取。只接受新停止容器退出码 0 或 143，仍须核实数据库日志。没有数据库逻辑导出功能。

打包前按挂载与可写层大小估算空间。输出分区需要同时容纳未压缩数据和压缩包。估算可能有偏差。校验成功后，若有原本运行的所选容器，脚本会询问是否重启。

- 输入 1 用于恢复测试。按依赖顺序启动原本运行的所选容器。正式迁移前须重新停写打包。
- 输入 2 或回车用于正式迁移，保持所选业务停机。未选容器不受操作。

独立记录打印的整包 SHA-256。包内含逐文件校验清单，未加密，含凭据及业务数据。自行下载并上传至 B，注意私密保存。源端重装前保留独立副本并做隔离试恢复。

## B 服务器恢复

```bash
bash docker-migrate.sh deps
sha256sum site.tar.zst
# 与独立记录比对一致后，再预览并恢复
bash docker-migrate.sh preview site.tar.zst
bash docker-migrate.sh restore site.tar.zst
```

省略文件名时从当前目录选择。verify 和 preview 均校验并显示容器清单，不需要连接 Docker。解包使用临时目录，大包请先设置 TMPDIR 指向有足够空间的私有目录。仅恢复可信包。确认路径、网络、端口及挂载后输入 YES。检查业务接口、数据库记录和文件内容，避免两端同时执行生产任务。旧版目录备份不能直接作为新版压缩包恢复。

## 恢复方式和限制

- 通过 docker diff 和 docker cp 单独保存新增目录、文件及修改过的文件。检测到删除记录或无法处理的特殊变更时停止打包。已有父目录属性、硬链接等可写层细节不保证还原，重要数据应使用持久卷。卷和绑定目录用 GNU tar 独立冷备，保留数字属主、硬链接、ACL 和扩展属性。Compose 标签指向的现存配置文件和项目 .env 一并备份，其他文件如 include、外部 secrets 需自行核实。缺失的关联文件会提示。
- 通过 Engine API 重建，容器 ID、动态 IP 和原始镜像标签不保证保留。Compose 后续重新部署会使用其声明的镜像，可能丢失只存在可写层的修改。不会恢复面板管理关系。原来未运行的容器不主动启动，重启策略仍生效。
- 支持普通本地卷、普通文件或目录绑定、内置网络和本地 bridge。拒绝自动删除容器、Swarm、特殊卷、部分命名空间共享与运行时挂载。不要选择特权容器、不受信任的挂载、宿主机系统目录或远程存储。检查未选容器是否共用配置文件及网络。已有同名自定义网络、卷、容器或目标路径会阻止恢复。先协调面板快照恢复顺序。
- 失败后检查源端停机状态和目标已创建资源。无自动回滚。请勿覆盖或删除唯一备份。

## 测试

运行 bash tests/mock.sh 进行模拟回归。推送或手动触发 migration.yml 后，两台独立 Ubuntu Runner 使用真实 Docker。源端测试重启、再次打包和保持停止，Actions Artifact 只传递最后一个测试包。目标端验证包内没有镜像归档、在没有原镜像的环境按摘要拉取，核对独立摘要、拒绝截断包，再恢复并验证卷、绑定目录和可写层。另设两组 QEMU/KVM 测试，分别在独立 Debian 12（Docker 27.5.1）和 Debian 13（Docker 28.3.3）虚拟机间正向及反向迁移。每组验证 PostgreSQL 16 查询、镜像 ID 和持久化文件。测试不覆盖生产环境的全部配置。

### PostgreSQL 运行目录

对于已有 /run/postgresql 或 /var/run/postgresql 目录，仅忽略目录自身的属性变化。目录内文件、数据库数据卷和外部挂载仍照常处理。打包中断后请检查已停容器并按提示恢复原先运行的服务，重新打包前核实数据库状态和依赖。
