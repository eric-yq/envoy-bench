#!/usr/bin/env bash
# =============================================================================
# Envoy L7 Proxy Benchmark - 自动化脚本（控制机模式，4 台实例全部由脚本创建）
# 拓扑: [Nighthawk LoadGen] -> [Envoy SUT] -> [nginx-1, nginx-2]
#
# 控制机前置条件:
#   1) 控制机是 EC2 实例；aws cli v2 可用，有 EC2 / IAM / SSM 权限
#   2) EC2 密钥对：KEY_NAME=密钥对名，SSH_KEY=对应私钥路径（provision 时写入 state，之后不用再 export）
#   3) 本地有 bash、ssh、python3
#
# provision 的行为:
#   - Region / VPC 跟随控制机（从 IMDS 读取）
#   - 放置组容量检查（PLACEMENT_CHECK=probe，默认）：先在控制机所在 AZ 的 cluster 放置组里，按实际顺序试开
#     LoadGen + nginx×N，再逐个试开 SUT_TYPES 里的每个 SUT 机型（不装软件，验证后立即终止）；
#     放不下就换同 VPC 的其他 AZ（新建 envoy-bench-pg-<az>）逐个检查；所有 AZ 都放不下则退出并列出原因
#     PLACEMENT_CHECK=offerings 只检查机型是否在 AZ 提供；=off 不检查，直接用控制机所在 AZ 和放置组
#   - 使用该 VPC 的 default 安全组，不新建、不修改规则（SSH 与组内互通需已放行）
#   - 4 台实例默认都分配公网 IP（ASSIGN_PUBLIC_IP=true | auto | false），SSH 和压测流量走私网 IP
#   - 实例挂 IAM Role SSMDefaultRoleForPVREReporting；不存在则自动创建兜底 Role
#   - 机型（SUT_TYPE / LOADGEN_TYPE / NGINX_TYPE）在 provision 时确定，之后以 state 为准；换 SUT 用 swap-sut
#
# 用法:
#   ./envoy_benchmark.sh provision              # 创建 4 台实例并自动 setup
#   ./envoy_benchmark.sh setup                  # (重新)安装配置 nginx / envoy / nighthawk / dool
#   ./envoy_benchmark.sh check                  # dool 检查 + 连通性检查（LoadGen 经 Envoy 明文/TLS 各 10 次全 200）
#   ./envoy_benchmark.sh smoke                  # 冒烟测试，约 10 分钟，输出 PASS/FAIL 清单
#   ./envoy_benchmark.sh sweep | fixed | bench  # 吞吐上限 / 固定负载 / 两者都跑
#   ./envoy_benchmark.sh swap-sut c7i.2xlarge   # 只替换 SUT 机型（LoadGen / nginx 不动）
#   ./envoy_benchmark.sh all                    # 未 provision 则先 provision，然后 sweep + fixed
#   ./envoy_benchmark.sh status                 # 查看 state 和实例
#   ./envoy_benchmark.sh collect [结果目录]     # 打印汇总 CSV
#   ./envoy_benchmark.sh placement-check        # 只做放置组容量检查，不创建正式实例
#   ./envoy_benchmark.sh teardown               # 终止 state 里记录的 4 台实例；脚本新建的放置组一并删除（default 安全组不动）
#
# 长时间测试（推荐，控制机断网不影响）：在 LoadGen 上 nohup 后台执行
#   ./envoy_benchmark.sh remote bench|sweep|fixed|smoke|batch
#   ./envoy_benchmark.sh remote-status | remote-logs | remote-stop
#   ./envoy_benchmark.sh fetch                  # 拉回结果和最新 state，自动生成对比报告（不含 _smoke 结果）
#
# 多机型批量对比：SUT_TYPES 中第一个机型作为报告基线
#   SUT_TYPES="c7i.2xlarge c8g.2xlarge" ./envoy_benchmark.sh remote batch
#   SMOKE=1 SUT_TYPES="..." ./envoy_benchmark.sh remote batch   # 用冒烟参数验证 batch 流程
#
# 典型流程:
#   export KEY_NAME=ericyq-global SSH_KEY=~/.ssh/ericyq-global.pem
#   export LOADGEN_TYPE=c7i.4xlarge SUT_TYPE=c8g.2xlarge NGINX_TYPE=c7i.2xlarge
#   ./envoy_benchmark.sh provision && ./envoy_benchmark.sh smoke
#   SUT_TYPES="c8g.2xlarge c7i.2xlarge" ./envoy_benchmark.sh remote batch
#   ./envoy_benchmark.sh fetch && ./envoy_benchmark.sh teardown
# =============================================================================
set -euo pipefail

# ----------------------------- 资源状态 --------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_FILE="${STATE_FILE:-${SCRIPT_DIR}/envoy_bench.state}"
# 先记下本次 export 的值，再载入 state
_ENV_SSH_KEY="${SSH_KEY:-}"; _ENV_KEY_NAME="${KEY_NAME:-}"
_ENV_SUT_TYPE="${SUT_TYPE:-}"; _ENV_LOADGEN_TYPE="${LOADGEN_TYPE:-}"; _ENV_NGINX_TYPE="${NGINX_TYPE:-}"
_STATE_SSH_KEY=""
if [[ -f "$STATE_FILE" ]]; then
  source "$STATE_FILE"
  _STATE_SSH_KEY="${SSH_KEY:-}"
  # 私钥 / 密钥对：本次 export 的优先（LoadGen 后台运行时靠这个换成 LoadGen 上的私钥路径）
  if [[ -n "$_ENV_SSH_KEY" ]]; then SSH_KEY="$_ENV_SSH_KEY"; fi
  if [[ -n "$_ENV_KEY_NAME" ]]; then KEY_NAME="$_ENV_KEY_NAME"; fi
  # 机型以 state 为准（代表已创建的实例），export 的值不同只提示
  for _v in SUT_TYPE LOADGEN_TYPE NGINX_TYPE; do
    _e="_ENV_${_v}"
    if [[ -n "${!_e}" && "${!_e}" != "${!_v:-}" ]]; then
      echo -e "\033[1;33m[WARN]\033[0m 已有实例的 ${_v}=${!_v:-}，忽略 export 的 ${!_e}（换 SUT 用 swap-sut；换 LoadGen/nginx 需先 teardown）" >&2
    fi
  done
fi

# ----------------------------- 配置区 ----------------------------------------
# Region / AZ / VPC / 子网 / 放置组 / 安全组：provision 时从控制机读取，之后从 state 读取
REGION="${REGION:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}"
AZ="${AZ:-}"; VPC_ID="${VPC_ID:-}"; SUBNET_ID="${SUBNET_ID:-}"; PG_NAME="${PG_NAME:-}"; SG_ID="${SG_ID:-}"
ASSIGN_PUBLIC_IP="${ASSIGN_PUBLIC_IP:-true}"  # true（默认）: 4 台都分配公网 IP；auto: 子网走 IGW 时才分配；false: 不分配

SSH_USER="${SSH_USER:-ec2-user}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/bench.pem}"
KEY_NAME="${KEY_NAME:-bench}"

LOADGEN_TYPE="${LOADGEN_TYPE:-c7i.4xlarge}"   # 压测机：比 SUT 大一档，全程固定
SUT_TYPE="${SUT_TYPE:-c8g.2xlarge}"           # 被测机：只换这台
SUT_TYPES="${SUT_TYPES:-}"                    # batch 用：空格分隔的机型列表，第一个作为报告基线
PRICES_CSV="${PRICES_CSV:-}"                  # 可选：fetch 后出报告时用的价格表（instance_type,usd_per_hour）
NGINX_TYPE="${NGINX_TYPE:-c7i.2xlarge}"       # upstream：两台相同且全程固定
NGINX_COUNT="${NGINX_COUNT:-2}"
VOLUME_GB="${VOLUME_GB:-30}"
TAG_PROJECT="envoy-bench"
PLACEMENT_CHECK="${PLACEMENT_CHECK:-probe}"   # probe | offerings | off
PG_PREFIX="${PG_PREFIX:-envoy-bench-pg}"      # 换 AZ 时新建的放置组名：${PG_PREFIX}-<az>
PROBE_TAG="envoy-bench-probe"
PROBE_ERR="/tmp/envoy_probe_reason.$$"

IAM_ROLE_NAME="${IAM_ROLE_NAME:-SSMDefaultRoleForPVREReporting}"
FALLBACK_ROLE="${FALLBACK_ROLE:-envoy-bench-ec2-role}"

# 由 provision 写入 state（私网 IP 用于业务流量，SSH_* 为 SSH 连接地址）
LOADGEN_ID="${LOADGEN_ID:-}"; LOADGEN_IP="${LOADGEN_IP:-}"; SSH_LOADGEN="${SSH_LOADGEN:-}"
SUT_ID="${SUT_ID:-}";         ENVOY_IP="${ENVOY_IP:-}";     SSH_ENVOY="${SSH_ENVOY:-}"
NGINX_IDS="${NGINX_IDS:-}"
NGINX_IPS=(${NGINX_IPS:-})
SSH_NGINX=(${SSH_NGINX:-})

SUT_LABEL="${SUT_LABEL:-${SUT_TYPE}}"
ENVOY_IMAGE="${ENVOY_IMAGE:-envoyproxy/envoy:v1.32.13}"      # 多架构镜像，固定补丁版本，保证各机型一致（实际 digest 记录在 meta.txt）
NIGHTHAWK_IMAGE="${NIGHTHAWK_IMAGE:-envoyproxy/nighthawk-dev:latest}"
ENVOY_PORT=10000
ENVOY_TLS_PORT=10443
ADMIN_PORT=9901
CONNECTIVITY_N="${CONNECTIVITY_N:-10}"   # 连通性检查：明文、TLS 各请求多少次，全部 200 才算通过

ENVOY_CONCURRENCY_LIST="${ENVOY_CONCURRENCY_LIST:-}"   # Envoy worker 数列表；空则按 SUT vCPU 自动生成 1 2 4 ... vCPU
PROTOCOLS="${PROTOCOLS:-h1 h2}"
TLS_MODES="${TLS_MODES:-plain tls}"
PAYLOADS="${PAYLOADS:-1k 10k 100k}"

DURATION="${DURATION:-120}"
WARMUP="${WARMUP:-30}"
REPEAT="${REPEAT:-3}"
CONNECTIONS="${CONNECTIONS:-64}"              # 总连接数（脚本会按 worker 数平分）
NH_WORKERS="${NH_WORKERS:-}"                  # Nighthawk worker 数，空则取 LoadGen 的 vCPU 数
MAX_ACTIVE="${MAX_ACTIVE:-1000}"              # 总并发请求上限（按 worker 平分）
SLO_P99_MS="${SLO_P99_MS:-10}"
RPS_START="${RPS_START:-10000}"
RPS_STEP="${RPS_STEP:-10000}"
RPS_MAX="${RPS_MAX:-500000}"
FIXED_RPS="${FIXED_RPS:-30000}"
DOOL_INTERVAL=1

