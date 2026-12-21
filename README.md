# envoy-bench

在 AWS EC2 上对比不同机型运行 Envoy L7 代理的性能（吞吐、延迟、CPU 效率、性价比）。

| 文件 | 作用 |
|---|---|
| `envoy_benchmark.sh` | 压测主脚本：创建实例、安装配置、sweep / fixed / smoke / batch、teardown |
| `envoy_full_run.sh` | 一键正式测试：预检 → provision → smoke → batch → 查价格 → 出报告 → teardown |
| `envoy_bench_report.py` | 解析 `results/`，生成 HTML 对比报告和 xlsx 明细 |

## 1. 测试拓扑

```
[Nighthawk LoadGen] ──> [Envoy SUT] ──> [nginx-1, nginx-2]
```

- 4 台实例都由脚本创建，放在同一个 cluster 放置组，压测流量走私网 IP。
- 只有 SUT 会换机型。LoadGen 和 nginx 全程固定，保证各 SUT 机型的测试条件一致。
- provision 前会按实际顺序试开 LoadGen、nginx 和每个 SUT 机型，确认它们能放进同一个放置组，放不下就换 AZ。

### 各角色配置

| 角色 | 配置 |
|---|---|
| nginx（upstream） | 静态文件 `/1k`、`/10k`、`/100k`（随机内容）；长连接（`keepalive_requests 1000000`），关闭 access log |
| Envoy（SUT） | Docker 镜像 `envoyproxy/envoy:v1.32.13`（多架构，同一版本）；明文 listener `:10000`，TLS listener `:10443`（自签 ECDSA P-256 证书，TLS 1.2+，ALPN `h2,http/1.1`）；下游 codec 自动识别 h1/h2，h2 `max_concurrent_streams 1024`；回源固定 HTTP/1.1，两台 nginx 轮询；熔断阈值放到很大，不配置重试 |
| Nighthawk（LoadGen） | Docker 镜像 `envoyproxy/nighthawk-dev:latest`，开环压测（按固定 RPS 发请求）；worker 数等于 LoadGen vCPU 数，总 RPS、总连接数、总并发请求上限平分到每个 worker |

三台机器都做了相同的内核调优（`somaxconn`、端口范围、`tcp_tw_reuse`、文件句柄上限等）。

## 2. 测试矩阵

每个 SUT 机型在以下维度的组合上测试：

| 维度 | 取值 | 变量 |
|---|---|---|
| Envoy worker 数（`--concurrency`） | 默认按 SUT vCPU 自动生成 `1 2 4 … vCPU` | `ENVOY_CONCURRENCY_LIST` |
| 下游协议 | `h1`、`h2` | `PROTOCOLS` |
| TLS | `plain`（明文）、`tls`（Envoy 终结 TLS） | `TLS_MODES` |
| 响应大小 | `1k`、`10k`、`100k` | `PAYLOADS` |

- sweep 跑全部组合：worker 数 × 协议 × TLS × 响应大小。
- fixed 只用最大的 worker 数：协议 × TLS × 响应大小。

## 3. 测试场景

### 3.1 吞吐上限（sweep）

对每个组合：

1. 以 `RPS_START` 预热 `WARMUP` 秒，结果丢弃。
2. 从 `RPS_START` 开始，每档增加 `RPS_STEP`，每档压 `SWEEP_STEP_SECS` 秒，最高到 `RPS_MAX`。
3. 某一档出现以下任一情况就停止：
   - p99 延迟超过 `SLO_P99_MS`
   - 实际 RPS 低于目标的 95%
   - 出现非 2xx 响应
4. 停止前的最后一档记为 **Max RPS@SLO**。
5. 用 Max RPS@SLO 再跑一轮，这一轮采集 4 台机器的资源数据和 Envoy 统计（见第 5 节）。

### 3.2 固定负载（fixed）

所有机型使用同一个 `FIXED_RPS`，比较同样负载下的延迟和 CPU 消耗：

1. 预热 `WARMUP` 秒。
2. 每个组合重复 `REPEAT` 次，每次 `DURATION` 秒，间隔 10 秒，每次都采集资源数据。
3. 实际 RPS、p50、p99、p999 取各次的中位数。

`FIXED_RPS` 应低于最弱机型的饱和点，否则延迟数据没有可比性。报告会列出实际 RPS 不到目标 95% 的测试点。

### 3.3 冒烟测试（smoke）

用缩小的参数验证全流程，约 10 分钟：worker 数 2，h1，明文和 TLS 各一组，1k 响应；sweep 5000→20000 RPS，步长 5000，每档 20 秒；fixed 5000 RPS × 30 秒 × 1 次。

跑完后自动检查以下各项，并输出 PASS/FAIL：
- meta.txt 已生成
- 各场景 Max RPS@SLO > 0
- 固定负载实际 RPS 达到目标的 95%
- Nighthawk JSON 能解析出 2xx
- 4 台机器都采集到 dool 数据
- TLS 场景跑通
- Envoy 没有 overflow / 5xx / 连接失败
- 两台 nginx 都收到了请求

