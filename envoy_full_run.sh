#!/usr/bin/env bash
# =============================================================================
# Envoy 多机型正式压测：一键执行（在控制机上运行一次即可）
#
# 流程：预检 → provision（先做放置组容量检查选 AZ，再建 4 台：LoadGen + SUT + nginx×2）→ smoke → batch（依次替换 SUT 跑完所有机型）
#       → 汇总本次结果 → 自动查 On-Demand 价格 → 生成对比报告 → 打包 → teardown
#
# 用法（建议放在 screen 里跑，SSH 断开不影响）：
#   cd /root/yuanquan
#   screen -R ttt -L
#   ./envoy_full_run.sh
#   # Ctrl-a d 退出 screen；回来看进度：screen -R ttt  或  tail -f /root/yuanquan/full_run_*.log
#
# 依赖（与本脚本放在同一目录）：
#   envoy_benchmark.sh        压测主脚本（provision / smoke / batch / teardown）
#   envoy_bench_report.py     报告脚本（需要含饱和吞吐 / 多档 SLO 的版本）
#   .venv/                    报告用的 Python 虚拟环境（pandas matplotlib openpyxl），没有会自动创建
#
# 可覆盖的环境变量见下方「配置区」，例如：
#   SUT_TYPES="c7i.2xlarge c8g.2xlarge" PAYLOADS=1k ./envoy_full_run.sh
#   AUTO_TEARDOWN=0 ./envoy_full_run.sh        # 跑完保留实例（默认会 teardown）
# =============================================================================
set -uo pipefail
cd "$(dirname "$0")"
WORK_DIR="$(pwd)"
TS="$(date +%Y%m%d_%H%M%S)"
LOG="${WORK_DIR}/full_run_${TS}.log"
exec > >(tee -a "$LOG") 2>&1

# ----------------------------- 配置区 ----------------------------------------
export KEY_NAME="${KEY_NAME:-ericyq-global}"
export SSH_KEY="${SSH_KEY:-$HOME/.ssh/ericyq-global.pem}"

SUT_TYPES="${SUT_TYPES:-c7i.2xlarge c8i.2xlarge c8g.2xlarge c9g.2xlarge}"   # 第一个作为报告基线
BASELINE="${BASELINE:-$(awk '{print $1}' <<<"$SUT_TYPES")}"
# 4 个 SUT 的上限可能到 15 万 RPS 以上，10KB 报文时流量约 10 Gbps：
# LoadGen 和 nginx 都比 probe 时大一档，避免压测端 / upstream 的网络基准带宽先成为瓶颈
export LOADGEN_TYPE="${LOADGEN_TYPE:-c7i.8xlarge}"
export NGINX_TYPE="${NGINX_TYPE:-c7i.4xlarge}"

# 测试矩阵：4 种 worker × 2 协议 × 2 TLS × 2 报文 = 每机型 32 个 sweep 场景 + 8 个 fixed 场景
export ENVOY_CONCURRENCY_LIST="${ENVOY_CONCURRENCY_LIST:-1 2 4 8}"
export PROTOCOLS="${PROTOCOLS:-h1 h2}"
export TLS_MODES="${TLS_MODES:-plain tls}"
export PAYLOADS="${PAYLOADS:-1k}"               # 2xlarge 网络 baseline 只有 3.1~4.25 Gbps，5KB 以上会先撞网卡，默认只测 1KB
export CONNECTIONS="${CONNECTIONS:-512}"
# sweep：SLO 放宽到 10ms，让 sweep 一直压到饱和；1/2/5ms 各档由报告脚本从 sweep.txt 重新计算
export SLO_P99_MS="${SLO_P99_MS:-10}"
export RPS_START="${RPS_START:-10000}"
export RPS_STEP="${RPS_STEP:-10000}"
export RPS_MAX="${RPS_MAX:-300000}"
export SWEEP_STEP_SECS="${SWEEP_STEP_SECS:-30}"
export WARMUP="${WARMUP:-20}"
# fixed：所有机型同一负载。30k 低于 c7i 在 TLS / h2 / 10k 场景下的预估饱和点
export FIXED_RPS="${FIXED_RPS:-30000}"
export DURATION="${DURATION:-120}"
export REPEAT="${REPEAT:-3}"
unset SMOKE RESULT_ROOT SUT_LABEL 2>/dev/null || true

