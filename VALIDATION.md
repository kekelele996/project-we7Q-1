# 验证记录

验证日期：2026-08-22（Asia/Shanghai）

## 可并发的质量门禁

`scripts/validate.sh` 已改造为可在 GitLab CI 并发运行的质量门禁，支持 `check` / `smoke` / `all` 三种模式，本地实测：

| 模式 | 命令 | 结果 |
|---|---|---|
| `check` | `./scripts/validate.sh check` | 通过：后端 `gofmt -l`/`go test`/`go vet`/`go build`，前端 `npm ci`/`typecheck`/`build`，`docker compose config --quiet` |
| `smoke` | `./scripts/validate.sh smoke` | 通过：独立项目名 `hwtc-smoke-44153-...`、动态端口（backend 32772、frontend 32773）、全新卷，RBAC/状态机/审计断言全过，结束自动清理 |

`smoke` 隔离机制：每次运行生成唯一 `COMPOSE_PROJECT_NAME`（CI 取 `CI_JOB_ID`），Docker 据此隔离容器、网络与命名卷；宿主端口设为 `0` 由 Docker 分配临时端口，脚本用 `docker compose port` 反查地址。清理由统一的 `EXIT` 陷阱负责，仅针对本次项目名执行 `docker compose down -v --remove-orphans`：失败立即退出并清理本次资源；`INT`/`TERM` 会中止脚本（不再继续后续断言）、清理本次资源并以非零码（130）退出；仅当成功且 `KEEP_RUNNING=1` 时保留服务并打印地址。

失败与中断处理已回归验证（本次修复）：

| 场景 | 期望 | 实测 |
|---|---|---|
| 成功 + 无 `KEEP_RUNNING` | 清理，exit 0 | 通过，`hwtc-smoke` 容器/卷过滤为空 |
| 成功 + `KEEP_RUNNING=1` | 保留服务并打印地址，exit 0 | 通过 |
| 失败（如健康探测超时） | 立即退出并清理本次 5 容器 + 3 卷 | 通过（含 `KEEP_RUNNING=1`：不再残留） |
| 运行中收到 `TERM` | 中止脚本、清理本次资源、exit 130 | 通过，日志停在信号处，`hwtc-smoke` 过滤为空 |

`.gitlab-ci.yml` 在 `gate` 阶段并行运行 `check` 与 `smoke` 两个 job（Docker-in-Docker），二者均绿方可通过。镜像非 root：后端 `USER app`，前端改用 `nginxinc/nginx-unprivileged:1.27-alpine` 监听 8080，Compose 与 nginx 配置同步更新。

以上改造未改变任何业务契约：RBAC 矩阵、状态迁移规则、乐观锁、资质阻断与审计断言与原脚本完全一致。

## 静态检查与构建

| 检查 | 结果 |
|---|---|
| `gofmt -w cmd internal` | 通过 |
| `go test ./...` | 通过 |
| `go test -race ./...` | 通过，包含真实 Gin + SQLite 路由集成测试 |
| `go vet ./...` | 通过 |
| `go build ./...` | 通过 |
| `npm run typecheck` | 通过 |
| `npm run build` | 通过 |
| `docker compose config --quiet` | 通过 |

后端非测试代码实测为 3269 行、38 个 `.go` 文件，符合提示词要求的 3000–4200 行、30–42 文件。

## 空卷 Compose 与 API

执行：

```bash
KEEP_RUNNING=1 ./scripts/validate.sh
```

脚本先执行 `docker compose down -v --remove-orphans`，随后创建新的 PostgreSQL、Redis、MinIO 命名卷并重新构建全部服务。实测服务：

| 服务 | 宿主端口 | 结果 |
|---|---:|---|
| frontend | 18518 | 启动成功，Nginx `/api` 代理可用 |
| backend | 19518 | healthy，`/healthz` 返回 database/redis ready |
| PostgreSQL | 20518 | healthy |
| Redis | 21518 | healthy |
| MinIO API / Console | 22518 / 23518 | healthy |

自动化断言均通过：

- viewer 能读取四类业务数据，写联单和读取审计均返回 403。
- operator 创建关联 `WG-001`、`CP-002` 的联单成功，request ID 为 `validation-manifest-create`。
- `draft → in_transit` 跳级返回 422；合法 `draft → submitted` 成功并写入 `validation-manifest-submit`。
- 使用旧版本推进联单返回 409。
- 关联尚未核准的 `CP-001` 时，联单提交返回 422。
- operator 创建核验成功，但作出通过决定返回 403。
- reviewer 执行 `pending → pass` 成功，决定依据持久化，request ID 为 `validation-reviewer-decision`。
- 审计汇总包含至少 5 条写操作和至少 2 次状态迁移；自定义 request ID 可从审计列表检索。

## 内置 Browser 验收

严格使用 Codex 内置 Browser，未使用外部 Chrome。桌面视口为 1440×900，移动视口为 390×844。

| 页面 | 实测内容 | 结果 |
|---|---|---|
| `/generators` | 许可编号、有效期、废物类别、共享 `LicensePanel`、分支状态按钮 | 通过 |
| `/carriers` | 许可证、有效期、车辆数、共享 `LicensePanel`、复核按钮 | 通过 |
| `/manifests` | 产废/承运关联、废物重量、提交/发运/签收/驳回分支 | 通过 |
| `/checks` | 联单关联、决定依据、终态锁定、新增与状态确认弹窗 | 通过 |
| `/audit` | actor、action、实体、前后状态和 request ID | 通过 |

关键交互实测：

- 登录页通过真实 `/api/auth/login` 进入管理员工作台。
- 五个导航链接均在页面内切换并更新正确主内容。
- 在核验页创建 `COMPLIANCECHECK-335894`，随后通过确认弹窗执行 `pending → pass`。
- 审计页立即出现对应的 `admin · create` 与 `admin · transition`，两条记录使用不同 UUID request ID。
- 桌面截图中导航、许可摘要、指标、表格和审计列表无重叠或截断。
- 移动端文档宽度与视口一致，页面级横向溢出为 0；联单表格使用 1120px 自身滚动区，名称列实测 190px，不再逐字竖排。
- 最终浏览器控制台 error/warning 数量为 0。

Browser 验收过程中发现并修复了三项真实问题：登录完成后根视图未刷新、URL 更新但 `RouterOutlet` 保留旧页面、移动端表格列宽过度压缩。修复后均重新构建并复验通过。

## 清理与 Git

已执行：

```bash
docker compose down -v --remove-orphans
git init -b main
git config user.name gaobo
git config user.email gaobo@benzhi.io
```

结果：Compose 项目容器列表和命名卷列表均为空；仓库分支为 `main`，本地身份为 `gaobo <gaobo@benzhi.io>`。未创建提交，未推送远端。