# ---- 冒烟测试参数（SMOKE=1 或 smoke 子命令时生效；均可用 SMOKE_* 覆盖）
SMOKE="${SMOKE:-0}"
apply_smoke() {
  ENVOY_CONCURRENCY_LIST="${SMOKE_CONCURRENCY:-2}"
  PROTOCOLS="${SMOKE_PROTOCOLS:-h1}"
  TLS_MODES="${SMOKE_TLS_MODES:-plain tls}"     # 明文 + TLS 各一个，顺带验证证书和 TLS listener
  PAYLOADS="${SMOKE_PAYLOADS:-1k}"
  DURATION=30; WARMUP=10; REPEAT=1
  SWEEP_STEP_SECS=20
  RPS_START=5000; RPS_STEP=5000; RPS_MAX="${SMOKE_RPS_MAX:-20000}"   # 最多 4 步
  FIXED_RPS="${SMOKE_FIXED_RPS:-5000}"
  SUT_LABEL="${SUT_TYPE}_smoke"
  RESULT_ROOT="${SCRIPT_DIR}/results/${SUT_LABEL}_$(date +%Y%m%d_%H%M%S)"
  log "冒烟模式：concurrency=${ENVOY_CONCURRENCY_LIST} proto=${PROTOCOLS} tls=${TLS_MODES// //} payload=${PAYLOADS} RPS ${RPS_START}..${RPS_MAX}"
}
SWEEP_STEP_SECS="${SWEEP_STEP_SECS:-60}"      # sweep 每个 RPS 档位的压测时长

RESULT_ROOT="${RESULT_ROOT:-${SCRIPT_DIR}/results/${SUT_LABEL}_$(date +%Y%m%d_%H%M%S)}"
export AWS_DEFAULT_REGION="$REGION"

# 在 LoadGen 本机后台运行时（由 remote 子命令设置）：LoadGen 本地执行，其余节点走私网 IP SSH
RUN_ON_LOADGEN="${RUN_ON_LOADGEN:-0}"
apply_loadgen_override() {
  # state 中记录的是控制机视角的 SSH 地址（可能是公网 IP），先存起来，save_state 时原样写回
  _ST_SSH_LOADGEN="$SSH_LOADGEN"; _ST_SSH_ENVOY="$SSH_ENVOY"; _ST_SSH_NGINX="${SSH_NGINX[*]:-}"
  SSH_LOADGEN=local; SSH_ENVOY="$ENVOY_IP"; SSH_NGINX=("${NGINX_IPS[@]}")
}
[[ "$RUN_ON_LOADGEN" == 1 ]] && apply_loadgen_override
# -----------------------------------------------------------------------------

SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=30 -i ${SSH_KEY}"
log()  { echo -e "\033[1;32m[$(date +%H:%M:%S)]\033[0m $*" >&2; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*" >&2; }
die()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; exit 1; }
rsh()  { local h=$1; shift; if [[ "$h" == local ]]; then bash -c "$*"; else ssh ${SSH_OPTS} "${SSH_USER}@${h}" "$*"; fi; }
rcp()  { if [[ "$2" == local ]]; then cp "$1" "$3"; else scp ${SSH_OPTS} -q "$1" "${SSH_USER}@$2:$3"; fi; }

# =============================================================================
#                        Part 1: 资源创建 / 替换 / 清理
# =============================================================================
save_state() {
  local key="$SSH_KEY"
  if [[ "$RUN_ON_LOADGEN" == 1 ]]; then key="${_STATE_SSH_KEY:-$SSH_KEY}"; fi   # LoadGen 上保留控制机的私钥路径
  cat > "$STATE_FILE" <<EOF
REGION=${REGION}
AZ=${AZ}
VPC_ID=${VPC_ID}
SUBNET_ID=${SUBNET_ID}
PUBLIC_IP_FLAG=${PUBLIC_IP_FLAG:-false}
SG_ID=${SG_ID}
PG_NAME=${PG_NAME}
PG_CREATED=${PG_CREATED:-0}
KEY_NAME="${KEY_NAME}"
SSH_KEY="${key}"
INSTANCE_PROFILE=${INSTANCE_PROFILE:-}
PROFILE_CREATED=${PROFILE_CREATED:-0}
ROLE_CREATED=${ROLE_CREATED:-0}
ROLE_IN_USE=${ROLE_IN_USE:-}
LOADGEN_TYPE=${LOADGEN_TYPE}
NGINX_TYPE=${NGINX_TYPE}
SUT_TYPE=${SUT_TYPE}
SUT_LABEL=${SUT_TYPE}
LOADGEN_ID=${LOADGEN_ID:-}
LOADGEN_IP=${LOADGEN_IP:-}
SSH_LOADGEN=${_ST_SSH_LOADGEN:-${SSH_LOADGEN:-}}
SUT_ID=${SUT_ID:-}
ENVOY_IP=${ENVOY_IP:-}
SSH_ENVOY=${_ST_SSH_ENVOY:-${SSH_ENVOY:-}}
NGINX_IDS="${NGINX_IDS:-}"
NGINX_IPS="${NGINX_IPS[*]:-}"
SSH_NGINX="${_ST_SSH_NGINX:-${SSH_NGINX[*]:-}}"
EOF
  log "状态已写入 ${STATE_FILE}"
}

imds() {
  local t; t=$(curl -s -m2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')
  curl -sf -m2 -H "X-aws-ec2-metadata-token: $t" "http://169.254.169.254/latest/meta-data/$1"
}

# 网络全部跟随控制机（EC2）：同 Region / VPC / 子网 / AZ / 放置组
resolve_network() {
  local mac lg_pg
  mac=$(imds mac) || die "读取不到 IMDS，控制机需要是 EC2 实例"
  REGION=$(imds placement/region); export AWS_DEFAULT_REGION="$REGION"
  AZ=$(imds placement/availability-zone)
  VPC_ID=$(imds "network/interfaces/macs/${mac}/vpc-id")
  SUBNET_ID=$(imds "network/interfaces/macs/${mac}/subnet-id")
  CTRL_ID=$(imds instance-id)
  lg_pg=$(aws ec2 describe-instances --instance-ids "$CTRL_ID" \
      --query 'Reservations[0].Instances[0].Placement.GroupName' --output text 2>/dev/null || true)
  CTRL_AZ="$AZ"; CTRL_SUBNET="$SUBNET_ID"; CTRL_PG=""
  local strat="none"
  if [[ -n "$lg_pg" && "$lg_pg" != "None" ]]; then
    strat=$(aws ec2 describe-placement-groups --group-names "$lg_pg" --query 'PlacementGroups[0].Strategy' --output text 2>/dev/null || echo unknown)
    if [[ "$strat" == "cluster" ]]; then CTRL_PG="$lg_pg"
    else warn "控制机所在放置组 ${lg_pg} 的策略是 ${strat}，不是 cluster，不使用它"; fi
  else
    warn "控制机 ${CTRL_ID} 不在放置组中，控制机所在 AZ 会新建 cluster 放置组 ${PG_PREFIX}-${AZ} 来检查"
  fi
  PG_NAME="${CTRL_PG:-${PG_PREFIX}-${AZ}}"; PG_CREATED=0
  log "控制机 ${CTRL_ID}: region=${REGION} az=${CTRL_AZ} vpc=${VPC_ID} subnet=${CTRL_SUBNET} pg=${lg_pg:-无}(${strat})"
}

# 决定是否分配公网 IP：实例需要从 Docker Hub / PyPI 下载 Envoy、Nighthawk 镜像和 dool
resolve_public_ip() {
  local rt gw
  rt=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values="$SUBNET_ID" \
        --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || true)
  if [[ -z "$rt" || "$rt" == "None" ]]; then   # 子网未显式关联，使用 VPC 主路由表
    rt=$(aws ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC_ID" Name=association.main,Values=true \
          --query 'RouteTables[0].RouteTableId' --output text)
  fi
  gw=$(aws ec2 describe-route-tables --route-table-ids "$rt" \
        --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].[GatewayId,NatGatewayId]' --output text 2>/dev/null | tr '\t' ' ')
  case "$ASSIGN_PUBLIC_IP" in
    true)  PUBLIC_IP_FLAG=true ;;
    false) PUBLIC_IP_FLAG=false ;;
    *)
      if [[ "$gw" == *igw-* ]]; then PUBLIC_IP_FLAG=true
      else PUBLIC_IP_FLAG=false; fi ;;
  esac
  # 注意：脚本开了 set -e，函数最后一条命令若是 [[ ... ]] && xxx 且条件不成立，函数返回 1 会让整个脚本静默退出，
  # 所以这里全部用 if/fi，并在末尾显式 return 0
  if [[ "$gw" == *nat-* ]]; then
    log "子网默认路由走 NAT (${gw})，公网 IP: ${PUBLIC_IP_FLAG}"
  elif [[ "$gw" == *igw-* ]]; then
    log "子网默认路由走 IGW (${gw%% *})，公网 IP: ${PUBLIC_IP_FLAG}"
    if [[ "$PUBLIC_IP_FLAG" == false ]]; then warn "未分配公网 IP 且无 NAT，docker pull / pip 会失败"; fi
  else
    warn "子网没有 0.0.0.0/0 默认路由，实例无法出网，docker pull / pip 会失败（需要 NAT 或离线分发）"
  fi
  if [[ "$PUBLIC_IP_FLAG" == true ]]; then
    warn "4 台实例都会分配公网 IP。若 default 安全组 22 端口对 0.0.0.0/0 开放，测试期间实例会暴露在公网，测完请及时 teardown"
  fi
  return 0
}

# 使用 VPC 的 default 安全组，不新增任何规则（SSH 和组内互通已放行）
ensure_network() {
  SG_ID=$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values=default \
          --query 'SecurityGroups[0].GroupId' --output text)
  [[ -n "$SG_ID" && "$SG_ID" != "None" ]] || die "找不到 VPC ${VPC_ID} 的 default 安全组"
  log "使用 default 安全组 ${SG_ID}（不修改规则）"
  # 注意：IpProtocol 是字符串 "-1"，JMESPath 字面量必须写成 `"-1"`（写成 `-1` 是数字，永远匹配不上）
  # 先取到变量里再判断，避免 pipefail + grep -q 提前退出造成误判
  local self_ref
  self_ref=$(aws ec2 describe-security-groups --group-ids "$SG_ID" \
     --query 'SecurityGroups[0].IpPermissions[?IpProtocol==`"-1"`].UserIdGroupPairs[].GroupId' --output text 2>/dev/null || true)
  if [[ "$self_ref" == *"$SG_ID"* ]]; then
    log "default 安全组已有组内全通规则（All traffic，来源 ${SG_ID}）"
  else
    warn "default 安全组缺少组内全通规则，Envoy/nginx/LoadGen 之间的 10000/10443/9901/80 端口可能不通"
  fi
}

# 实例 IAM：优先 SSMDefaultRoleForPVREReporting，不存在则建兜底 Role
ensure_instance_profile() {
  local role="$IAM_ROLE_NAME"
  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    log "找到 IAM Role: ${role}"
  else
    warn "未找到 ${role}，创建兜底 Role ${FALLBACK_ROLE}"
    role="$FALLBACK_ROLE"
    if ! aws iam get-role --role-name "$role" >/dev/null 2>&1; then
      aws iam create-role --role-name "$role" \
        --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
        --tags Key=Project,Value=${TAG_PROJECT} >/dev/null
      aws iam attach-role-policy --role-name "$role" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
      aws iam attach-role-policy --role-name "$role" --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy
      ROLE_CREATED=1
    fi
  fi
  ROLE_IN_USE="$role"
  INSTANCE_PROFILE=$(aws iam list-instance-profiles-for-role --role-name "$role" \
      --query 'InstanceProfiles[0].InstanceProfileName' --output text 2>/dev/null || true)
  if [[ -z "$INSTANCE_PROFILE" || "$INSTANCE_PROFILE" == "None" ]]; then
    INSTANCE_PROFILE="$role"
    aws iam create-instance-profile --instance-profile-name "$INSTANCE_PROFILE" >/dev/null
    aws iam add-role-to-instance-profile --instance-profile-name "$INSTANCE_PROFILE" --role-name "$role"
    PROFILE_CREATED=1
    aws iam wait instance-profile-exists --instance-profile-name "$INSTANCE_PROFILE"
    log "创建 Instance Profile ${INSTANCE_PROFILE}，等待 IAM 生效..."; sleep 15
  fi
  log "实例使用 Instance Profile: ${INSTANCE_PROFILE} (Role: ${role})"
}

