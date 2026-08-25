
# 危险废物转运合规核验

产废单位、承运资质、转运清单和合规核验平台。项目采用前后端分离和明确的领域分层，重点保证状态迁移、RBAC、审计日志、请求追踪与限流在各层保持一致。

## Docker Compose 快速启动

```bash
cp .env.example .env
docker compose up -d --build
docker compose ps
```

- Web 工作台：http://127.0.0.1:18518
- 后端健康检查：http://127.0.0.1:19518/healthz
- 后端 API：http://127.0.0.1:19518/api
- 本地演示管理员：`admin` / `Admin123!`。演示密码仅用于本地验收，生产环境必须删除种子账号并替换密钥。

| 演示账号 | 密码 | 角色 |
|---|---|---|
| `viewer` | `Admin123!` | 只读查看 |
| `operator` | `Admin123!` | 建档、编辑、推进联单 |
| `reviewer` | `Admin123!` | 复核许可、作出核验决定、查看审计 |
| `admin` | `Admin123!` | 全部权限与受控删除 |

停止并清理本项目容器与数据卷：

```bash
docker compose down -v --remove-orphans
```

## 主要功能

| 业务模块 | 后端实体 | API 前缀 | 状态流 |
|---|---|---|---|
| 产废单位 | `WasteGenerator` | `/api/generators` | 许可编号、有效期、废物类别与证据 |
| 承运资质 | `CarrierProfile` | `/api/carriers` | 许可证、有效期、有效车辆与证据 |
| 转运清单 | `TransferManifest` | `/api/manifests` | 产废单位、承运方、废物代码、重量与去向 |
| 合规核验 | `ComplianceCheck` | `/api/checks` | 关联联单、核验清单、证据与决定依据 |

- JWT 登录和 viewer/operator/reviewer/admin 四级 RBAC，后端 middleware、前端守卫、导航与按钮同步生效。
- 联单提交和发运前会重新核验产废许可为 `active`、承运资质为 `verified`，且双方证照仍在有效期内。
- 联单只允许 `draft → submitted → in_transit → received`，`submitted/in_transit` 可转 `rejected`；核验决定不可回退，失败仅可升级复核。
- 已提交联单和已决定核验不可编辑或删除；写入使用乐观锁。
- 建档、许可/证据更新、状态变化和删除与审计日志在同一数据库事务中提交，审计保留 actor 与 request ID。
- 请求 ID、结构化日志、全局错误映射和 Redis 分布式限流。
- 提供脱敏运行配置、当前会话、审计汇总和单实体审计历史接口。
- 业务工作台支持查询、分页、新建、分支状态推进、许可到期摘要、风险标识及操作审计查看。

## 权限矩阵

| 操作 | viewer | operator | reviewer | admin |
|---|:---:|:---:|:---:|:---:|
| 查看四类业务数据 | ✓ | ✓ | ✓ | ✓ |
| 新建和编辑待处理数据 |  | ✓ | ✓ | ✓ |
| 推进转运联单 |  | ✓ | ✓ | ✓ |
| 复核许可与核验决定 |  |  | ✓ | ✓ |
| 查看审计 |  |  | ✓ | ✓ |
| 受控软删除 |  |  |  | ✓ |

## 技术栈

| 层次 | 技术 |
|---|---|
| 前端 | Angular 17 + TypeScript + Vite + Angular Material |
| 后端 | Go 1.22 + Gin + GORM |
| 数据 | PostgreSQL + Redis、MinIO |
| 部署 | Docker Compose + Nginx |

## 本地开发

后端可使用 SQLite 开发模式，不需要先启动数据库：

```bash
cd backend
go mod download
DATABASE_DRIVER=sqlite DATABASE_DSN=local.db REDIS_ADDR='' \
JWT_SECRET=local-development-secret PORT=8080 go run ./cmd/server
```

前端开发服务器：

```bash
cd frontend
npm install
npm run dev
```

质量门禁（从项目根目录执行，依赖 `docker`、`curl`、`jq`）：

```bash
./scripts/validate.sh check   # 静态门禁
./scripts/validate.sh smoke   # 运行时门禁
./scripts/validate.sh all     # 先 check 后 smoke（默认）
```

| 模式 | 覆盖内容 |
|---|---|
| `check` | 后端 `gofmt` 格式检查、`go test`、`go vet`、`go build`；前端 `npm ci` 确定性安装、`typecheck`、生产构建；`docker compose config` 配置校验 |
| `smoke` | 构建并启动完整 Compose 栈，验证 RBAC、关联资质阻断、状态跳级阻断、乐观锁、核验决定和 request ID 审计等真实断言 |
| `all` | 依次执行 `check` 与 `smoke`，本地一键全量验收 |

`smoke` 为并发安全设计，每次运行自动隔离：

- **独立项目名**：使用 `hwtc-smoke-<时间戳>-<PID>-<随机数>`（CI 中为 `hwtc-smoke-ci-<CI_JOB_ID>`），容器、网络和命名卷均按项目名隔离，每次都是全新卷。
- **动态端口**：只声明容器端口，由 Docker 分配临时宿主端口，再通过 `docker compose port` 发现，同一台机器上并发运行不会端口冲突。
- **作用域清理**：失败、正常结束或被中断（Ctrl-C）时，仅 `down -v` 本次项目名对应的容器与卷，不影响其他运行或本地常驻栈；失败时自动打印最近 200 行容器日志。
- **KEEP_RUNNING**：`KEEP_RUNNING=1 ./scripts/validate.sh smoke` 成功后保留服务用于内置 Browser 验收，脚本会输出本次访问地址和单独的清理命令。