smoke 结果目录带 `_smoke` 后缀，不进入对比报告。

### 3.4 多机型对比（batch）

按 `SUT_TYPES` 的顺序逐个替换 SUT，每个机型跑完 sweep 和 fixed，LoadGen 和 nginx 不动。某个机型失败不影响后续机型。列表里第一个机型是报告的基线。

## 4. 默认参数

`envoy_benchmark.sh` 单独运行时的默认值，以及 `envoy_full_run.sh` 正式测试时覆盖后的值：

| 参数 | `envoy_benchmark.sh` | `envoy_full_run.sh` |
|---|---|---|
| SUT 机型 | `c8g.2xlarge` | `c7i.2xlarge c8i.2xlarge c8g.2xlarge c9g.2xlarge`（基线 c7i） |
| LoadGen 机型 | `c7i.4xlarge` | `c7i.8xlarge` |
| nginx 机型 × 数量 | `c7i.2xlarge` × 2 | `c7i.4xlarge` × 2 |
| Envoy worker 数 | `1 2 4 … vCPU` | `1 2 4 8` |
| 协议 / TLS | `h1 h2` / `plain tls` | 同左 |
| 响应大小 | `1k 10k 100k` | `1k`（2xlarge 网络基准带宽只有 3.1~4.25 Gbps，大报文会先受网卡限制） |
| 总连接数 | 64 | 512 |
| 总并发请求上限 | 1000 | 1000 |
| sweep SLO（p99） | 10 ms | 10 ms（1/2/5 ms 各档由报告从 sweep 数据重新计算） |
| sweep RPS 范围 / 步长 | 10000 → 500000 / 10000 | 10000 → 300000 / 10000 |
| sweep 每档时长 | 60 s | 30 s |
| 预热 | 30 s | 20 s |
| fixed RPS × 时长 × 次数 | 30000 × 120 s × 3 | 30000 × 120 s × 3 |

按 `envoy_full_run.sh` 的默认值，每个机型共 16 个 sweep 场景（4 种 worker 数 × 2 × 2 × 1）和 4 个 fixed 场景。所有参数都可以用同名环境变量覆盖。

## 5. 采集数据

每个测试点（sweep 的 Max RPS@SLO 那一轮、fixed 的每一次）都会采集：

| 数据 | 来源 | 用途 |
|---|---|---|
| RPS、p50 / p99 / p999 延迟、2xx 和错误数 | Nighthawk JSON | 主要结果 |
| CPU（usr / sys）、内存、网络 bytes 和包数、磁盘 | 4 台机器上的 dool（1 秒间隔） | CPU 效率、瓶颈判断 |
| ENA `*allowance_exceeded` 增量 | `ethtool -S`（测试前后各一次） | 判断是否受实例网络带宽 / PPS 限制 |
| overflow、5xx、上游连接失败、TLS 握手 | Envoy admin `/stats`（每轮前清零） | 判断 Envoy 是否出错 |
| 两台 nginx 各自的请求数 | Envoy admin `/clusters` | 判断负载是否均衡 |
| 机型、架构、vCPU、内核、镜像 digest、测试参数 | `meta.txt` | 记录测试环境 |

## 6. 报告指标

`envoy_bench_report.py` 对每个机型输出以下指标，并计算与基线的比值：

| 章节 | 指标 |
|---|---|
| 吞吐上限 | Max RPS@SLO；饱和吞吐（sweep 中实际达到的最大 RPS，没压到饱和的标 `*`）；p99 ≤ 1 / 2 / 5 ms 时的最大 RPS |
| worker 扩展性 | 各 worker 数下的 Max RPS@SLO 曲线；扩展效率（1.0 为线性扩展） |
| CPU 效率 | 每请求 CPU 时间（µs）；每个实际使用的 vCPU 承载的 RPS；sys 占 CPU 的比例 |
| 性价比 | 每美元/小时承载的 RPS（On-Demand 价格，`envoy_full_run.sh` 自动查询） |
| 固定负载 | p50 / p99 / p999 延迟、Envoy CPU、每请求 CPU 时间 |
| 有效性检查 | nginx CPU > 60%、LoadGen CPU > 80%、ENA allowance_exceeded 增加、Envoy overflow/5xx > 0、两台 nginx 请求量相差 > 10%。命中任意一项，说明瓶颈可能不在 Envoy |

## 7. 快速开始

```bash
# 一键正式测试（建议在 screen 里运行）
./envoy_full_run.sh

# 或分步执行
export KEY_NAME=<密钥对名> SSH_KEY=~/.ssh/<私钥>.pem
./envoy_benchmark.sh provision && ./envoy_benchmark.sh smoke
SUT_TYPES="c7i.2xlarge c8g.2xlarge" ./envoy_benchmark.sh remote batch
./envoy_benchmark.sh fetch && ./envoy_benchmark.sh teardown
```

完整的子命令说明见 `envoy_benchmark.sh` 文件头部的注释。