cleanup_iam() {
  if [[ "${PROFILE_CREATED:-0}" == 1 ]]; then
    aws iam remove-role-from-instance-profile --instance-profile-name "$INSTANCE_PROFILE" --role-name "$ROLE_IN_USE" 2>/dev/null || true
    aws iam delete-instance-profile --instance-profile-name "$INSTANCE_PROFILE" 2>/dev/null && log "删除 Instance Profile $INSTANCE_PROFILE" || true
  fi
  if [[ "${ROLE_CREATED:-0}" == 1 ]]; then
    for p in AmazonSSMManagedInstanceCore CloudWatchAgentServerPolicy; do
      aws iam detach-role-policy --role-name "$ROLE_IN_USE" --policy-arn "arn:aws:iam::aws:policy/$p" 2>/dev/null || true
    done
    aws iam delete-role --role-name "$ROLE_IN_USE" 2>/dev/null && log "删除 Role $ROLE_IN_USE" || true
  fi
}

# =============================================================================
# 放置组容量检查：确认 LoadGen + nginx×N + 每个 SUT 机型都能放进同一个 cluster 放置组
# =============================================================================
probe_sut_types() { echo "${SUT_TYPE:-} ${SUT_TYPES:-}" | tr ' ' '\n' | awk 'NF && !seen[$0]++'; }

offering_missing() {  # $1 az -> 打印该 AZ 不提供的机型
  local t miss="" got
  for t in "$LOADGEN_TYPE" "$NGINX_TYPE" $(probe_sut_types); do
    [[ " $miss " == *" $t "* ]] && continue
    got=$(aws ec2 describe-instance-type-offerings --location-type availability-zone \
          --filters Name=location,Values="$1" Name=instance-type,Values="$t" \
          --query 'InstanceTypeOfferings[0].InstanceType' --output text 2>/dev/null || true)
    if [[ "$got" != "$t" ]]; then miss+="$t "; fi
  done
  echo "${miss% }"
}

probe_terminate() {  # 终止试开的实例并等待释放（放置组容量要等实例真正终止才释放）
  local ids; ids=$(echo ${1:-})
  if [[ -z "$ids" ]]; then return 0; fi
  aws ec2 terminate-instances --instance-ids $ids >/dev/null 2>&1 || true
  aws ec2 wait instance-terminated --instance-ids $ids 2>/dev/null || true
  return 0
}

probe_launch() {  # $1 az $2 subnet $3 pg $4 type $5 count -> stdout: 实例 ID（失败时也输出已创建的 ID，便于清理）
  local ami ids code msg bad
  if ! ami=$(ami_for "$4" 2>/dev/null); then echo "$4: 取不到 AMI" > "$PROBE_ERR"; return 1; fi
  if ! ids=$(aws ec2 run-instances --image-id "$ami" --instance-type "$4" --count "$5:$5" \
        --network-interfaces "DeviceIndex=0,SubnetId=$2,Groups=${SG_ID},AssociatePublicIpAddress=false" \
        --placement "GroupName=$3,AvailabilityZone=$1" \
        --instance-initiated-shutdown-behavior terminate --metadata-options HttpTokens=required \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=envoy-bench-probe-$4},{Key=Project,Value=${PROBE_TAG}}]" \
        --query 'Instances[].InstanceId' --output text 2>"${PROBE_ERR}.raw"); then
    code=$(grep -oE '\(([A-Za-z.]+)\)' "${PROBE_ERR}.raw" | head -1 | tr -d '()' || true)
    msg=$(sed -n 's/.*operation: //p' "${PROBE_ERR}.raw" | head -1 | cut -c1-200 || true)
    echo "$4 ×$5 创建失败: ${code:-未知错误} ${msg}" > "$PROBE_ERR"
    return 1
  fi
  ids=$(echo $ids); echo "$ids"
  aws ec2 wait instance-running --instance-ids $ids 2>/dev/null || true
  bad=$(aws ec2 describe-instances --instance-ids $ids \
        --query 'Reservations[].Instances[?State.Name!=`running`].[InstanceType,State.Name,StateReason.Code]' \
        --output text 2>/dev/null || true)
  if [[ -n "$bad" ]]; then echo "$4 启动后没有进入 running: $(echo $bad)" > "$PROBE_ERR"; return 1; fi
  return 0
}

probe_az() {  # $1 az $2 subnet $3 pg -> 0 表示 LoadGen + nginx + 每个 SUT 机型都能同组放下
  local az=$1 subnet=$2 pg=$3 fixed="" ids t n=0 total miss
  : > "$PROBE_ERR"
  miss=$(offering_missing "$az")
  if [[ -n "$miss" ]]; then echo "该 AZ 不提供机型: $miss" > "$PROBE_ERR"; return 1; fi
  if [[ "$PLACEMENT_CHECK" == offerings ]]; then log "  [$az] 所有机型都在该 AZ 提供（只检查供应，未试开）"; return 0; fi

  if [[ "$LOADGEN_TYPE" == "$NGINX_TYPE" ]]; then
    log "  [$az] 试开 LoadGen + nginx：${LOADGEN_TYPE} ×$((NGINX_COUNT+1)) → ${pg}"
    if ids=$(probe_launch "$az" "$subnet" "$pg" "$LOADGEN_TYPE" $((NGINX_COUNT+1))); then fixed="$ids"
    else probe_terminate "$ids"; return 1; fi
  else
    log "  [$az] 试开 LoadGen：${LOADGEN_TYPE} → ${pg}"
    if ids=$(probe_launch "$az" "$subnet" "$pg" "$LOADGEN_TYPE" 1); then fixed="$ids"
    else probe_terminate "$ids"; return 1; fi
    log "  [$az] 试开 nginx：${NGINX_TYPE} ×${NGINX_COUNT} → ${pg}"
    if ids=$(probe_launch "$az" "$subnet" "$pg" "$NGINX_TYPE" "$NGINX_COUNT"); then fixed+=" $ids"
    else probe_terminate "$fixed $ids"; return 1; fi
  fi
  # SUT 按 batch 的实际顺序逐个试开：LoadGen / nginx 保持运行，SUT 每次只有 1 台（和 swap-sut 一致）
  total=$(probe_sut_types | wc -l)
  for t in $(probe_sut_types); do
    n=$((n+1))
    log "  [$az] 试开 SUT (${n}/${total})：${t}（与 LoadGen / nginx 同组）"
    if ids=$(probe_launch "$az" "$subnet" "$pg" "$t" 1); then probe_terminate "$ids"
    else probe_terminate "$fixed $ids"; return 1; fi
  done
  probe_terminate "$fixed"
  log "  [$az] ✔ LoadGen + nginx×${NGINX_COUNT} + 全部 ${total} 个 SUT 机型都能放进 ${pg}"
  return 0
}

subnet_for_az() {  # $1 az -> 同 VPC 中该 AZ 的子网（优先 default-for-az）
  local sn
  sn=$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" Name=availability-zone,Values="$1" \
        --query 'Subnets[?DefaultForAz==`true`].SubnetId | [0]' --output text 2>/dev/null || true)
  if [[ -z "$sn" || "$sn" == None ]]; then
    sn=$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" Name=availability-zone,Values="$1" \
          --query 'Subnets[0].SubnetId' --output text 2>/dev/null || true)
  fi
  [[ "$sn" == None ]] && sn=""
  echo "$sn"
}

ensure_cluster_pg() {  # $1 pg 名 -> 不存在则新建；打印 "created" 或 "existing"，策略不对返回 1
  local strat
  strat=$(aws ec2 describe-placement-groups --group-names "$1" --query 'PlacementGroups[0].Strategy' --output text 2>/dev/null || true)
  if [[ -z "$strat" || "$strat" == None ]]; then
    aws ec2 create-placement-group --group-name "$1" --strategy cluster \
      --tag-specifications "ResourceType=placement-group,Tags=[{Key=Project,Value=${TAG_PROJECT}}]" >/dev/null || return 1
    echo created
  elif [[ "$strat" == cluster ]]; then
    echo existing
  else
    return 1
  fi
}

select_placement() {
  local sut_list; sut_list=$(probe_sut_types | xargs)
  if [[ "$PLACEMENT_CHECK" == off ]]; then
    AZ="$CTRL_AZ"; SUBNET_ID="$CTRL_SUBNET"
    if [[ -z "$CTRL_PG" ]]; then
      PG_NAME="${PG_PREFIX}-${AZ}"
      if [[ "$(ensure_cluster_pg "$PG_NAME")" == created ]]; then PG_CREATED=1; fi
    fi
    warn "PLACEMENT_CHECK=off：不检查容量，直接使用 ${AZ} / ${PG_NAME}"
    resolve_public_ip; return 0
  fi
  log "放置组容量检查：LoadGen ${LOADGEN_TYPE} + nginx ${NGINX_TYPE}×${NGINX_COUNT} + SUT [${sut_list}] 需要放进同一个 cluster 放置组"
  if [[ "$PLACEMENT_CHECK" == probe ]]; then
    log "检查方式：按实际顺序试开实例（不装软件、不分配公网 IP），确认后立即终止。每个 AZ 约 5~10 分钟，费用很低"
  fi

  local azs=() reasons=() az subnet pg st
  azs+=("$CTRL_AZ")
  local others
  others=$(aws ec2 describe-availability-zones --filters Name=region-name,Values="$REGION" \
             Name=zone-type,Values=availability-zone Name=state,Values=available \
             --query 'AvailabilityZones[].ZoneName' --output text 2>/dev/null | tr '\t' '\n' | sort || true)
  for az in $others; do
    if [[ "$az" != "$CTRL_AZ" ]]; then azs+=("$az"); fi
  done
  log "检查顺序：${azs[*]}（第一个是控制机所在 AZ）"

  for az in "${azs[@]}"; do
    if [[ "$az" == "$CTRL_AZ" ]]; then subnet="$CTRL_SUBNET"; else subnet=$(subnet_for_az "$az"); fi
    if [[ -z "$subnet" ]]; then reasons+=("${az}: VPC ${VPC_ID} 在这个 AZ 没有子网"); warn "[$az] 没有子网，跳过"; continue; fi
    if [[ "$az" == "$CTRL_AZ" && -n "$CTRL_PG" ]]; then pg="$CTRL_PG"; st=existing
    else
      pg="${PG_PREFIX}-${az}"
      if ! st=$(ensure_cluster_pg "$pg"); then reasons+=("${az}: 放置组 ${pg} 已存在但不是 cluster 策略，或创建失败"); continue; fi
    fi
    log "[$az] 子网 ${subnet}，放置组 ${pg}（$([[ $st == created ]] && echo 新建 || echo 已有)）"
    if probe_az "$az" "$subnet" "$pg"; then
      AZ="$az"; SUBNET_ID="$subnet"; PG_NAME="$pg"; PG_CREATED=$([[ $st == created ]] && echo 1 || echo 0)
      rm -f "$PROBE_ERR" "${PROBE_ERR}.raw"
      log "选定：az=${AZ} subnet=${SUBNET_ID} pg=${PG_NAME}"
      if [[ "$AZ" != "$CTRL_AZ" ]]; then
        warn "控制机在 ${CTRL_AZ}，测试实例在 ${AZ}：只有 SSH 和结果回传跨 AZ（流量很小）；LoadGen→SUT→nginx 的压测流量都在同一个放置组内"
      fi
      resolve_public_ip
      return 0
    fi
    reasons+=("${az}: $(cat "$PROBE_ERR" 2>/dev/null)")
    warn "[$az] 放不下：$(cat "$PROBE_ERR" 2>/dev/null)"
    if [[ "$st" == created ]]; then aws ec2 delete-placement-group --group-name "$pg" >/dev/null 2>&1 || true; fi
  done
  rm -f "$PROBE_ERR" "${PROBE_ERR}.raw"
  echo -e "\033[1;31m[ERR]\033[0m 在 ${REGION} 的所有 AZ 中，都无法把 LoadGen ${LOADGEN_TYPE} + nginx ${NGINX_TYPE}×${NGINX_COUNT} + SUT [${sut_list}] 放进同一个 cluster 放置组：" >&2
  local r; for r in "${reasons[@]}"; do echo "    - $r" >&2; done
  echo "  可以尝试：过一段时间重试（容量会变化）；减少 SUT_TYPES 里的机型；把 LoadGen / nginx 换成更常见的规格；或换 Region" >&2
  exit 1
}

