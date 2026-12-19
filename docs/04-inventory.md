# 高并发下单优化与库存一致性验证

在 300 并发、1,000 个账号争抢 100 个座位的测试中，**MySQL 每轮 UPDATE 语句数中位数从 1,000 降到 106，减少 89.4%**。每轮两版均创建 100 笔待支付订单，另有 900 次座位冲突。优化减少了库存不足时的无效写入尝试。单座争抢的 P95 延迟反而增加了 30.2%，尾延迟仍需优化。

## 最终对比

基线为 [91c3d1d](https://github.com/fansanshenmi/starticket/tree/91c3d1d)，最终版包含占座预检和限购查询合并。下面的箭头均表示基线到最终版。每组 3 轮，每轮 1,000 个正式请求。[下载逐轮记录](../load/results/inventory-ab.jsonl) 可查看预热、状态码、错误分类及数据库断言。

| 竞争范围 | 每轮 201 / 409 | 总吞吐（请求/秒） | 成功下单（笔/秒） | P95（ms） | P99（ms） |
|---|---:|---:|---:|---:|---:|
| 1 座 | 1 / 999 | 322.63 → 415.34 | 0.32 → 0.42 | 1178.90 → 1535.40 | 1597.31 → 1839.15 |
| 100 座 | 100 / 900 | 342.53 → 424.99 | 34.25 → 42.50 | 1747.12 → 1079.89 | 1876.48 → 1616.86 |
| 1,000 座 | 1000 / 0 | 292.10 → 296.05 | 292.10 → 296.05 | 1219.23 → 1133.37 | 1707.18 → 1520.57 |

成功下单速率用整批时间计算。单座场景每轮只有一笔订单，总吞吐上升主要体现冲突处理速度。100 座场景 P95 中位数下降 38.2%，但三轮分别为 2067.78、1747.12、752.36 ms 和 2323.81、1079.89、1000.48 ms，仅第二轮改善。分散场景总吞吐差异只有 1.35%。这些短测不足以证明持续提速。

| 竞争范围 | SELECT | INSERT | UPDATE | UPDATE 变化 |
|---|---:|---:|---:|---:|
| 1 座 | 9004 → 7013 | 1003 → 12 | 1000 → 9 | −99.1% |
| 100 座 | 9301 → 7407 | 1300 → 406 | 1000 → 106 | −89.4% |
| 1,000 座 | 12001 → 11001 | 4000 → 4000 | 1000 → 1000 | 0% |

100 座场景仍有超过 100 次 UPDATE，因为多个事务可能在首笔锁座提交前通过预检。分散下单没有已占座位可以提前拒绝，合并查询使每千次成功下单少执行约 1,000 条 SELECT。

## 实验过程与正确性

1. **客户端试跑。** Windows Java 25 经宿主机端口进行分散下单时，988 次成功、12 次传输失败。该轮无法完成预定负载，未纳入统计。后续两次实验统一改用容器内 Java 21 客户端和新场次。
2. **只加占座预检。** 先跑基线，再跑 [78ae68f](https://github.com/fansanshenmi/starticket/tree/78ae68f)。单座和 100 座 UPDATE 中位数分别从 1,000 降至 10 和 107。分散场景 SELECT 仍为 12,001，总吞吐从 312.49 降至 298.37 请求/秒，促使第二步检查成功路径的重复读取。详见[第一阶段数据](../load/results/inventory-precheck.jsonl)。
3. **加入限购查询合并。** 换新场次，先跑最终版，再重跑基线。上表仅使用这次配对数据。两次实验共 36 轮正式测试、36,000 次请求，另有 10,800 次预热。正式请求中未出现 429、5xx 或传输失败，各轮订单与锁座核对均通过，未观察到重复锁座或超卖。
4. **回归。** Java 21 下运行 `mvn -B test`，16 项通过，无跳过。[交易测试](../backend/src/test/java/com/starticket/order/TransactionFlowTest.java) 覆盖可用与已占座位混选、非法座位、支付后拆单限购。另在隔离 MySQL 上验证同一用户先订 4 张 VIP，重放同一幂等键返回原订单，第 5 张 VIP 返回 409。另订 2 张低价票成功，第 7 张返回 409，最终恰有 6 个座位锁定。

## 机制与边界

[下单服务](../backend/src/main/java/com/starticket/order/OrderService.java) 在 READ COMMITTED 下先锁用户行，检查幂等键和售票时间。原版随后按票档统计所选座位，查场次已购数量，再逐档查限购。即使目标座位早已被锁，仍会尝试写入幂等记录，直到条件更新影响行数为零才回滚。

1. **复用查询拒绝已占座位。** 在原票档分组查询中同时统计总数和 `AVAILABLE` 数。先按总数检查座位归属，非法座位仍返回 400。任何票档可用数不足时整单返回 409，不再执行后续限购查询和写入。已占座与超限同时发生时，先返回座位冲突。已有幂等键仍先回读原订单。
2. **合并限购读取。** 在用户行锁内，一次查询返回该用户在当前场次待付款、已支付及退款中的票档 ID。每场限 6 张，直接用列表长度检查总量，再统计各票档出现次数。原来选中 K 种票档要查 1 + K 次，现只查 1 次。本次压测每单一座，直接验证的是 K = 1。
3. **保留并发兜底。** 两个事务可能同时读到可用。最终仍按座位 ID 升序执行 `UPDATE ... WHERE performance_id = ? AND seat_id = ? AND status = 'AVAILABLE'`，任一座位更新失败则回滚整单。冲突沿用原错误信息和锁座失败计数。无需新增缓存、索引或数据库迁移。

## 测试方法

- 在 Windows 11 的 Docker Desktop 中独立运行 [性能测试 Compose](../load/compose.perf.yml)，数据库为 `starticket_perf`。后端 Java 21，2 CPU / 2 GiB，G1，堆 512 MiB–1 GiB，HikariCP 上限 10。MySQL 8.4.13，1.25 CPU / 3 GiB。Redis、RabbitMQ 容器运行，两版均关闭应用基础设施开关和 Redis 预锁。只测 MySQL 下单路径，不包含支付、MQ 投递和生产限流。
- [Java 21 客户端](../load/OrderRace.java) 在同一 Docker 网络独立容器内直连 Spring Boot，绕过 Nginx。每轮先用 300 个专用账号预热 300 次，再用另 1,000 个账号各下单一次，每请求一个随机幂等键。300 个虚拟线程同时起步，每次响应后才领取下一次请求。每个阶段启动独立客户端 JVM，服务端每个版本启动一次。测试端与服务端共享宿主机。
- 每个场次配置 5,000 个座位。请求依次循环选择前 1、100 或 1,000 个座位，三个场景各测三轮。每轮依次测试单座、限量、分散场景。每次预热及正式请求使用不同场次，运行前检查两场次共 10,000 个可用座位。每轮完成后立即核对 HTTP 201 数、有效订单明细数、去重座位数、锁座总数和锁归属匹配数。409 表示冲突，201 只代表创建待支付订单。
- P95、P99 取每轮 1,000 次客户端 HTTP 耗时排序的第 950、990 个值，含冲突。吞吐为对应响应数除以当轮墙钟秒数。表格每列独立取三轮中位数，变化率按未换单位的中位数计算。MySQL 计数为每轮正式请求前后 `SHOW GLOBAL STATUS` 差值，包含回滚语句和少量后台查询，不等同于落盘次数。
- 每阶段使用同一数据库的独立场次，后运行的一组会看到更大的订单表和已预热的 MySQL 缓存。没有随机交叉分配，也没有估计置信区间。首轮包含明显的 JVM 预热效应。结果只适用于这一批次，不能推导生产峰值或持续吞吐。


## 如何复测

环境为 PowerShell 7.4+、Git、Docker Compose、Node.js 22。以下命令在仓库根目录的同一个 PowerShell 会话中执行。使用空目录和独立 Compose 项目，端口 18081 需空闲。不要在业务数据库上执行压测准备 SQL。无需运行会停止默认部署的旧版 Prepare-Sustained.ps1。

### 1. 生成隔离副本并启动测试服务

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$repo = (Get-Location).Path
$project = 'stinv' + [guid]::NewGuid().ToString('N').Substring(0,8)
$lab = Join-Path 'D:\Temp' $project
New-Item -ItemType Directory $lab | Out-Null
git archive -o "$lab/source.zip" HEAD backend load
Expand-Archive "$lab/source.zip" $lab
Set-Location $lab
$compose = 'load/compose.perf.yml'
(Get-Content $compose -Raw).Replace('starticket-perf',$project).Replace('18081:8080','127.0.0.1:18081:8080') |
    Set-Content $compose -Encoding utf8NoBOM
$env:COMPOSE_PROJECT_NAME=$project
$env:PERF_INFRA_ENABLED='false'
$env:PERF_REDIS_PRELOCK_ENABLED='false'
$env:PERF_DEMO_ENABLED='true'
docker compose -f $compose up -d --build backend
docker build -t "$project-driver" -f load/Dockerfile.inventory load
$base = 'http://127.0.0.1:18081'
function Wait-InventoryBackend {
    curl.exe -fs --retry 60 --retry-all-errors --retry-delay 1 "$base/actuator/health"
}
Wait-InventoryBackend
```

### 2. 生成互不重用的场次和测试账号

沿用原固定库存脚本的建表后数据，给正式对比的两组场次分配 OLD 和 NEW 标签。两组都关闭 Redis 预锁。准备数据时需等待演示账号初始化完成。

```powershell
function Invoke-InventorySql([string]$sql) {
    $sql | docker compose -f $compose exec -T mysql mysql -N -B -ustarticket -pstarticket_dev starticket_perf
}
$fixture = Get-Content load/prepare-sustained.sql -Raw
Invoke-InventorySql ($fixture.Replace("'MYSQL'","'OLD'").Replace("'REDIS'","'NEW'"))
New-Item -ItemType Directory load/.runtime | Out-Null
Invoke-InventorySql "SELECT s.id FROM st_seat s JOIN st_venue_area a ON a.id=s.area_id WHERE a.code='LOAD' ORDER BY s.id" |
    Set-Content load/.runtime/seats.txt -Encoding utf8NoBOM
@'
const fs = require('node:fs')
let next = 1
const tokens = []

async function loginWorker() {
  while (next <= 1300) {
    const i = next++
    const login = 'load' + String(i).padStart(4, '0')
    for (let attempt = 1; attempt <= 4; attempt++) {
      try {
        const r = await fetch('http://127.0.0.1:18081/api/auth/login', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ login, password: 'Password123' })
        })
        if (!r.ok) throw Error(String(r.status))
        tokens[i - 1] = (await r.json()).accessToken
        break
      } catch (e) {
        if (attempt === 4) throw e
      }
    }
  }
}

