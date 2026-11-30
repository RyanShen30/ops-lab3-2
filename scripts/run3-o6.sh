#!/usr/bin/env bash
# 选做 O6：scripts/run3.sh 的两台主机版。loadgen、lbd 可以放在第二台主机（GEN_HOST、LB_HOST）上，实例仍在本机。
# 其余与 run3.sh 相同：加压并逐秒记录，结束后把 lbd 的事件、scaler 的决策与实例记录、注入记录放进 runs/<名字>/，
# 再用 lab3sum 汇总。另外记下两台主机之间的网络情况。
#
# 用法（仓库根目录；Prometheus、scaler 已在本机启动；lbd 已在 LB_HOST 或本机启动）：
#   GEN_HOST=wsd@192.168.0.179 LB_HOST=wsd@192.168.0.179 scripts/run3-o6.sh <名字> <loadgen 参数…>
# loadgen 的 -url 按 loadgen 所在主机的视角写，例如 loadgen 与 lbd 都在第二台时是 http://127.0.0.1:8080/…
#
# 与 run3.sh 不同的文件：
#   steps.csv  timeline.csv  loadgen.log  在 GEN_HOST 上生成后复制回来
#   lbd-events.csv           LB_HOST 上 lbd 的事件日志（同样只取开始前 10 分钟以来的行）
#   ping.txt                 第二台主机每 0.2 s ping 一次本机的内网地址（ICMP，不受 inject.sh drop 的影响）
#   nstat-<主机>.txt         两台主机负载前后的 TCP/IP 计数（nstat -az）与差值（重传、超时、收发字节）
#   mpstat-<主机>.txt        两台主机负载期间每秒每核的 CPU（mpstat -P ALL 1）
#
# 环境变量：
#   GEN_HOST   loadgen 所在的主机（ssh 目标）；空表示本机
#   LB_HOST    lbd 所在的主机（ssh 目标）；空表示本机。lbd 的管理接口仍经 LB（默认 http://127.0.0.1:8090）访问，
#              第二台主机上的 lbd 用 ssh -L 转发到本机的 127.0.0.1:8090，scaler 与 Prometheus 照常使用
#   PEER       第二台主机（ssh 目标），用于 ping、nstat、mpstat；默认取 GEN_HOST 或 LB_HOST
#   SELF_IP    本机的内网地址，ping 的目标
#   REMOTE_DIR 第二台主机上放程序与数据的目录（相对于家目录），默认 lab3-o6
#   SSH_KEY    ssh 的私钥，默认 ~/.ssh/lab2_b_ed25519
#   GEN_CPUS、SCALER、SLO、DATA 同 run3.sh
set -euo pipefail