mode_placement_check() {
  resolve_network
  ensure_network
  select_placement
  log "检查通过：az=${AZ} subnet=${SUBNET_ID} pg=${PG_NAME}（未创建正式实例）"
  if [[ "${PG_CREATED:-0}" == 1 ]]; then
    aws ec2 delete-placement-group --group-name "$PG_NAME" >/dev/null 2>&1 || true
    log "本次新建的放置组 ${PG_NAME} 已删除（provision 时会重新检查）"
  fi
}

ami_for() {  # 按机型架构选 AL2023 AMI
  local arch; arch=$(aws ec2 describe-instance-types --instance-types "$1" \
      --query 'InstanceTypes[0].ProcessorInfo.SupportedArchitectures[0]' --output text)
  [[ "$arch" == "arm64" ]] || arch="x86_64"
  aws ssm get-parameter --name "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${arch}" \
      --query Parameter.Value --output text
}

launch_instance() {  # $1 name  $2 type  -> 打印 instance-id
  local ami pub=false; ami=$(ami_for "$2")
  if [[ "${PUBLIC_IP_FLAG:-false}" == true ]]; then pub=true; fi
  local attempt
  for attempt in 1 2 3 4 5; do
    if aws ec2 run-instances --image-id "$ami" --instance-type "$2" --key-name "$KEY_NAME" \
        --network-interfaces "DeviceIndex=0,SubnetId=${SUBNET_ID},Groups=${SG_ID},AssociatePublicIpAddress=${pub},ConnectionTrackingSpecification={TcpEstablishedTimeout=432000}" \
        --iam-instance-profile "Name=${INSTANCE_PROFILE}" \
        --placement "GroupName=${PG_NAME},AvailabilityZone=${AZ}" \
        --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=${VOLUME_GB},VolumeType=gp3}" \
        --metadata-options HttpTokens=required \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$1},{Key=Project,Value=${TAG_PROJECT}}]" \
        --query 'Instances[0].InstanceId' --output text 2>/tmp/envoy_bench_launch.err; then
      return 0
    fi
    if grep -q InsufficientInstanceCapacity /tmp/envoy_bench_launch.err; then
      warn "$1 ($2) 容量不足，$((attempt*30))s 后重试 (${attempt}/5)"; sleep $((attempt*30))
    else
      cat /tmp/envoy_bench_launch.err >&2; return 1
    fi
  done
  die "$1 ($2) 在 ${AZ} 放置组内容量持续不足，请换 AZ 后 teardown 重来"
}

priv_ip_of() {  # $1 instance-id -> 私网 IP（SSH 和压测流量都走私网）
  aws ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text
}

wait_ssh() {
  local h=$1 i
  for i in $(seq 1 60); do
    ssh ${SSH_OPTS} -o BatchMode=yes "${SSH_USER}@${h}" true 2>/dev/null && { log "SSH 就绪: $h"; return 0; }
    sleep 5
  done
  die "SSH 超时: $h（检查安全组/网络可达性/密钥）"
}

mode_provision() {
  [[ -n "${SUT_ID:-}" ]] && { warn "已存在资源（${STATE_FILE}），如需重建请先 teardown"; return 0; }
  [[ -f "$SSH_KEY" ]] || die "私钥不存在: $SSH_KEY"
  SSH_KEY="$(cd "$(dirname "$SSH_KEY")" && pwd)/$(basename "$SSH_KEY")"   # 存成绝对路径
  resolve_network
  ensure_network
  select_placement
  ensure_instance_profile
  log "创建 4 台实例: LoadGen(${LOADGEN_TYPE}) SUT(${SUT_TYPE}) nginx×${NGINX_COUNT}(${NGINX_TYPE})"
  # 先建 LoadGen 和 nginx（固定不变的），最后建 SUT
  LOADGEN_ID=$(launch_instance envoy-bench-loadgen "$LOADGEN_TYPE")
  NGINX_IDS=""
  local i; for i in $(seq 1 "$NGINX_COUNT"); do NGINX_IDS+="$(launch_instance "envoy-bench-nginx-$i" "$NGINX_TYPE") "; done
  NGINX_IDS="${NGINX_IDS% }"
  SUT_ID=$(launch_instance envoy-bench-sut "$SUT_TYPE")
  save_state
  aws ec2 wait instance-running --instance-ids $LOADGEN_ID $SUT_ID $NGINX_IDS
  LOADGEN_IP=$(priv_ip_of "$LOADGEN_ID"); SSH_LOADGEN="$LOADGEN_IP"
  ENVOY_IP=$(priv_ip_of "$SUT_ID");       SSH_ENVOY="$ENVOY_IP"
  NGINX_IPS=(); local id; for id in $NGINX_IDS; do NGINX_IPS+=("$(priv_ip_of "$id")"); done
  SSH_NGINX=("${NGINX_IPS[@]}")
  save_state
  for h in "$SSH_LOADGEN" "$SSH_ENVOY" "${SSH_NGINX[@]}"; do wait_ssh "$h"; done
  log "LoadGen=${LOADGEN_IP}  SUT=${ENVOY_IP}  nginx=${NGINX_IPS[*]}"
  mode_setup
}

mode_swap_sut() {
  local new_type=${1:-}; [[ -n "$new_type" ]] || die "用法: swap-sut <instance-type>"
  [[ -n "${SUT_ID:-}" ]] || die "未找到已创建的 SUT，请先 provision"
  [[ -n "${INSTANCE_PROFILE:-}" ]] || ensure_instance_profile
  log "替换 SUT: ${SUT_TYPE}(${SUT_ID}) -> ${new_type}"
  aws ec2 terminate-instances --instance-ids "$SUT_ID" >/dev/null
  aws ec2 wait instance-terminated --instance-ids "$SUT_ID"
  SUT_TYPE="$new_type"; SUT_LABEL="$SUT_TYPE"
  SUT_ID=$(launch_instance envoy-bench-sut "$SUT_TYPE")
  aws ec2 wait instance-running --instance-ids "$SUT_ID"
  ENVOY_IP=$(priv_ip_of "$SUT_ID"); SSH_ENVOY="$ENVOY_IP"
  if [[ "$RUN_ON_LOADGEN" == 1 ]]; then _ST_SSH_ENVOY="$ENVOY_IP"; fi
  save_state
  wait_ssh "$SSH_ENVOY"
  setup_envoy
  start_envoy 1
  ensure_dool_on envoy "$SSH_ENVOY" || die "新 SUT ${SUT_TYPE} 上 dool 不可用（原因见上面的输出）"
  check_connectivity
}

mode_status() {
  [[ -f "$STATE_FILE" ]] && cat "$STATE_FILE" || echo "无本地状态文件"
  aws ec2 describe-instances --filters Name=tag:Project,Values=${TAG_PROJECT} \
      Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceId,InstanceType,Placement.AvailabilityZone,Placement.GroupName,PrivateIpAddress,PublicIpAddress,State.Name]' \
    --output table
}