Promise.all(Array.from({ length: 12 }, loginWorker)).then(() => {
  if (new Set(tokens).size !== 1300 || tokens.includes(undefined)) throw Error('token count')
  fs.writeFileSync('load/.runtime/warmup-tokens.txt', tokens.slice(0, 300).join('\n'))
  fs.writeFileSync('load/.runtime/tokens.txt', tokens.slice(300).join('\n'))
})
'@ | node
```

### 3. 先跑最终版，再切回基线

每个版本重建后端进程。仅更换 OrderService 文件，保持客户端和场次规模一致。运行脚本会拒绝已使用的库存和已存在的结果目录。

```powershell
$env:PERF_DEMO_ENABLED='false'
function Invoke-InventoryBuild([string]$version) {
    Set-Location $lab
    docker compose -f $compose up -d --build --no-deps --force-recreate backend
    Wait-InventoryBackend
    ./load/Run-InventoryAB.ps1 $version
    Set-Location $lab
}
Invoke-InventoryBuild after
$file = 'backend/src/main/java/com/starticket/order/OrderService.java'
git -C $repo show "91c3d1d:$file" > "$lab/$file"
Invoke-InventoryBuild before
```

结果保存在隔离目录的 `load/.runtime/final-after`、`final-before`。每轮 JSON 与 checks.csv 按 run 合并为报告中的 JSONL，warmup 和 formal 分行存放。复测只生成最终对比所需的 36 个场次，数据库初始规模与本次连续两阶段实验有差异。令牌文件不得提交。确认已保存结果后，在隔离副本根目录执行 `docker compose -f load/compose.perf.yml down -v --rmi local` 和 `docker image rm "$project-driver"`，再清理该临时副本。
