# StarTicket 城市演出票务平台

[![CI](https://github.com/fansanshenmi/starticket/actions/workflows/ci.yml/badge.svg)](https://github.com/fansanshenmi/starticket/actions/workflows/ci.yml)
[![Java](https://img.shields.io/badge/Java-21-ED8B00)](backend/pom.xml)
[![Spring Boot](https://img.shields.io/badge/Spring_Boot-3.5-6DB33F?logo=springboot&logoColor=white)](backend/pom.xml)
[![Vue](https://img.shields.io/badge/Vue-3-35495E?logo=vuedotjs)](frontend/package.json)
[![Docker Compose](https://img.shields.io/badge/Docker-Compose-246FDB?logo=docker&logoColor=white)](docker-compose.yml)

StarTicket 让主办方发布演出、观众在线选座购票、检票员核销票码。你可以在本地用四个角色走完一次交易，观察两个用户争抢同一座位、订单超时或支付回调重复到达时，系统如何处理库存和票据。

[快速开始](#快速开始) · [页面截图](#页面截图) · [系统架构](#系统架构) · [压测结果](#压测结果) · [测试与验证](#测试与验证)

![StarTicket 首页，城市夜景、票根式登录表单和九个可购买的演示活动](docs/images/home.png)

## 快速开始

准备好 Git 和带 Compose 的 Docker 环境。Windows 用户可使用 Docker Desktop 和 WSL 2。前后端都在容器内构建，本机无需另装 Java 或 Node.js。

```bash
git clone https://github.com/fansanshenmi/starticket.git
cd starticket
docker compose up -d --build
```

首次启动需要下载镜像和初始化数据库。等[后端健康检查](http://localhost:18080/actuator/health)返回 `UP` 后，打开 **[http://localhost:8081](http://localhost:8081)**。

### 第一次购票

把登录框预填的 `admin` 改为 `user`，保留默认密码 `Password123`。登录后打开「星光电台·现场录制」，点击「选择座位」，选座并创建订单。到「我的订单」完成模拟支付，再打开「我的电子票」查看二维码。

| 演示账号 | 角色 | 可以体验的操作 |
| --- | --- | --- |
| `user` | 观众 | 筛选活动、选座、模拟支付、查看电子票和申请退款 |
| `organizer` | 主办方 | 创建活动、配置场次和票档、提交审核、查看销售情况 |
| `admin` | 管理员 | 管理场馆与座位模板、审核活动、查询平台订单和处理消息异常 |
| `checker` | 检票员 | 核销电子票，验证同一张票无法重复使用 |

四个账号共用上述演示密码。支付采用模拟回调，不会产生真实扣款。请勿输入真实个人信息。

<details>
<summary>演示数据与已有部署升级</summary>

Docker Compose 默认开启演示数据。首次部署到空库会生成 **15 个活动、23 个场次、49 个票档和 1,988 个场次座位**。首页展示 9 个活动，另外 6 个在第二页。

新增的 9 个活动从首次初始化满三周后的首个周六起排期。升级时保留 MySQL 数据卷，在项目目录重新执行 `docker compose up -d --build`。初始化会跳过同名活动，保留原场次和订单。已过期的活动不会自动延期。若场馆模板缺少所需分区，对应活动会跳过。

演示初始化会恢复预设账号的密码。对外部署前请关闭演示初始化（`STARTICKET_DEMO_ENABLED=false`），更换默认账号密码及所有密钥。配置项见 [.env.example](.env.example)。

</details>

<details>
<summary>本地服务地址与启动排查</summary>

| 服务 | 本地入口 |
| --- | --- |
| Vue 3 + Nginx | [购票首页](http://localhost:8081) |
| Spring Boot | [Swagger UI](http://localhost:18080/swagger-ui.html) · [健康检查](http://localhost:18080/actuator/health) |
| 消息队列 | [RabbitMQ 管理台](http://localhost:15672) |
| 监控 | [Prometheus](http://localhost:9090) · [Grafana](http://localhost:13000) |

如果页面无法访问或接口返回 502，先检查容器状态和后端日志。

```bash
docker compose ps
docker compose logs backend --tail 100
```

</details>

## 页面截图

以下截图来自全新部署的演示环境。点击图片可查看原图。截图浏览器使用 UTC，场次时间会随浏览器时区变化。

| 活动详情 · 查看购票须知与场次 | 选座购票 · 查看票价与已选座位 |
| --- | --- |
| [![原创话剧《末班渡轮》的两个场次](docs/images/event-detail.png)](docs/images/event-detail.png) | [![星光电台录制现场，已选 B-02 和 B-03](docs/images/seat-selection.png)](docs/images/seat-selection.png) |

<details>
<summary>主办方工作台 · 编写活动草稿、查询已发布活动</summary>

![主办方活动编辑表单和运营列表](docs/images/organizer-dashboard.png)

</details>

<details>
<summary>管理员工作台 · 管理场馆和座位模板</summary>

![管理员新建场馆表单和六个演示场馆的座位布局入口](docs/images/admin-dashboard.png)

</details>

## 系统架构

前端采用 Vue 3、TypeScript 和 Element Plus，由 Nginx 代理 `/api` 请求。后端采用 Java 21 和 Spring Boot 3.5，以 Spring Security 和 JWT 控制角色权限，使用 JPA、JdbcTemplate 访问 MySQL 8.4，Flyway 管理数据库迁移。


```mermaid
flowchart LR
    Browser[Vue 3 用户端 / 运营端] -->|JWT + REST| API[Spring Boot 模块化单体]
    API --> Account[账户与权限]
    API --> Event[活动 / 场次 / 票档]
    API --> Order[库存 / 订单 / 支付]
    API --> Ticket[电子票 / 核销]
    Account & Event & Order & Ticket --> MySQL[(MySQL<br/>最终事实来源)]
    Order -->|Lua 预锁 / 限流 / 缓存| Redis[(Redis)]
    Order -->|事务内写 Outbox| Outbox[(Outbox)]
    Outbox -->|可靠投递| RabbitMQ[(RabbitMQ)]
    API -->|Micrometer| Prometheus[Prometheus]
    Prometheus --> Grafana[Grafana]
```

账户、活动、库存、订单和票务按包划分，运行在同一个后端进程中。库存变更、订单和 Outbox 消息可以在同一个数据库事务内提交。

## 核心下单时序

```mermaid
sequenceDiagram
    actor User as 用户
    participant API as Order API
    participant Redis as Redis Lua
    participant DB as MySQL
    participant Outbox as Outbox/RabbitMQ
    User->>API: POST /api/orders + Idempotency-Key
    API->>DB: 查询幂等记录与用户限购数量
    API->>Redis: 可选 Lua 预锁（默认关闭）
    Redis-->>API: 预锁成功/已被占用
    API->>DB: 条件更新 AVAILABLE → LOCKED
    API->>DB: 创建订单、订单项、幂等记录和 Outbox
    DB-->>API: 同一事务提交
    API-->>User: 201 Created / 409 Conflict
    Outbox-->>API: 延迟关单消息
    API->>DB: 超时订单关闭并释放库存
```

订单创建后，RabbitMQ 延迟消息触发超时检查。支付成功后系统生成电子票。取消订单、超时或整单退款时，系统按订单状态释放库存。

## 核心难点与实现

| 难点 | 实现 | 验证方式 |
|---|---|---|
| 并发超卖 | 可选 Redis Lua 预锁，MySQL 条件更新和唯一约束最终兜底 | 100 线程争同一座位 + SQL 全库断言 |
| 拆单绕过限购 | 事务内统计待支付/已支付票数，结合场次级互斥更新 | 同一用户并发创建订单测试 |
| 重复请求和回调 | 幂等键唯一约束、状态机校验、冲突后回读既有结果 | 并发幂等下单、支付回调、退款和核销测试 |
| 消息可靠性 | 业务事务写 Outbox，原子抢占发布，失败重试、死信落库与人工重放 | RabbitMQ 中断恢复测试 |
| Redis 可用性 | 活动冷缓存回源 MySQL；1 秒超时后缓存、限流和预锁自动降级 | 真实 Redis 停机与冷/热缓存 Testcontainers 测试 |
| 多角色运营闭环 | 用户、主办方、管理员、检票员四类权限和审计日志 | Testcontainers 端到端流程测试 |
| 故障定位 | Problem Details 携带 requestId，Prometheus 指标和预置 Grafana 看板 | 集成测试与 Docker 冒烟验证 |

## 压测结果

[高并发下单优化与库存一致性验证](docs/04-inventory.md)记录了同一 MySQL 路径的代码优化前后对比。300 并发、每轮 1,000 次请求争抢 100 座时，UPDATE 语句数中位数从 1,000 降至 106。单座争抢的 P95 延迟增加了 30.2%，报告附逐轮数据和复测步骤。

[仓库记录的库存压测](docs/03-performance-report.md)使用 4 vCPU、8 GB 内存和 300 并发。每种库存规模分别测试 MySQL 条件更新和 Redis 预锁两条路径，每轮 1,000 次请求，重复三轮取中位数。18 轮测试均未出现重复售座或超卖。

| 场景 | MySQL 成功 / 冲突吞吐 | Redis + MySQL 成功 / 冲突吞吐 | `201 / 409` | 结论 |
|---|---:|---:|---:|---|
| 1 个座位 | 0.15 / 150.53 req/s | 0.14 / 139.62 req/s | 1 / 999 | 总吞吐几乎全是冲突拒绝，不能代表成功交易能力 |
| 100 个座位 | 21.38 / 192.38 req/s | 19.39 / 174.50 req/s | 100 / 900 | Redis 成功吞吐约低 9.3% |
| 1000 个分散座位 | 214.34 / 0 req/s | 193.80 / 0 req/s | 1000 / 0 | Redis 成功吞吐约低 9.6% |

单座位场景只有一次下单成功，其余 999 次均返回冲突。评估售票能力时，应单独看成功吞吐量。基于这组结果，项目默认使用 MySQL 条件更新，可用 `STARTICKET_REDIS_PRELOCK_ENABLED=true` 开启预锁进行对照测试。

<details>
<summary>复现库存与活动详情压测（PowerShell 7）</summary>

在独立压测环境执行，默认使用端口 `18081`。活动详情命令中的 `1` 是活动 ID。

```powershell
./load/Prepare-Sustained.ps1
./load/Run-Sustained.ps1
java load/OrderRace.java --event-details http://localhost:18081 1 500 10 30 load/results/event-details-c500-r1.json
```

</details>

## 测试与验证

以下命令分别从仓库根目录执行。后端使用 JDK 21 和 Maven 3.9+，前端使用 Node.js 22。集成测试通过 Testcontainers 启动 MySQL、Redis 和 RabbitMQ，需要 Docker。

| 验证内容 | 命令 |
| --- | --- |
| 16 项 H2 测试，覆盖权限、活动、场馆、订单和演示数据 | `mvn -f backend/pom.xml test` |
| 在默认测试基础上增加 12 项真实依赖集成测试 | `mvn -f backend/pom.xml verify -Pintegration` |
| 前端类型检查和生产构建 | `npm --prefix frontend ci && npm --prefix frontend run build` |
| 压测工具自检 | `java load/OrderRace.java --self-test` |

**浏览器端到端测试**会创建订单、模拟支付并生成电子票。请在独立演示环境中启动 Compose，再执行以下命令。

```bash
cd frontend
npm ci
npx playwright install chromium
npm run test:e2e
```

[GitHub Actions](https://github.com/fansanshenmi/starticket/actions/workflows/ci.yml) 在推送和拉取请求时运行后端验证、前端构建及浏览器测试。

## 项目文档

- [需求规格](docs/01-requirements.md) · 角色权限、业务规则与验收条件
- [架构方案](docs/02-architecture.md) · 服务边界、数据模型与交易流程
- [性能测试报告](docs/03-performance-report.md) · 资源配置、复现步骤和 SQL 断言
- [问题反馈](https://github.com/fansanshenmi/starticket/issues) · [版本发布](https://github.com/fansanshenmi/starticket/releases)