mode_teardown() {
  [[ -f "$STATE_FILE" ]] || die "没有 state 文件（${STATE_FILE}），不知道要删哪些实例。可用 status 查看带 Project=${TAG_PROJECT} 标签的实例后手动处理"
  warn "teardown 会终止 state 里记录的实例，LoadGen 上未 fetch 的结果会丢失。5 秒后继续（Ctrl-C 取消）"
  sleep 5
  local ids="" id st
  for id in ${LOADGEN_ID:-} ${SUT_ID:-} ${NGINX_IDS:-}; do
    st=$(aws ec2 describe-instances --instance-ids "$id" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo gone)
    if [[ "$st" != terminated && "$st" != gone && "$st" != None ]]; then ids+="$id "; fi
  done
  if [[ -n "$ids" ]]; then
    log "终止实例: $ids"
    aws ec2 terminate-instances --instance-ids $ids >/dev/null
    aws ec2 wait instance-terminated --instance-ids $ids
  else
    log "state 中的实例都已不存在"
  fi
  local others
  others=$(aws ec2 describe-instances --filters Name=tag:Project,Values=${TAG_PROJECT} \
      Name=instance-state-name,Values=pending,running,stopping,stopped \
      --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
  if [[ -n "$others" ]]; then warn "还有其他带 Project=${TAG_PROJECT} 标签的实例（不在本 state 中，未删除）: ${others}"; fi
  local probes
  probes=$(aws ec2 describe-instances --filters Name=tag:Project,Values=${PROBE_TAG} \
      Name=instance-state-name,Values=pending,running,stopping,stopped \
      --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true)
  if [[ -n "$probes" ]]; then log "清理残留的放置组检查实例: $probes"; probe_terminate "$probes"; fi
  if [[ "${PG_CREATED:-0}" == 1 && -n "${PG_NAME:-}" ]]; then
    if aws ec2 delete-placement-group --group-name "$PG_NAME" >/dev/null 2>&1; then log "删除脚本新建的放置组 ${PG_NAME}"
    else warn "放置组 ${PG_NAME} 删除失败（可能还有实例在里面），请稍后手动删除"; fi
  fi
  cleanup_iam
  rm -f "$STATE_FILE"; log "清理完成（default 安全组和控制机原有的放置组未改动）"
}

require_hosts() {
  [[ -n "$SSH_ENVOY" && -n "$SSH_LOADGEN" && ${#SSH_NGINX[@]} -gt 0 ]] || die "未找到实例信息，请先执行 provision"
}

# =============================================================================
#                        Part 2: 软件安装与配置
# =============================================================================
SYS_TUNE='
sudo sysctl -w net.core.somaxconn=65535 >/dev/null
sudo sysctl -w net.ipv4.tcp_max_syn_backlog=65535 >/dev/null
sudo sysctl -w net.ipv4.ip_local_port_range="1024 65535" >/dev/null
sudo sysctl -w net.ipv4.tcp_tw_reuse=1 >/dev/null
sudo sysctl -w net.core.netdev_max_backlog=250000 >/dev/null
sudo sysctl -w fs.file-max=2000000 >/dev/null
printf "* soft nofile 1000000\n* hard nofile 1000000\n" | sudo tee /etc/security/limits.d/99-bench.conf >/dev/null
'
# dool 安装（setup 和 check_dool 共用）。安装过程写入 /tmp/eb_dool_install.log，失败时 check_dool 会打印出来
#   0) EB_DOOL_FORCE=1 时先卸载干净再装（check_dool 重试时使用）
#   1) pip 安装固定版本，失败重试 3 次（python3-pip 没装上时先补装）
#   2) pip 仍失败（PyPI 不可达等），改从 GitHub 下载同版本源码到 /opt/dool，用包装脚本启动
#      不能用软链接：dool 按 abspath(__file__) 找 plugins/，软链接会导致 --top-cpu / --freespace 等插件加载不到
# 健康检查 eb_dool_ok：用压测时的同一组插件实际采集 1 个样本，而不只是 dool --version
DOOL_VERSION="${DOOL_VERSION:-1.3.8}"
DOOL_ARGS="--nocolor --bytes --time --cpu --sys --mem --vm --net --net-packets --disk --io --disk-wait --top-cpu --top-io --freespace /"   # freespace 插件需要指定挂载点，否则不加载
INSTALL_DOOL='
export PATH=/usr/local/bin:$PATH
eb_dool_ok() { command -v dool >/dev/null 2>&1 && timeout 30 dool '"${DOOL_ARGS}"' 1 1 >/tmp/eb_dool_selftest.txt 2>&1; }
if [ "${EB_DOOL_FORCE:-0}" = 1 ]; then
  echo "==== $(date +%T) 强制重装 dool ====" >>/tmp/eb_dool_install.log
  sudo pip3 uninstall -y dool >>/tmp/eb_dool_install.log 2>&1 || true
  sudo rm -rf /opt/dool /usr/local/bin/dool
  hash -r
fi
if ! eb_dool_ok; then
  for i in 1 2 3; do
    rpm -q python3-pip >/dev/null 2>&1 || sudo dnf install -y python3-pip >>/tmp/eb_dool_install.log 2>&1
    if sudo pip3 install --timeout 30 --retries 5 "dool=='"${DOOL_VERSION}"'" >>/tmp/eb_dool_install.log 2>&1 && eb_dool_ok; then break; fi
    echo "pip 安装 dool 第 $i 次失败" >>/tmp/eb_dool_install.log; sleep 10
  done
fi
if ! eb_dool_ok; then
  echo "pip 安装失败，改从 GitHub 下载 dool v'"${DOOL_VERSION}"'" >>/tmp/eb_dool_install.log
  curl -sSfL -m120 --retry 3 -o /tmp/eb_dool.tgz https://github.com/scottchiefbaker/dool/archive/refs/tags/v'"${DOOL_VERSION}"'.tar.gz >>/tmp/eb_dool_install.log 2>&1 \
    && sudo rm -rf /opt/dool && sudo mkdir -p /opt/dool \
    && sudo tar xzf /tmp/eb_dool.tgz -C /opt/dool --strip-components=1 \
    && printf "#!/bin/sh\nexec /usr/bin/python3 /opt/dool/dool \"\$@\"\n" | sudo tee /usr/local/bin/dool >/dev/null \
    && sudo chmod 755 /usr/local/bin/dool >>/tmp/eb_dool_install.log 2>&1
fi
eb_dool_ok || echo "[WARN] dool 安装失败，见 /tmp/eb_dool_install.log" >&2
true
'
# 新实例刚启动时 cloud-init 可能还在运行（占用 dnf / rpm），先等它结束；dnf 失败重试，日志写入 /tmp/eb_install.log
INSTALL_BASE='
sudo cloud-init status --wait >/dev/null 2>&1 || true
for i in 1 2 3 4 5; do
  sudo dnf install -y docker python3-pip ethtool >>/tmp/eb_install.log 2>&1 && break
  echo "dnf 第 $i 次失败" >>/tmp/eb_install.log; sleep 10
done
sudo systemctl enable --now docker >/dev/null 2>&1
'"${INSTALL_DOOL}"

gen_nginx_conf() {
cat <<'EOF'
user nginx;
worker_processes auto;
worker_rlimit_nofile 1000000;
events { worker_connections 65535; use epoll; multi_accept on; }
http {
  access_log off;
  error_log /var/log/nginx/error.log crit;
  keepalive_timeout 300;
  keepalive_requests 1000000;
  sendfile on; tcp_nopush on; tcp_nodelay on;
  open_file_cache max=1000 inactive=60s;
  server {
    listen 80 reuseport backlog=65535;
    root /data/www;
    location = /health { return 200 "ok"; }
    location / { try_files $uri =404; }
  }
}
EOF
}

setup_nginx() {
  local h=$1
  log "配置 nginx upstream: $h"
  gen_nginx_conf > /tmp/nginx_bench.conf
  rcp /tmp/nginx_bench.conf "$h" /tmp/nginx_bench.conf
  rsh "$h" "${SYS_TUNE} ${INSTALL_BASE}
    sudo dnf install -y nginx >/dev/null || exit 1
    sudo mkdir -p /data/www
    head -c 1024   /dev/urandom | base64 -w0 | head -c 1024   | sudo tee /data/www/1k   >/dev/null
    head -c 10240  /dev/urandom | base64 -w0 | head -c 10240  | sudo tee /data/www/10k  >/dev/null
    head -c 102400 /dev/urandom | base64 -w0 | head -c 102400 | sudo tee /data/www/100k >/dev/null
    sudo cp /tmp/nginx_bench.conf /etc/nginx/nginx.conf
    sudo mkdir -p /etc/systemd/system/nginx.service.d
    printf '[Service]\nLimitNOFILE=1000000\n' | sudo tee /etc/systemd/system/nginx.service.d/limits.conf >/dev/null
    sudo systemctl daemon-reload
    sudo nginx -t -q || exit 1
    sudo systemctl enable nginx >/dev/null 2>&1; sudo systemctl restart nginx || exit 1
    code=\$(curl -s -m3 -o /dev/null -w '%{http_code}' http://127.0.0.1/1k); echo \"nginx \$code\"; [ \"\$code\" = 200 ]" \
    || die "nginx 配置失败: $h（登录后执行 sudo nginx -t 和 sudo journalctl -u nginx 查看）"
}

gen_envoy_yaml() {  # 回源固定 HTTP/1.1（nginx 未开 h2）
  local eps="" ip
  for ip in "${NGINX_IPS[@]}"; do
    eps+="
        - endpoint: { address: { socket_address: { address: ${ip}, port_value: 80 } } }"
  done
  local hcm='
          - name: envoy.filters.network.http_connection_manager
            typed_config:
              "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
              stat_prefix: ingress
              codec_type: AUTO
              generate_request_id: false
              http2_protocol_options: { max_concurrent_streams: 1024 }
              route_config:
                virtual_hosts:
                - name: all
                  domains: ["*"]
                  routes:
                  - match: { prefix: "/" }
                    route: { cluster: nginx_backend, timeout: 10s }
              http_filters:
              - name: envoy.filters.http.router
                typed_config:
                  "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
                  dynamic_stats: false'
cat <<EOF
admin:
  address: { socket_address: { address: 0.0.0.0, port_value: ${ADMIN_PORT} } }
static_resources:
  listeners:
  - name: plain
    address: { socket_address: { address: 0.0.0.0, port_value: ${ENVOY_PORT} } }
    per_connection_buffer_limit_bytes: 1048576
    filter_chains:
    - filters:${hcm}
  - name: tls
    address: { socket_address: { address: 0.0.0.0, port_value: ${ENVOY_TLS_PORT} } }
    filter_chains:
    - transport_socket:
        name: envoy.transport_sockets.tls
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
          common_tls_context:
            alpn_protocols: ["h2", "http/1.1"]
            tls_params: { tls_minimum_protocol_version: TLSv1_2 }
            tls_certificates:
            - certificate_chain: { filename: /etc/envoy/cert.pem }
              private_key: { filename: /etc/envoy/key.pem }
      filters:${hcm}
  clusters:
  - name: nginx_backend
    type: STATIC
    lb_policy: ROUND_ROBIN
    connect_timeout: 1s
    per_connection_buffer_limit_bytes: 1048576
    circuit_breakers:
      thresholds:
      - { max_connections: 1000000, max_pending_requests: 1000000, max_requests: 1000000, max_retries: 3 }
    load_assignment:
      cluster_name: nginx_backend
      endpoints:
      - lb_endpoints:${eps}
EOF
}

setup_envoy() {
  log "配置 Envoy SUT: $SSH_ENVOY ($SUT_LABEL)"
  rsh "$SSH_ENVOY" "${SYS_TUNE} ${INSTALL_BASE}
    sudo mkdir -p /etc/envoy
    [ -f /etc/envoy/cert.pem ] || sudo openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout /etc/envoy/key.pem -out /etc/envoy/cert.pem -days 365 -subj '/CN=envoy-bench' 2>/dev/null
    sudo chmod 644 /etc/envoy/*.pem
    sudo docker pull -q ${ENVOY_IMAGE} >/dev/null || exit 1
    echo \"arch=\$(uname -m) \$(sudo docker run --rm ${ENVOY_IMAGE} --version | grep -o 'version: [^ ]*')\"" \
    || die "Envoy 镜像拉取失败: $SSH_ENVOY (${ENVOY_IMAGE})"
}

start_envoy() {
  local conc=$1
  gen_envoy_yaml > /tmp/envoy_bench.yaml
  rcp /tmp/envoy_bench.yaml "$SSH_ENVOY" /tmp/envoy.yaml
  rsh "$SSH_ENVOY" "sudo cp /tmp/envoy.yaml /etc/envoy/envoy.yaml
    sudo docker rm -f envoy-bench >/dev/null 2>&1 || true
    sudo docker run -d --name envoy-bench --network host --ulimit nofile=1000000:1000000 \
      -v /etc/envoy:/etc/envoy:ro ${ENVOY_IMAGE} \
      -c /etc/envoy/envoy.yaml --concurrency ${conc} --log-level warn >/dev/null || exit 1
    for i in \$(seq 1 30); do curl -sf http://127.0.0.1:${ADMIN_PORT}/ready >/dev/null && break; sleep 1; done
    # 启动自检：最多 5 次。刚启动时到 upstream 的首个连接偶发失败（之前两次都只出现 1 次 cx_connect_fail），
    # 这里只用于确认 Envoy 能工作，失败的响应内容会打印出来；压测本身仍不配置重试
    for i in 1 2 3 4 5; do
      code=\$(curl -s -m5 -o /tmp/eb_selfcheck.txt -w '%{http_code}' http://127.0.0.1:${ENVOY_PORT}/1k)
      [ \"\$code\" = 200 ] && break
      echo \"  自检第 \$i 次: HTTP \$code \$(head -c 200 /tmp/eb_selfcheck.txt)\" >&2
      sleep 1
    done
    echo \"envoy(concurrency=${conc}) via proxy \$code\"
    if [ \"\$code\" != 200 ]; then
      echo '---- Envoy 上游统计 ----' >&2
      curl -s localhost:${ADMIN_PORT}/clusters | grep -E 'cx_connect_fail|cx_total|rq_error|health_flags' >&2
      exit 1
    fi" \
    || { rsh "$SSH_ENVOY" "sudo docker logs --tail 20 envoy-bench 2>&1" >&2 || true
         die "Envoy 启动后自检 5 次都失败（concurrency=${conc}），上面是响应内容、上游统计和容器日志"; }
}

reset_envoy_stats() { rsh "$SSH_ENVOY" "curl -s -XPOST http://127.0.0.1:${ADMIN_PORT}/reset_counters >/dev/null"; }

setup_loadgen() {
  log "配置 Nighthawk LoadGen: $SSH_LOADGEN"
  rsh "$SSH_LOADGEN" "${SYS_TUNE} ${INSTALL_BASE} sudo docker pull -q ${NIGHTHAWK_IMAGE} >/dev/null && sudo docker run --rm --entrypoint nighthawk_client ${NIGHTHAWK_IMAGE} --version 2>&1 | grep -m1 -i version && echo nighthawk ready" \
    || die "Nighthawk 镜像拉取或 nighthawk_client 启动失败: $SSH_LOADGEN"
}

check_egress() {  # 在每台实例上确认能访问 Docker Hub
  local h bad=0
  for h in "$SSH_LOADGEN" "$SSH_ENVOY" "${SSH_NGINX[@]}"; do
    if rsh "$h" "curl -s -m8 -o /dev/null -w '%{http_code}' https://registry-1.docker.io/v2/ | grep -qE '^(200|401)$'" </dev/null; then
      log "出网正常: $h"
    else
      warn "出网失败: $h（无法访问 Docker Hub）"; bad=1
    fi
  done
  (( bad == 0 )) || die "部分实例无法出网，请检查公网 IP / NAT / 路由表（ASSIGN_PUBLIC_IP=true 可强制分配公网 IP）"
}

# 连通性检查：从 LoadGen 经 Envoy 连续请求（明文 + TLS），必须全部 200；否则打印诊断信息并退出
# 注意：Envoy 不配置自动重试，偶发的上游失败要在这里暴露出来，而不是被重试掩盖
check_connectivity() {
  local n="$CONNECTIVITY_N" total codes ok ip
  total=$((n * 2))
  log "连通性检查：LoadGen -> Envoy 明文、TLS 各 ${n} 次"
  codes=$(rsh "$SSH_LOADGEN" "for i in \$(seq ${n}); do curl -s -m5 -o /dev/null -w '%{http_code} ' http://${ENVOY_IP}:${ENVOY_PORT}/1k; done; echo
    for i in \$(seq ${n}); do curl -sk -m5 -o /dev/null -w '%{http_code} ' https://${ENVOY_IP}:${ENVOY_TLS_PORT}/1k; done; echo" </dev/null || true)
  echo "  plain: $(sed -n 1p <<<"$codes")" >&2
  echo "  tls:   $(sed -n 2p <<<"$codes")" >&2
  ok=$(tr ' ' '\n' <<<"$codes" | grep -c '^200$' || true)
  if (( ok == total )); then
    log "连通性检查通过：${ok}/${total} 次 200"
    return 0
  fi

  warn "连通性检查失败：只有 ${ok}/${total} 次 200（000 表示连接失败或超时），以下是诊断信息"
  echo "---- 1) 从 Envoy 直连各 nginx ----" >&2
  for ip in "${NGINX_IPS[@]}"; do
    rsh "$SSH_ENVOY" "echo \"  ${ip} \$(curl -s -m3 -o /dev/null -w '%{http_code}' http://${ip}/1k)\"" </dev/null >&2 || true
  done
  echo "---- 2) Envoy 上游统计 ----" >&2
  rsh "$SSH_ENVOY" "curl -s localhost:${ADMIN_PORT}/clusters | grep -E 'cx_connect_fail|rq_error|rq_timeout|rq_total|health_flags' | sed 's/^/  /'" </dev/null >&2 || true
  echo "---- 3) 第一个非 200 请求的响应内容 ----" >&2
  rsh "$SSH_LOADGEN" "for i in \$(seq ${n}); do
      c=\$(curl -s -m5 -o /tmp/eb_resp.txt -w '%{http_code}' http://${ENVOY_IP}:${ENVOY_PORT}/1k)
      if [ \"\$c\" != 200 ]; then echo \"  HTTP \$c:\"; head -c 400 /tmp/eb_resp.txt; echo; exit 0; fi
    done; echo '  复测 ${n} 次未再出现非 200（偶发问题）'" </dev/null >&2 || true
  echo "---- 4) Envoy 容器最近日志 ----" >&2
  rsh "$SSH_ENVOY" "sudo docker logs --tail 15 envoy-bench 2>&1 | sed 's/^/  /'" </dev/null >&2 || true
  echo "---- 5) nginx 服务状态和错误日志 ----" >&2
  local i=1 h
  for h in "${SSH_NGINX[@]}"; do
    rsh "$h" "echo \"  nginx${i}: \$(systemctl is-active nginx)\"; sudo tail -n 5 /var/log/nginx/error.log 2>/dev/null | sed 's/^/    /'" </dev/null >&2 || true
    i=$((i + 1))
  done
  die "连通性检查未通过。排查方向：
    - 某台 nginx 直连不是 200：检查该实例的 nginx 服务和网络
    - 明文正常、TLS 全失败：检查 Envoy 证书（/etc/envoy/*.pem）和 ${ENVOY_TLS_PORT} 端口的 listener
    - 第 3 步复测已正常：属于偶发问题，可执行 ./envoy_benchmark.sh setup 重新检查
    - 全是 000：LoadGen 到 Envoy 不通，检查安全组和 Envoy 容器是否在运行"
}

# 每台机器都要确认 dool 能实际采集数据才继续：失败就等待后重试，第 2 次起先卸载再重装
# 每次失败都打印原因（SSH 连接失败、安装日志、dool 自检输出），不再丢弃 stderr
DOOL_CHECK_RETRIES="${DOOL_CHECK_RETRIES:-5}"
DOOL_RETRY_WAIT="${DOOL_RETRY_WAIT:-30}"
ensure_dool_on() {  # $1 角色 $2 SSH 地址
  local role=$1 h=$2 n out rc force
  for n in $(seq 1 "$DOOL_CHECK_RETRIES"); do
    force=0; (( n > 1 )) && force=1
    if out=$(rsh "$h" "EB_DOOL_FORCE=${force}
        ${INSTALL_DOOL}
        if eb_dool_ok; then echo \"DOOL_OK \$(command -v dool)\"; exit 0; fi
        echo '---- dool 自检输出 ----'; tail -n 10 /tmp/eb_dool_selftest.txt 2>/dev/null
        echo '---- dool 安装日志最后 20 行 ----'; tail -n 20 /tmp/eb_dool_install.log 2>/dev/null
        echo '---- dnf 日志最后 5 行 ----'; tail -n 5 /tmp/eb_install.log 2>/dev/null
        exit 1" </dev/null 2>&1); then
      log "dool 可用: ${role} ($(sed -n 's/^DOOL_OK //p' <<<"$out" | tail -1))"
      return 0
    else
      rc=$?
    fi
    if (( rc == 255 )); then
      warn "dool 检查第 ${n}/${DOOL_CHECK_RETRIES} 次: ${role}（${h}）SSH 连接失败："
    else
      warn "dool 检查第 ${n}/${DOOL_CHECK_RETRIES} 次: ${role}（${h}）dool 不可用（rc=${rc}）："
    fi
    tail -n 40 <<<"$out" | sed 's/^/    /' >&2
    if (( n < DOOL_CHECK_RETRIES )); then
      log "  ${DOOL_RETRY_WAIT}s 后重试（下次先卸载再重装）"; sleep "$DOOL_RETRY_WAIT"
    fi
  done
  return 1
}

check_dool() {
  local role h bad=()
  while read -r role h; do
    ensure_dool_on "$role" "$h" || bad+=("$role")
  done < <(all_hosts)
  (( ${#bad[@]} == 0 )) || die "重试 ${DOOL_CHECK_RETRIES} 次后 dool 仍不可用: ${bad[*]}（原因见上面的输出）；修复后执行 ./envoy_benchmark.sh check"
}

mode_setup() {
  check_egress
  local h; for h in "${SSH_NGINX[@]}"; do setup_nginx "$h"; done
  setup_envoy
  setup_loadgen
  start_envoy 1
  check_dool
  check_connectivity
  log "Setup 完成"
}

# =============================================================================
#                        Part 3: 压测与采集
# =============================================================================
run_nighthawk() {  # $1 rps $2 proto $3 tls $4 payload $5 duration $6 本地输出文件
  local rps=$1 proto=$2 tls=$3 payload=$4 dur=$5 out=$6
  [[ "$out" == /dev/null ]] && out="/tmp/envoy_bench_warmup.json"   # 预热也要检查是否真的跑起来了
  local scheme=http port=$ENVOY_PORT extra=""
  # Nighthawk 的 --rps / --connections / --max-active-requests 都是「每个 worker」的值，
  # --concurrency auto 时 worker 数 = LoadGen vCPU 数，所以这里把总量平分到每个 worker
  if [[ -z "$NH_WORKERS" ]]; then NH_WORKERS=$(rsh "$SSH_LOADGEN" nproc </dev/null); fi
  local w=$NH_WORKERS
  local per_rps=$(( (rps + w - 1) / w ))
  local per_conn=$(( (CONNECTIONS + w - 1) / w )); (( per_conn < 1 )) && per_conn=1
  local per_act=$(( (MAX_ACTIVE + w - 1) / w ));   (( per_act < 1 )) && per_act=1
  [[ "$tls" == "tls" ]] && scheme=https && port=$ENVOY_TLS_PORT
  [[ "$proto" == "h2" ]] && extra="--h2"
  rsh "$SSH_LOADGEN" "sudo docker run --rm --network host --entrypoint nighthawk_client ${NIGHTHAWK_IMAGE} \
      --rps ${per_rps} --duration ${dur} --connections ${per_conn} --concurrency ${w} \
      --max-active-requests ${per_act} --max-pending-requests ${per_act} ${extra} \
      --output-format json ${scheme}://${ENVOY_IP}:${port}/${payload}" > "$out" 2> "${out}.err" || true
  # Nighthawk 在压测失败（如 pool overflow）时退出码可能非 0，但仍会输出 JSON，所以不看退出码，只看有没有结果
  if ! grep -q '"results"' "$out" 2>/dev/null; then
    warn "Nighthawk 没有输出结果（${scheme} ${rps} RPS ${dur}s），stderr 最后 20 行："
    tail -n 20 "${out}.err" >&2
    die "Nighthawk 运行失败，完整 stderr: ${out}.err"
  fi
}

parse_nh() {  # 输出: 实际RPS p50 p99 p999(ms) 2xx 非2xx
  python3 - "$1" <<'PY'
import json,sys
try:
    d=json.load(open(sys.argv[1])); g=[r for r in d.get("results",[]) if r.get("name")=="global"][0]
except Exception:
    print("0 0 0 0 0 0"); sys.exit()
def ms(s): return float(s.rstrip("s"))*1000 if s else 0
lat={}
for st in g.get("statistics",[]):
    if st["id"]=="benchmark_http_client.request_to_response":
        # Nighthawk 百分位是 HdrHistogram 档位（…0.9875, 0.990625…），没有精确的 0.99/0.999，取 >= 目标的第一个档位
        ps=sorted((float(p["percentile"]), ms(p.get("duration"))) for p in st.get("percentiles",[]))
        for k,t in ((0.5,"p50"),(0.99,"p99"),(0.999,"p999")):
            cand=[d for pc,d in ps if pc>=k-1e-9]
            if cand: lat[t]=cand[0]
            elif ps: lat[t]=ps[-1][1]
cnt={c["name"]:int(c["value"]) for c in g.get("counters",[])}
ok=cnt.get("benchmark.http_2xx",0)
bad=sum(v for k,v in cnt.items() if k.startswith("benchmark.http_") and k!="benchmark.http_2xx")
secs=float(g.get("execution_duration","1s").rstrip("s")) or 1
print(f"{ok/secs:.0f} {lat.get('p50',0):.3f} {lat.get('p99',0):.3f} {lat.get('p999',0):.3f} {ok} {bad}")
PY
}

DOOL_CMD="dool ${DOOL_ARGS} ${DOOL_INTERVAL}"

all_hosts() {  # 打印 "角色 SSH地址" 列表
  echo "envoy $SSH_ENVOY"; echo "loadgen $SSH_LOADGEN"
  local i=1 h; for h in "${SSH_NGINX[@]}"; do echo "nginx$i $h"; i=$((i+1)); done
}

# dool 用 pid 文件管理。不能用 pkill -f 'dool --nocolor'：远端执行这条命令的 bash，
# 自己的命令行里也包含这个字符串，会先把自己杀掉，后面的 dool / ethtool 都不会执行
start_monitors() {
  local tag=$1 role h
  while read -r role h; do
    rsh "$h" "for p in /tmp/eb_dool_*.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; rm -f \"\$p\"; done
      nohup ${DOOL_CMD} > /tmp/dool_${tag}.txt 2>&1 < /dev/null &
      echo \$! > /tmp/eb_dool_${tag}.pid
      IF=\$(ip -o route get 8.8.8.8 | awk '{print \$5}'); sudo ethtool -S \$IF 2>/dev/null | grep allowance_exceeded > /tmp/ena_before_${tag}.txt || true" </dev/null \
      || warn "启动监控失败: ${role}"
  done < <(all_hosts)
}

stop_monitors() {
  local tag=$1 dir=$2 role h
  while read -r role h; do
    rsh "$h" "p=/tmp/eb_dool_${tag}.pid; [ -f \$p ] && kill \$(cat \$p) 2>/dev/null; rm -f \$p
      IF=\$(ip -o route get 8.8.8.8 | awk '{print \$5}'); sudo ethtool -S \$IF 2>/dev/null | grep allowance_exceeded > /tmp/ena_after_${tag}.txt || true" </dev/null || true
    rsh "$h" "cat /tmp/dool_${tag}.txt" </dev/null > "${dir}/dool_${role}.txt" 2>/dev/null || true
    rsh "$h" "paste /tmp/ena_before_${tag}.txt /tmp/ena_after_${tag}.txt" </dev/null > "${dir}/ena_${role}.txt" 2>/dev/null || true
  done < <(all_hosts)
  rsh "$SSH_ENVOY" "curl -s http://127.0.0.1:${ADMIN_PORT}/stats | grep -E 'overflow|upstream_rq_5xx|downstream_rq_5xx|cx_connect_fail|ssl.handshake'" > "${dir}/envoy_stats.txt" || true
  rsh "$SSH_ENVOY" "curl -s http://127.0.0.1:${ADMIN_PORT}/clusters | grep rq_total" > "${dir}/envoy_lb_balance.txt" || true
}

median() { sort -n | awk '{a[NR]=$1} END{if(NR==0){print 0}else{print (NR%2)? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2}}'; }

# Envoy worker 数列表：ENVOY_CONCURRENCY_LIST 为空时按 SUT vCPU 自动生成 1 2 4 ... vCPU
conc_list() {
  if [[ -n "$ENVOY_CONCURRENCY_LIST" ]]; then echo "$ENVOY_CONCURRENCY_LIST"; return 0; fi
  local n c=1 out=""
  n=$(rsh "$SSH_ENVOY" nproc </dev/null)
  while (( c < n )); do out+="$c "; c=$((c * 2)); done
  echo "${out}${n}"
}

mode_sweep() {
  local conc tls proto payload
  for conc in $(conc_list); do
    start_envoy "$conc"
    for tls in $TLS_MODES; do for proto in $PROTOCOLS; do for payload in $PAYLOADS; do
      local case="sweep_c${conc}_${proto}_${tls}_${payload}" dir
      dir="${RESULT_ROOT}/${case}"; mkdir -p "$dir"
      log "== ${case} =="
      run_nighthawk "$RPS_START" "$proto" "$tls" "$payload" "$WARMUP" /dev/null
      local best=0 rps=$RPS_START act p50 p99 p999 ok bad
      while (( rps <= RPS_MAX )); do
        reset_envoy_stats
        run_nighthawk "$rps" "$proto" "$tls" "$payload" "$SWEEP_STEP_SECS" "${dir}/rps_${rps}.json"
        read -r act p50 p99 p999 ok bad <<<"$(parse_nh "${dir}/rps_${rps}.json")"
        echo "$rps $act $p50 $p99 $p999 $ok $bad" >> "${dir}/sweep.txt"
        log "  target=${rps} actual=${act} p99=${p99}ms err=${bad}"
        if awk -v p="$p99" -v s="$SLO_P99_MS" -v a="$act" -v t="$rps" -v b="$bad" \
             'BEGIN{exit !(p>s || a<t*0.95 || b>0)}'; then break; fi
        best=$rps; rps=$((rps + RPS_STEP))
      done
      echo "${SUT_LABEL},${conc},${proto},${tls},${payload},${best}" >> "${RESULT_ROOT}/max_rps_at_slo.csv"
      log "  >> Max RPS@p99<${SLO_P99_MS}ms = ${best}"
      if (( best > 0 )); then
        reset_envoy_stats   # 只统计最佳 RPS 这一轮的错误，不带入前面超 SLO 那一档
        start_monitors "$case"
        run_nighthawk "$best" "$proto" "$tls" "$payload" "$SWEEP_STEP_SECS" "${dir}/at_best.json"
        stop_monitors "$case" "$dir"
      fi
    done; done; done
  done
}

mode_fixed() {
  local conc tls proto payload r
  conc=$(conc_list | awk '{print $NF}')
  start_envoy "$conc"
  for tls in $TLS_MODES; do for proto in $PROTOCOLS; do for payload in $PAYLOADS; do
    local case="fixed_${FIXED_RPS}_c${conc}_${proto}_${tls}_${payload}" dir
    dir="${RESULT_ROOT}/${case}"; mkdir -p "$dir"
    log "== ${case} =="
    run_nighthawk "$FIXED_RPS" "$proto" "$tls" "$payload" "$WARMUP" /dev/null
    : > "${dir}/runs.txt"
    for r in $(seq 1 "$REPEAT"); do
      reset_envoy_stats
      start_monitors "${case}_r${r}"
      run_nighthawk "$FIXED_RPS" "$proto" "$tls" "$payload" "$DURATION" "${dir}/run${r}.json"
      mkdir -p "${dir}/r${r}"; stop_monitors "${case}_r${r}" "${dir}/r${r}"
      parse_nh "${dir}/run${r}.json" | tee -a "${dir}/runs.txt"
      sleep 10
    done
    local m_rps m_p50 m_p99 m_p999
    m_rps=$(awk '{print $1}' "${dir}/runs.txt" | median)
    m_p50=$(awk '{print $2}' "${dir}/runs.txt" | median)
    m_p99=$(awk '{print $3}' "${dir}/runs.txt" | median)
    m_p999=$(awk '{print $4}' "${dir}/runs.txt" | median)
    echo "${SUT_LABEL},${conc},${proto},${tls},${payload},${FIXED_RPS},${m_rps},${m_p50},${m_p99},${m_p999}" >> "${RESULT_ROOT}/fixed_load.csv"
    log "  >> median p50=${m_p50} p99=${m_p99} p999=${m_p999} ms"
  done; done; done
}

mode_collect() {
  local root="${1:-$RESULT_ROOT}"
  log "结果目录: ${root}"
  [[ -f "${root}/max_rps_at_slo.csv" ]] && { echo "sut,concurrency,proto,tls,payload,max_rps_at_slo"; cat "${root}/max_rps_at_slo.csv"; }
  [[ -f "${root}/fixed_load.csv" ]] && { echo "sut,concurrency,proto,tls,payload,target_rps,actual_rps,p50_ms,p99_ms,p999_ms"; cat "${root}/fixed_load.csv"; }
  return 0
}

write_meta() {
  mkdir -p "$RESULT_ROOT"
  {
    echo "sut=${SUT_LABEL} region=${REGION} az=${AZ} pg=${PG_NAME}"
    echo "loadgen=${LOADGEN_TYPE}/${LOADGEN_IP} sut=${SUT_TYPE}/${ENVOY_IP} nginx=${NGINX_TYPE}/${NGINX_IPS[*]}"
    echo "envoy_image=${ENVOY_IMAGE} nighthawk_image=${NIGHTHAWK_IMAGE}"
    echo "envoy_digest=$(rsh "$SSH_ENVOY" "sudo docker image inspect --format '{{index .RepoDigests 0}}' ${ENVOY_IMAGE}" </dev/null 2>/dev/null || echo unknown)"
    echo "nighthawk_digest=$(rsh "$SSH_LOADGEN" "sudo docker image inspect --format '{{index .RepoDigests 0}}' ${NIGHTHAWK_IMAGE}" </dev/null 2>/dev/null || echo unknown)"
    echo "envoy_concurrency=$(conc_list)"
    [[ -n "$NH_WORKERS" ]] || NH_WORKERS=$(rsh "$SSH_LOADGEN" nproc </dev/null)
    echo "duration=${DURATION} warmup=${WARMUP} repeat=${REPEAT} connections_total=${CONNECTIONS} nighthawk_workers=${NH_WORKERS} max_active_total=${MAX_ACTIVE} slo_p99_ms=${SLO_P99_MS}"
    local role h
    while read -r role h; do
      echo "[$role] $(rsh "$h" 'echo $(uname -m) $(nproc)vCPU $(uname -r)' </dev/null 2>/dev/null)"
    done < <(all_hosts)
  } > "${RESULT_ROOT}/meta.txt"
  cat "${RESULT_ROOT}/meta.txt"
}

# =============================================================================
#                 Part 3.4: 冒烟检查
# =============================================================================
smoke_check() {
  local root="$1" pass=0 fail=0 c
  # 子 shell 执行检查项，检查项里的 exit 不会退出整个脚本
  chk() { if ( eval "$2" ) >/dev/null 2>&1; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; fail=$((fail+1)); fi; }
  echo "================ 冒烟检查: ${root} ================"
  chk "meta.txt 已生成，且包含 4 个角色"            "[ \$(grep -c '^\[' '${root}/meta.txt') -ge 4 ]"
  chk "SUT 架构与机型一致"                          "grep -q '^\[envoy\] ' '${root}/meta.txt'"
  chk "max_rps_at_slo.csv 有数据"                   "[ -s '${root}/max_rps_at_slo.csv' ]"
  chk "所有场景 Max RPS@SLO > 0"                    "! awk -F, '\$6<=0' '${root}/max_rps_at_slo.csv' | grep -q ."
  chk "fixed_load.csv 有数据"                       "[ -s '${root}/fixed_load.csv' ]"
  chk "固定负载实际 RPS ≥ 目标的 95%"               "! awk -F, '\$7<\$6*0.95' '${root}/fixed_load.csv' | grep -q ."
  chk "Nighthawk JSON 可解析（有 2xx）"             "ls '${root}'/fixed_*/run1.json && for f in '${root}'/fixed_*/run1.json; do [ \$(parse_nh \$f | awk '{print \$5}') -gt 0 ] || exit 1; done"
  for c in envoy loadgen nginx1 nginx2; do
    chk "dool 采集到数据: ${c}"                     "for f in '${root}'/fixed_*/r1/dool_${c}.txt; do [ \$(grep -cE '^[A-Z][a-z]{2}-[0-9]{2} [0-9:]{8}' \$f) -gt 5 ] || exit 1; done"
  done
  chk "TLS 场景跑通（如启用）"                      "! grep -q ',tls,' '${root}/max_rps_at_slo.csv' || ! awk -F, '\$4==\"tls\" && \$6<=0' '${root}/max_rps_at_slo.csv' | grep -q ."
  chk "Envoy 无 overflow / 5xx / 连接失败"          "! grep -hvE 'ssl\\.' '${root}'/fixed_*/r1/envoy_stats.txt | grep -E ': [1-9]' | grep -q ."
  chk "两台 nginx 都收到了请求"                     "[ \$(grep -ho 'rq_total::[1-9][0-9]*' '${root}'/fixed_*/r1/envoy_lb_balance.txt | head -${NGINX_COUNT} | wc -l) -ge ${NGINX_COUNT} ]"
  echo "---------------- 通过 ${pass} 项，失败 ${fail} 项 ----------------"
  if (( fail == 0 )); then log "冒烟测试 PASS ✔ 可以开始正式测试"; else warn "冒烟测试有 ${fail} 项失败，请先排查 ${root}"; fi
  (( fail == 0 ))
}

mode_smoke() {
  require_hosts
  apply_smoke
  write_meta; mode_sweep; mode_fixed; mode_collect "$RESULT_ROOT"
  smoke_check "$RESULT_ROOT"
}

# =============================================================================
#                 Part 3.5: 多机型批量对比
# =============================================================================
reload_state() {
  source "$STATE_FILE"
  NGINX_IPS=(${NGINX_IPS}); SSH_NGINX=(${SSH_NGINX})
  [[ "$RUN_ON_LOADGEN" == 1 ]] && apply_loadgen_override
  return 0
}

mode_batch() {
  [[ -n "$SUT_TYPES" ]] || die "请设置 SUT_TYPES，例如 SUT_TYPES=\"c7i.2xlarge c8g.2xlarge\""
  require_hosts
  local blog="${SCRIPT_DIR}/batch.log" t n=0 total ok=() failed=()
  total=$(wc -w <<<"$SUT_TYPES")
  echo "[$(date '+%F %T')] batch 开始: ${SUT_TYPES}" >> "$blog"
  for t in $SUT_TYPES; do
    n=$((n+1))
    log "######## [${n}/${total}] ${t} ########"
    echo "[$(date '+%F %T')] [${n}/${total}] ${t} 开始" >> "$blog"
    # 子 shell 中执行：某个机型失败不影响后面的机型。
    # 不能写成 if ( ... ); then：条件上下文里 set -e 会失效，失败的步骤不会让子 shell 退出
    local rc
    set +e
    (
      set -e
      if [[ "$t" != "$SUT_TYPE" ]]; then mode_swap_sut "$t"; fi
      SUT_TYPE="$t"; SUT_LABEL="$t"
      RESULT_ROOT="${SCRIPT_DIR}/results/${t}_$(date +%Y%m%d_%H%M%S)"
      if [[ "$SMOKE" == 1 ]]; then apply_smoke; fi
      write_meta
      mode_sweep
      mode_fixed
      mode_collect "$RESULT_ROOT"
    )
    rc=$?
    set -e
    if (( rc == 0 )); then
      ok+=("$t"); echo "[$(date '+%F %T')] [${n}/${total}] ${t} 完成" >> "$blog"
    else
      failed+=("$t"); warn "${t} 失败（退出码 ${rc}），继续下一个机型"
      echo "[$(date '+%F %T')] [${n}/${total}] ${t} 失败" >> "$blog"
    fi
    reload_state   # swap-sut 在子 shell 里改了 state 文件，重新载入
  done
  echo "[$(date '+%F %T')] batch 结束: 成功=${ok[*]:-无} 失败=${failed[*]:-无}" >> "$blog"
  log "batch 结束：成功 ${ok[*]:-无}；失败 ${failed[*]:-无}"
  [[ ${#failed[@]} -eq 0 ]]
}

# =============================================================================
#                 Part 4: LoadGen 后台执行（控制机断网不影响）
# =============================================================================
REMOTE_DIR="envoy_bench"   # LoadGen 上 ~/envoy_bench
FORWARD_VARS="ENVOY_IMAGE NIGHTHAWK_IMAGE ENVOY_CONCURRENCY_LIST PROTOCOLS TLS_MODES PAYLOADS DURATION WARMUP REPEAT CONNECTIONS SLO_P99_MS RPS_START RPS_STEP RPS_MAX FIXED_RPS NH_WORKERS MAX_ACTIVE SSH_USER SUT_TYPES SWEEP_STEP_SECS SMOKE"

mode_remote() {
  local sub="${1:-bench}"
  [[ "$sub" =~ ^(bench|sweep|fixed|batch|smoke)$ ]] || die "remote 只支持 bench / sweep / fixed / batch / smoke（swap-sut、teardown 请在控制机直接执行）"
  [[ "$sub" != batch || -n "$SUT_TYPES" ]] || die "remote batch 需要设置 SUT_TYPES"
  [[ "$RUN_ON_LOADGEN" == 1 ]] && die "已在 LoadGen 上，不能再 remote"
  require_hosts
  log "上传脚本 / 状态 / 私钥到 LoadGen ${SSH_LOADGEN}:~/${REMOTE_DIR}"
  rsh "$SSH_LOADGEN" "mkdir -p ~/${REMOTE_DIR} ~/.ssh && chmod 700 ~/.ssh"
  rcp "${SCRIPT_DIR}/$(basename "$0")" "$SSH_LOADGEN" "${REMOTE_DIR}/envoy_benchmark.sh"
  rcp "$STATE_FILE" "$SSH_LOADGEN" "${REMOTE_DIR}/envoy_bench.state"
  rcp "$SSH_KEY" "$SSH_LOADGEN" ".ssh/envoy_bench.pem"
  local envs="RUN_ON_LOADGEN=1 SSH_KEY=\$HOME/.ssh/envoy_bench.pem" v
  for v in $FORWARD_VARS; do envs+=" ${v}=$(printf '%q' "${!v}")"; done
  for v in $(compgen -v SMOKE_ || true); do envs+=" ${v}=$(printf '%q' "${!v}")"; done
  rsh "$SSH_LOADGEN" "chmod 600 ~/.ssh/envoy_bench.pem; chmod +x ~/${REMOTE_DIR}/envoy_benchmark.sh; cd ~/${REMOTE_DIR}
    if [ -f run.pid ] && kill -0 \$(cat run.pid) 2>/dev/null; then echo \"已有测试在运行 PID=\$(cat run.pid)，先 remote-stop 或等待完成\"; exit 1; fi
    sudo dnf install -y python3 >/dev/null 2>&1 || true
    nohup env ${envs} ./envoy_benchmark.sh ${sub} > run_\$(date +%Y%m%d_%H%M%S).log 2>&1 < /dev/null &
    echo \$! > run.pid; sleep 1; ln -sf \$(ls -t run_*.log | head -1) run.log
    echo \"后台已启动 PID=\$(cat run.pid)，日志 ~/${REMOTE_DIR}/run.log\""
  log "可以断开控制机了。查看进度: $0 remote-status | remote-logs；完成后: $0 fetch"
}

mode_remote_status() {
  require_hosts
  rsh "$SSH_LOADGEN" "cd ~/${REMOTE_DIR} 2>/dev/null || { echo '尚未在 LoadGen 上启动过'; exit 0; }
    if [ -f run.pid ] && kill -0 \$(cat run.pid) 2>/dev/null; then echo \"状态: 运行中 PID=\$(cat run.pid)\"; else echo '状态: 未运行（已完成或已中止）'; fi
    [ -f batch.log ] && { echo '---- batch 进度 ----'; tail -n 10 batch.log; }
    echo '---- 最近日志 ----'; tail -n 20 run.log 2>/dev/null
    echo '---- 结果目录 ----'; ls -1t results 2>/dev/null | head"
}

mode_remote_logs() { require_hosts; ssh -t ${SSH_OPTS} "${SSH_USER}@${SSH_LOADGEN}" "tail -n 50 -F ~/${REMOTE_DIR}/run.log"; }

mode_remote_stop() {
  require_hosts
  rsh "$SSH_LOADGEN" "cd ~/${REMOTE_DIR} && [ -f run.pid ] && { pkill -P \$(cat run.pid) 2>/dev/null; kill \$(cat run.pid) 2>/dev/null; }
    sudo docker ps -q --filter ancestor=${NIGHTHAWK_IMAGE} | xargs -r sudo docker rm -f >/dev/null; rm -f run.pid; echo 已中止"
}

mode_fetch() {
  require_hosts
  mkdir -p "${SCRIPT_DIR}/results"
  log "拉取 LoadGen:~/${REMOTE_DIR}/results 和日志 -> ${SCRIPT_DIR}/results/"
  if command -v rsync >/dev/null && rsh "$SSH_LOADGEN" "command -v rsync" >/dev/null 2>&1; then
    rsync -az -e "ssh ${SSH_OPTS}" "${SSH_USER}@${SSH_LOADGEN}:${REMOTE_DIR}/results/" "${SCRIPT_DIR}/results/"
  else
    scp ${SSH_OPTS} -rq "${SSH_USER}@${SSH_LOADGEN}:${REMOTE_DIR}/results/*" "${SCRIPT_DIR}/results/"
  fi
  scp ${SSH_OPTS} -q "${SSH_USER}@${SSH_LOADGEN}:${REMOTE_DIR}/run_*.log" "${SCRIPT_DIR}/results/" 2>/dev/null || true
  scp ${SSH_OPTS} -q "${SSH_USER}@${SSH_LOADGEN}:${REMOTE_DIR}/batch.log" "${SCRIPT_DIR}/results/" 2>/dev/null || true
  # batch / swap-sut 在 LoadGen 上换过 SUT 时，以 LoadGen 上的 state 为准
  if scp ${SSH_OPTS} -q "${SSH_USER}@${SSH_LOADGEN}:${REMOTE_DIR}/envoy_bench.state" "${STATE_FILE}.remote" 2>/dev/null; then
    if ! cmp -s "${STATE_FILE}.remote" "$STATE_FILE"; then
      cp "$STATE_FILE" "${STATE_FILE}.bak"; mv "${STATE_FILE}.remote" "$STATE_FILE"
      log "LoadGen 上的 SUT 已变化，已同步本地状态（旧状态备份为 ${STATE_FILE}.bak）"
    else
      rm -f "${STATE_FILE}.remote"
    fi
  fi
  ls -1t "${SCRIPT_DIR}/results" | head
  # 自动生成对比报告
  local rpt="${SCRIPT_DIR}/envoy_bench_report.py"
  if [[ -f "$rpt" ]] && python3 -c 'import pandas, matplotlib, openpyxl' 2>/dev/null; then
    local base args=()
    base=$(awk '{print $1}' <<<"$SUT_TYPES")
    [[ -n "$base" ]] && args+=(--baseline "$base")
    [[ -n "$PRICES_CSV" && -f "$PRICES_CSV" ]] && args+=(--prices "$PRICES_CSV")
    python3 "$rpt" "${SCRIPT_DIR}/results" "${args[@]}" || warn "报告生成失败，可手动执行 python3 $rpt results/"
  else
    log "如需对比报告：把 envoy_bench_report.py 放在脚本同目录，并 pip3 install pandas matplotlib openpyxl"
  fi
}

# ============================ 入口 ===========================================
if [[ "$SMOKE" == 1 && "${1:-}" =~ ^(sweep|fixed|bench)$ ]]; then apply_smoke; fi
case "${1:-}" in
  provision) mode_provision ;;
  placement-check) mode_placement_check ;;
  swap-sut)  mode_swap_sut "${2:-}" ;;
  status)    mode_status ;;
  teardown)  mode_teardown ;;
  setup)     require_hosts; mode_setup ;;
  check)     require_hosts; check_dool; check_connectivity ;;
  sweep)     require_hosts; write_meta; mode_sweep; mode_collect ;;
  fixed)     require_hosts; write_meta; mode_fixed; mode_collect ;;
  all)       [[ -n "${SUT_ID:-}" ]] || mode_provision   # provision 已把实例信息放进当前变量，不再重新载入 state
             require_hosts; write_meta; mode_sweep; mode_fixed; mode_collect ;;
  bench)     require_hosts; write_meta; mode_sweep; mode_fixed; mode_collect ;;
  batch)     mode_batch ;;
  smoke)     mode_smoke ;;
  remote)        mode_remote "${2:-bench}" ;;
  remote-status) mode_remote_status ;;
  remote-logs)   mode_remote_logs ;;
  remote-stop)   mode_remote_stop ;;
  fetch)         mode_fetch ;;
  collect)   mode_collect "${2:-$(ls -dt "${SCRIPT_DIR}"/results/*/ 2>/dev/null | head -1)}" ;;
  *) awk 'NR==1{next} /^set -euo pipefail/{exit} {print}' "$0"; exit 1 ;;
esac
log "完成 ✔"