RUN_SMOKE="${RUN_SMOKE:-1}"
AUTO_TEARDOWN="${AUTO_TEARDOWN:-1}"
REPORT_SLOS="${REPORT_SLOS:-1,2,5}"
# -----------------------------------------------------------------------------

log()  { echo -e "\033[1;36m[$(date '+%F %T')] [full-run]\033[0m $*"; }
warn() { echo -e "\033[1;33m[$(date '+%F %T')] [full-run][WARN]\033[0m $*"; }
die()  { echo -e "\033[1;31m[$(date '+%F %T')] [full-run][ERR]\033[0m $*"; exit 1; }
STAGE="init"
on_exit() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    warn "在阶段「${STAGE}」异常退出 (rc=$rc)。实例没有自动删除，方便排查；处理完请手动执行 ./envoy_benchmark.sh teardown"
    warn "日志: $LOG"
  fi
}
trap on_exit EXIT

imds() {
  local t; t=$(curl -s -m2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')
  curl -sf -m2 -H "X-aws-ec2-metadata-token: $t" "http://169.254.169.254/latest/meta-data/$1"
}

# =============================================================================
# 0. 预检
# =============================================================================
STAGE="预检"
log "========== 0. 预检 =========="
[[ -x ./envoy_benchmark.sh ]] || die "当前目录没有可执行的 envoy_benchmark.sh"
[[ -f ./envoy_bench_report.py ]] || die "当前目录没有 envoy_bench_report.py"
bash -n ./envoy_benchmark.sh || die "envoy_benchmark.sh 语法检查失败"
grep -q "sat_rps" ./envoy_bench_report.py || die "envoy_bench_report.py 版本太旧（没有饱和吞吐），请换成最新版"
for sub in provision smoke batch teardown; do
  grep -qE "^\s*${sub}\)" ./envoy_benchmark.sh || die "envoy_benchmark.sh 不支持子命令 ${sub}"
done
# 防止误用旧版压测脚本（旧版 provision 会静默退出、Nighthawk 入口错误、dool freespace 不加载）
grep -q -- "--entrypoint nighthawk_client" ./envoy_benchmark.sh \
  && grep -q -- "--freespace / " ./envoy_benchmark.sh \
  && grep -q "4 台实例都会分配公网 IP" ./envoy_benchmark.sh \
  || die "envoy_benchmark.sh 不是 v21 或更新版本（缺少 Nighthawk 入口 / freespace / provision 修复）"
grep -q "select_placement" ./envoy_benchmark.sh \
  || die "envoy_benchmark.sh 没有放置组容量检查（select_placement），请换成 OneDrive 里的「v22_放置组容量检查」版本"
log "envoy_benchmark.sh 版本检查通过（v22+，含放置组容量检查）"
[[ -f "$SSH_KEY" ]] || die "私钥不存在: $SSH_KEY"

aws sts get-caller-identity --query Account --output text >/dev/null 2>&1 \
  || die "aws cli 不可用（之前 pip 冲突导致 dateutil 丢失？）。修复：pip3 uninstall -y python-dateutil; dnf reinstall -y python3-dateutil"
REGION=$(imds placement/region) || die "读取不到 IMDS，控制机需要是 EC2 实例"
AZ=$(imds placement/availability-zone)
export AWS_DEFAULT_REGION="$REGION"
log "账号 $(aws sts get-caller-identity --query Account --output text)  region=${REGION}  az=${AZ}"

if [[ -f ./envoy_bench.state ]]; then
  if aws ec2 describe-instances --filters Name=tag:Project,Values=envoy-bench \
       Name=instance-state-name,Values=pending,running,stopping,stopped \
       --query 'Reservations[].Instances[].InstanceId' --output text | grep -q .; then
    die "还有上一轮的 envoy-bench 实例在运行，请先 ./envoy_benchmark.sh teardown"
  fi
  mv ./envoy_bench.state "./envoy_bench.state.old_${TS}"
  warn "发现残留的 envoy_bench.state（实例已不存在），已改名为 envoy_bench.state.old_${TS}"
fi

# 机型在当前 Region 是否提供（具体 AZ 和放置组由 provision 的放置组容量检查来选）
OK_TYPES=()
for t in $SUT_TYPES $LOADGEN_TYPE $NGINX_TYPE; do
  if aws ec2 describe-instance-type-offerings --location-type region \
       --filters Name=location,Values="$REGION" Name=instance-type,Values="$t" \
       --query 'InstanceTypeOfferings[0].InstanceType' --output text 2>/dev/null | grep -q "$t"; then
    log "机型可用: $t (${REGION})"
    if [[ " $SUT_TYPES " == *" $t "* ]]; then OK_TYPES+=("$t"); fi
  else
    if [[ " $SUT_TYPES " == *" $t "* ]]; then warn "SUT 机型 $t 在 ${REGION} 不提供，跳过"
    else die "LoadGen/nginx 机型 $t 在 ${REGION} 不提供，请换机型"; fi
  fi
done
[[ ${#OK_TYPES[@]} -ge 1 ]] || die "没有可用的 SUT 机型"
SUT_TYPES="${OK_TYPES[*]}"
if [[ " $SUT_TYPES " != *" $BASELINE "* ]]; then warn "基线 $BASELINE 不可用，改用 ${OK_TYPES[0]}"; BASELINE="${OK_TYPES[0]}"; fi
export SUT_TYPES
log "AZ / 放置组：provision 会先检查控制机所在 AZ（${AZ}），放不下 LoadGen + nginx + 全部 SUT 机型时，换同 VPC 的其他 AZ"

# 报告用的 venv
if [[ ! -x .venv/bin/python ]] || ! .venv/bin/python -c 'import pandas, matplotlib, openpyxl' 2>/dev/null; then
  log "创建报告用的 venv（不改动系统 Python）"
  python3 -m venv .venv && .venv/bin/pip install -q pandas matplotlib openpyxl || die "venv 依赖安装失败"
fi

# 时间估算（粗略）
n_sweep=$(( $(wc -w <<<"$ENVOY_CONCURRENCY_LIST") * $(wc -w <<<"$PROTOCOLS") * $(wc -w <<<"$TLS_MODES") * $(wc -w <<<"$PAYLOADS") ))
n_fixed=$(( $(wc -w <<<"$PROTOCOLS") * $(wc -w <<<"$TLS_MODES") * $(wc -w <<<"$PAYLOADS") ))
per_type_min=$(( (n_sweep * 280 + n_fixed * (REPEAT * (DURATION + 15) + WARMUP) + 360) / 60 ))
total_h=$(awk -v m="$per_type_min" -v n="${#OK_TYPES[@]}" 'BEGIN{printf "%.1f", m*n/60 + 0.4}')
log "机型: ${SUT_TYPES}（基线 ${BASELINE}）"
log "每机型 ${n_sweep} 个 sweep + ${n_fixed} 个 fixed，预计每机型约 ${per_type_min} 分钟，总计约 ${total_h} 小时"
log "LoadGen=${LOADGEN_TYPE} nginx=${NGINX_TYPE}×2 concurrency=[${ENVOY_CONCURRENCY_LIST}] proto=[${PROTOCOLS}] tls=[${TLS_MODES}] payload=[${PAYLOADS}]"
log "sweep ${RPS_START}..${RPS_MAX} 步长 ${RPS_STEP}，每档 ${SWEEP_STEP_SECS}s；fixed ${FIXED_RPS} RPS × ${DURATION}s × ${REPEAT} 次"
log "日志: ${LOG}"

mkdir -p results
ls -1 results > "/tmp/envoy_full_run_before_${TS}.txt"
START_EPOCH=$(date +%s)

# =============================================================================
# 1. provision（SUT 先用第一个机型，batch 会跳过对它的 swap）
# =============================================================================
STAGE="provision"
log "========== 1. provision =========="
SUT_TYPE="${OK_TYPES[0]}" ./envoy_benchmark.sh provision || die "provision 失败"

# =============================================================================
# 2. smoke：先用小参数验证全流程（约 6 分钟）
# =============================================================================
if [[ "$RUN_SMOKE" == 1 ]]; then
  STAGE="smoke"
  log "========== 2. smoke =========="
  ( unset ENVOY_CONCURRENCY_LIST PROTOCOLS TLS_MODES PAYLOADS RPS_START RPS_STEP RPS_MAX FIXED_RPS DURATION REPEAT WARMUP SWEEP_STEP_SECS
    ./envoy_benchmark.sh smoke ) || die "smoke 没通过，正式测试不启动。实例保留，请先排查"
fi

# =============================================================================
# 3. batch：依次替换 SUT，每个机型跑 sweep + fixed
# =============================================================================
STAGE="batch"
log "========== 3. batch: ${SUT_TYPES} =========="
if ./envoy_benchmark.sh batch; then
  log "batch 全部机型完成"
  BATCH_OK=1
else
  warn "batch 有机型失败，继续用已完成的机型出报告（详见 batch.log）"
  BATCH_OK=0
fi
ELAPSED_H=$(awk -v s="$START_EPOCH" -v e="$(date +%s)" 'BEGIN{printf "%.1f", (e-s)/3600}')

# =============================================================================
# 4. 汇总本次结果（只收本轮新生成的正式结果，排除旧 probe / smoke）
# =============================================================================
STAGE="汇总结果"
log "========== 4. 汇总结果 =========="
RUN_DIR="${WORK_DIR}/results/formal_${TS}"
mkdir -p "$RUN_DIR"
n_runs=0
while read -r d; do
  [[ -z "$d" || "$d" == formal_* || "$d" == *_smoke* || "$d" == report* ]] && continue
  [[ -d "results/$d" ]] || continue
  [[ -f "results/$d/max_rps_at_slo.csv" || -f "results/$d/fixed_load.csv" ]] || continue
  ln -sfn "${WORK_DIR}/results/$d" "${RUN_DIR}/$d"; n_runs=$((n_runs+1))
  log "  纳入: $d"
done < <(comm -13 <(sort "/tmp/envoy_full_run_before_${TS}.txt") <(ls -1 results | sort))
[[ $n_runs -ge 1 ]] || die "本轮没有生成任何正式结果目录"
cp -f batch.log "${RUN_DIR}/" 2>/dev/null || true

# =============================================================================
# 5. 查 On-Demand 价格（Linux / Shared / 当前 Region），用于性价比
# =============================================================================
STAGE="查询价格"
log "========== 5. 查询 On-Demand 价格 =========="
LOCATION=$(aws ssm get-parameter --name "/aws/service/global-infrastructure/regions/${REGION}/longName" \
           --query Parameter.Value --output text 2>/dev/null || true)
PRICES="${RUN_DIR}/prices.csv"
echo "instance_type,usd_per_hour" > "$PRICES"
for t in $SUT_TYPES; do
  p=$(aws pricing get-products --region us-east-1 --service-code AmazonEC2 --output json --filters \
        "Type=TERM_MATCH,Field=instanceType,Value=$t" "Type=TERM_MATCH,Field=location,Value=${LOCATION}" \
        "Type=TERM_MATCH,Field=operatingSystem,Value=Linux" "Type=TERM_MATCH,Field=tenancy,Value=Shared" \
        "Type=TERM_MATCH,Field=preInstalledSw,Value=NA" "Type=TERM_MATCH,Field=capacitystatus,Value=Used" 2>/dev/null \
      | .venv/bin/python -c '
import json,sys
try:
    d=json.load(sys.stdin)
    for item in d.get("PriceList",[]):
        j=json.loads(item)
        for term in j["terms"]["OnDemand"].values():
            for dim in term["priceDimensions"].values():
                v=float(dim["pricePerUnit"]["USD"])
                if v>0: print(v); sys.exit()
except Exception: pass' 2>/dev/null)
  if [[ -n "$p" ]]; then echo "$t,$p" >> "$PRICES"; log "  $t  \$${p}/h  (${LOCATION})"
  else warn "  $t 查不到价格（性价比表里会标为缺失，可手动补到 $PRICES 后重跑报告）"; fi
done

# =============================================================================
# 6. 生成对比报告
# =============================================================================
STAGE="生成报告"
log "========== 6. 生成对比报告 =========="
REPORT_DIR="${RUN_DIR}/report"
PRICE_ARG=(); [[ $(wc -l < "$PRICES") -gt 1 ]] && PRICE_ARG=(--prices "$PRICES")
REPORT_OK=0
if .venv/bin/python envoy_bench_report.py "$RUN_DIR" --baseline "$BASELINE" "${PRICE_ARG[@]}" \
     --slos "$REPORT_SLOS" --out "$REPORT_DIR"; then
  REPORT_OK=1
  TARBALL="${WORK_DIR}/envoy_bench_${TS}.tar.gz"
  tar -czhf "$TARBALL" -C "${WORK_DIR}/results" "formal_${TS}" 2>/dev/null \
    && cp -f "$TARBALL" /tmp/ && chmod a+r "/tmp/$(basename "$TARBALL")"
else
  warn "报告生成失败，原始结果仍在 ${RUN_DIR}，可手动重跑："
  warn "  .venv/bin/python envoy_bench_report.py ${RUN_DIR} --baseline ${BASELINE} --prices ${PRICES} --out ${REPORT_DIR}"
fi

# =============================================================================
# 7. teardown（报告生成成功才删实例；结果都在控制机本地，删实例不影响）
# =============================================================================
STAGE="teardown"
if [[ "$AUTO_TEARDOWN" == 1 && "$REPORT_OK" == 1 ]]; then
  log "========== 7. teardown =========="
  ./envoy_benchmark.sh teardown < /dev/null || warn "teardown 失败，请手动执行 ./envoy_benchmark.sh teardown"
else
  warn "实例保留（AUTO_TEARDOWN=${AUTO_TEARDOWN} REPORT_OK=${REPORT_OK}）。测完请执行 ./envoy_benchmark.sh teardown"
fi

# =============================================================================
# 完成
# =============================================================================
STAGE="done"
log "================================================================"
log "全部完成，用时 ${ELAPSED_H} 小时；batch $([[ $BATCH_OK == 1 ]] && echo 全部成功 || echo 有失败，见 batch.log)"
log "结果目录:  ${RUN_DIR}"
[[ "$REPORT_OK" == 1 ]] && {
  log "报告:      ${REPORT_DIR}/envoy_bench_report.html"
  log "明细:      ${REPORT_DIR}/envoy_bench_summary.xlsx"
  log "打包:      /tmp/$(basename "$TARBALL")"
  log "在 Mac 上取回：scp -i ~/ericyq-global.pem ec2-user@<控制机公网IP>:/tmp/$(basename "$TARBALL") ~/Downloads/"
}
log "日志:      ${LOG}"
echo "done $(date '+%F %T') report_ok=${REPORT_OK} batch_ok=${BATCH_OK}" > "${WORK_DIR}/full_run_${TS}.DONE"