## GitLab CI 质量门禁

仓库内置 [.gitlab-ci.yml](.gitlab-ci.yml)，推送分支或创建合并请求时自动执行：

| 阶段 | 作业 | 内容 |
|---|---|---|
| `check` | `backend:check` | `golang:1.22-alpine` 中执行 gofmt、`go test`、`go vet`、`go build`（带 Go 缓存） |
| `check` | `frontend:check` | `node:22-alpine` 中执行 `npm ci`、`typecheck`、生产构建（带 npm 缓存） |
| `check` | `compose:check` | `docker compose config` 纯客户端校验 Compose 配置 |
| `smoke` | `smoke` | Docker-in-Docker 中执行 `scripts/validate.sh smoke`，通过后流水线才允许合并 |

`check` 阶段三个作业并行，任一失败则 `smoke` 阶段不会执行。smoke 作业使用 Docker-in-Docker：Compose 容器由 dind 守护进程启动，发布端口绑定在 dind 服务主机上，脚本会自动从 `DOCKER_HOST`（`tcp://docker:2375`）推导出服务访问主机名，作业容器通过该主机名访问前后端，因此 RBAC、状态迁移与审计断言在 CI 中真实执行；特殊 Runner 拓扑可用 `SMOKE_HOST` 显式覆盖。叠加脚本侧的项目名与临时端口隔离，每个作业拥有独立 dind 实例，多个流水线可在同一 Runner 上并发运行。

## 容器安全

- 后端镜像以非特权用户 `app` 运行（见 [backend/Dockerfile](backend/Dockerfile)）。
- 前端镜像以内置非特权用户 `nginx` 运行，Nginx 监听非特权端口 8080，pid 与临时目录均位于 `/tmp`（见 [frontend/Dockerfile](frontend/Dockerfile)、[frontend/nginx.conf](frontend/nginx.conf)）。宿主端口仍为 18518，访问方式不变。

## 目录结构

```text
.
├── backend/
│   ├── cmd/server/                 # 服务入口与优雅退出
│   └── internal/
│       ├── config/                 # 环境配置
│       ├── constants/              # 状态枚举与迁移图
│       ├── database/               # 连接、迁移与演示数据
│       ├── dto/                    # 输入契约
│       ├── handler/                # HTTP 接口
│       ├── middleware/             # JWT、追踪、限流
│       ├── model/                  # GORM 实体
│       ├── repository/             # 持久化边界
│       ├── router/                 # 路由装配
│       ├── service/                # 业务规则与审计
│       └── util/                   # 统一 HTTP 响应
├── frontend/src/
│   ├── api/                        # 按实体拆分的 API
│   ├── components/common/          # 共享业务组件
│   ├── hooks/                      # 认证与分页 hooks
│   ├── pages/                      # 五个路由页面
│   ├── router/                     # 路由配置
│   ├── stores/                     # 按实体拆分的状态仓库
│   ├── types/                      # 共享类型与枚举
│   └── utils/                      # 格式化与状态工具
├── scripts/
│   └── validate.sh                 # 质量门禁：check / smoke / all 三种模式
├── .gitlab-ci.yml                  # GitLab CI 质量门禁流水线
├── docker-compose.yml
├── runtime_smoke.json
└── VALIDATION.md
```

## 共享枚举位置

| 枚举 | 值 | 前后端出现位置 |
|---|---|---|
| `ManifestState` | `draft, submitted, in_transit, received, rejected` | `backend/internal/constants/status.go`、`frontend/src/types/status.ts` |
| `CheckState` | `pending, pass, fail, escalated` | `backend/internal/constants/status.go`、`frontend/src/types/status.ts` |

每个实体自己的完整迁移图同样位于 `backend/internal/constants/status.go`；页面使用的状态列表位于 `frontend/src/types/status.ts`。修改状态时必须同步两处并更新对应服务测试。

## 环境变量

| 变量 | 说明 |
|---|---|
| `COMPOSE_PROJECT_NAME` | 固定英文 Compose 项目名，支持中文父目录 |
| `DB_NAME/DB_USER/DB_PASSWORD` | 数据库名称与业务账号 |
| `DB_ROOT_PASSWORD` | MySQL 管理员密码（PostgreSQL 项目保留统一模板字段） |
| `JWT_SECRET` | JWT 签名密钥，生产环境必须替换 |
| `FRONTEND_PUBLISH/BACKEND_PUBLISH/DB_PUBLISH/REDIS_PUBLISH` | `宿主端口:容器端口` 映射；设为裸容器端口（如 `BACKEND_PUBLISH=8080`）时由 Docker 分配临时宿主端口 |
| `MINIO_PUBLISH/MINIO_CONSOLE_PUBLISH` | MinIO API 与 Console 的端口映射，规则同上 |
| `MINIO_*` | 证据对象存储配置（启用 MinIO 的项目） |
| `KEEP_RUNNING` | 设为 `1` 时 smoke 成功后保留容器，便于手动/Browser 验收 |
| `SMOKE_HOST` | 覆盖 smoke 访问发布端口所用的主机名（默认本地 `127.0.0.1`，CI dind 下自动取 `DOCKER_HOST` 中的主机） |

## API 使用示例

```bash
token=$(curl -sS -X POST http://127.0.0.1:19518/api/auth/login \
  -H 'Content-Type: application/json' \
  -d '{"username":"admin","password":"Admin123!"}' | jq -r '.data.token')

curl -sS http://127.0.0.1:19518/api/overview \
  -H "Authorization: Bearer $token"
```

## License

MIT