GEN_CPUS=${GEN_CPUS:-0}
LB=${LB:-http://127.0.0.1:8090}
SCALER=${SCALER:-http://127.0.0.1:8091}
SLO=${SLO:-0.2}
DATA=${DATA:-data}
GEN_HOST=${GEN_HOST:-}
LB_HOST=${LB_HOST:-}
PEER=${PEER:-${GEN_HOST:-$LB_HOST}}
SELF_IP=${SELF_IP:-}
REMOTE_DIR=${REMOTE_DIR:-lab3-o6}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/lab2_b_ed25519}

die() { echo "run3-o6.sh：$*" >&2; exit 1; }
rsh() { local h=$1; shift; ssh -n -i "$SSH_KEY" -o BatchMode=yes "$h" "$@"; }

name=${1:-}
if [ -z "$name" ] || [ $# -lt 2 ]; then die "用法：scripts/run3-o6.sh <名字> <loadgen 参数…>"; fi
shift
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "名字只能用字母、数字和 . _ -"
if [ ! -x bin/loadgen ] || [ ! -x bin/lab3sum ]; then die "请在仓库根目录运行，并先 make build"; fi
command -v taskset >/dev/null || die "缺少命令 taskset"
dir=runs/$name
[ ! -e "$dir" ] || die "$dir 已经存在：换一个名字"
lbcfg=$(curl -fsS -m 5 "$LB/config") || die "连不上 lbd（$LB），它启动了吗？"
if [ -n "$PEER" ]; then
  [ -n "$SELF_IP" ] || die "有第二台主机时要给出 SELF_IP（本机的内网地址）"
  rsh "$PEER" true || die "ssh 连不上 $PEER"
fi
if [ -n "$GEN_HOST" ]; then
  rsh "$GEN_HOST" "test -x $REMOTE_DIR/bin/loadgen" || die "$GEN_HOST 上没有 $REMOTE_DIR/bin/loadgen"
fi

mkdir -p "$dir"
where() { if [ -n "$1" ]; then echo "第二台主机 $1（$(rsh "$1" hostname)）"; else echo "本机（$(hostname)）"; fi; }
{
  echo "名字: $name"
  echo "开始: $(date -Iseconds)"
  echo "主机: $(uname -srm)"
  echo "CPU: $(nproc) 个逻辑核；$(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -n 1)"
  echo "内存: $(free -m | awk '/^Mem:/{print $2 " MiB，available " $7 " MiB"}')"
  echo "systemd: $(systemctl --version | head -n 1)"
  echo "loadgen: $(where "$GEN_HOST")，绑定的核 $GEN_CPUS；缺口阈值 ${SLO}s"
  echo "lbd: $(where "$LB_HOST")；管理接口经 $LB"
  if [ -n "$PEER" ]; then
    echo "第二台主机: $(rsh "$PEER" 'echo "$(uname -srm)；$(nproc) 个逻辑核；$(free -m | awk "/^Mem:/{print \$2}") MiB"')"
  fi
  echo "仓库提交: $(git rev-parse --short HEAD 2>/dev/null || echo 无)，未提交的改动 $(git status --porcelain 2>/dev/null | wc -l) 处"
  echo "压测命令: bin/loadgen ${*@Q}"
  echo "lbd /config:"
  echo "$lbcfg"
  echo "lbd /backends:"
  curl -fsS -m 5 "$LB/backends" || true
  echo "scaler /config:"
  curl -fsS -m 5 "$SCALER/config" || echo "（没有运行 scaler）"
  echo "scaler /instances:"
  curl -fsS -m 5 "$SCALER/instances" || true
} >"$dir/meta.txt"

# 负载期间的网络与 CPU 记录。时长按 -plan 估计（加 5 s 余量），只在有第二台主机时记 ping
plan_secs=$(printf '%s\n' "$@" | grep -oE '@[0-9]+s' | tr -dc '0-9\n' | awk '{s += $1} END {print s + 5}')
nstat -az >"$dir/.nstat-a-before" 2>/dev/null || true
[ -z "$PEER" ] || rsh "$PEER" 'nstat -az' >"$dir/.nstat-b-before" 2>/dev/null || true
LC_ALL=C mpstat -P ALL 1 "$plan_secs" >"$dir/mpstat-a.txt" 2>/dev/null &
bg=($!)
if [ -n "$PEER" ]; then
  rsh "$PEER" "LC_ALL=C mpstat -P ALL 1 $plan_secs" >"$dir/mpstat-b.txt" 2>/dev/null &
  bg+=($!)
  rsh "$PEER" "ping -D -i 0.2 -w $plan_secs $SELF_IP" >"$dir/ping.txt" 2>&1 &
  bg+=($!)
fi

start_ms=$(date +%s%3N)
date +%s >"$DATA/run-start"
echo "== loadgen（$(where "$GEN_HOST")；结果写进 $dir/）"
status=0
if [ -n "$GEN_HOST" ]; then
  rsh "$GEN_HOST" "mkdir -p $REMOTE_DIR/runs/$name && cd $REMOTE_DIR && taskset -c $GEN_CPUS bin/loadgen -slo ${SLO}s -stop-below 0 \
    -out runs/$name/steps.csv -timeline runs/$name/timeline.csv ${*@Q}" 2>&1 | tee "$dir/loadgen.log" || status=$?
  scp -q -i "$SSH_KEY" "$GEN_HOST:$REMOTE_DIR/runs/$name/steps.csv" "$GEN_HOST:$REMOTE_DIR/runs/$name/timeline.csv" "$dir/" ||
    die "取不回 $GEN_HOST 上的 steps.csv、timeline.csv"
else
  taskset -c "$GEN_CPUS" bin/loadgen -slo "${SLO}s" -stop-below 0 -out "$dir/steps.csv" -timeline "$dir/timeline.csv" "$@" 2>&1 |
    tee "$dir/loadgen.log" || status=$?
fi
sleep 2
[ "$status" -eq 0 ] || die "loadgen 退出码 $status，见 $dir/loadgen.log"
for p in "${bg[@]}"; do wait "$p" 2>/dev/null || true; done

# 事件只取这次实验开始前 10 分钟以来的行；instances.csv 整个复制，汇总时按负载的时间段裁剪
from=$((start_ms - 600000))
if [ -n "$LB_HOST" ]; then
  rsh "$LB_HOST" "cat $REMOTE_DIR/data/lbd-events.csv" | awk -F, -v a="$from" 'NR == 1 || $1 >= a' >"$dir/lbd-events.csv"
else
  awk -F, -v a="$from" 'NR == 1 || $1 >= a' "$DATA/lbd-events.csv" >"$dir/lbd-events.csv"
fi
for f in decisions.csv marks.csv; do
  [ -f "$DATA/$f" ] && awk -F, -v a="$from" 'NR == 1 || $1 >= a' "$DATA/$f" >"$dir/$f"
done
[ -f "$DATA/instances.csv" ] && cp "$DATA/instances.csv" "$dir/instances.csv"
curl -fsS -m 5 "${LB}/metrics" >"$dir/lbd-metrics-end.txt" || echo "警告：结束时取不到 lbd 的 /metrics" >&2

# nstat：保存前后两份原文，再列出几个计数的差值
nstat_delta() { # $1 之前 $2 之后
  awk 'NR == FNR { if ($1 !~ /^#/) a[$1] = $2; next } $1 !~ /^#/ { printf "%-24s %14d\n", $1, $2 - a[$1] }' "$1" "$2" |
    grep -E '^(IpInReceives|IpOutRequests|IpExtInOctets|IpExtOutOctets|TcpActiveOpens|TcpPassiveOpens|TcpAttemptFails|TcpRetransSegs|TcpOutRsts|TcpExtTCPTimeouts|TcpExtTCPSynRetrans|TcpExtTCPLossProbes|TcpExtTCPSpuriousRTOs) ' || true
}
nstat -az >"$dir/.nstat-a-after" 2>/dev/null || true
{
  echo "# 本机 $(hostname)：负载前后的差值（nstat -az）"
  nstat_delta "$dir/.nstat-a-before" "$dir/.nstat-a-after"
  echo
  echo "# 负载前"
  cat "$dir/.nstat-a-before"
  echo
  echo "# 负载后"
  cat "$dir/.nstat-a-after"
} >"$dir/nstat-a.txt"
if [ -n "$PEER" ]; then
  rsh "$PEER" 'nstat -az' >"$dir/.nstat-b-after" 2>/dev/null || true
  {
    echo "# 第二台主机 $PEER：负载前后的差值（nstat -az）"
    nstat_delta "$dir/.nstat-b-before" "$dir/.nstat-b-after"
    echo
    echo "# 负载前"
    cat "$dir/.nstat-b-before"
    echo
    echo "# 负载后"
    cat "$dir/.nstat-b-after"
  } >"$dir/nstat-b.txt"
fi
rm -f "$dir"/.nstat-*
echo "结束: $(date -Iseconds)" >>"$dir/meta.txt"

bin/lab3sum -dir "$dir" -slo "$SLO" | tee "$dir/summary.md"
echo "完成：$dir"
