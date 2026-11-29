#!/usr/bin/env bash
# 选做 O5：scripts/run3.sh 的 HAProxy 版。HAProxy 代替 lbd 分发流量，其余与 run3.sh 相同：
# 经 127.0.0.1:8080 加压并逐秒记录，结束后把事件、scaler 的决策与实例记录、注入记录复制进 runs/<名字>/，再用 lab3sum 汇总。
#
# 用法（仓库根目录；HAProxy、scripts/haproxy-events.sh、Prometheus、scaler 已经启动）：
#   scripts/run3-haproxy.sh <名字> <loadgen 的参数…>
#
# 与 run3.sh 不同的文件：
#   lbd-events.csv           由 scripts/haproxy-events.sh 从 HAProxy 的统计页生成（HAProxy 的状态变化），
#                            沿用这个文件名，lab3sum 才能照常计算判定与恢复用时
#   haproxy-stats.csv        负载期间每秒一行/每台的 HAProxy 统计（状态、在途、平均响应时间、5xx、重试、重派）
#   haproxy-stats-end.csv    结束时统计页的原文（代替 lbd-metrics-end.txt）
#   haproxy.cfg              这次运行用的配置
#
# 环境变量：GEN_CPUS（默认 0）、STATS（统计页 CSV，默认 http://127.0.0.1:8095/stats;csv）、
#   HAPROXY_CFG（这次的配置文件，默认 deploy/haproxy.cfg）、SCALER、SLO、DATA，含义同 run3.sh
set -euo pipefail

GEN_CPUS=${GEN_CPUS:-0}
STATS=${STATS:-"http://127.0.0.1:8095/stats;csv"}
HAPROXY_CFG=${HAPROXY_CFG:-deploy/haproxy.cfg}
SCALER=${SCALER:-http://127.0.0.1:8091}
SLO=${SLO:-0.2}
DATA=${DATA:-data}

die() { echo "run3-haproxy.sh：$*" >&2; exit 1; }

name=${1:-}
if [ -z "$name" ] || [ $# -lt 2 ]; then die "用法：scripts/run3-haproxy.sh <名字> <loadgen 参数…>"; fi
shift
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "名字只能用字母、数字和 . _ -"
if [ ! -x bin/loadgen ] || [ ! -x bin/lab3sum ]; then die "请在仓库根目录运行，并先 make build"; fi
command -v taskset >/dev/null || die "缺少命令 taskset"
dir=runs/$name
[ ! -e "$dir" ] || die "$dir 已经存在：换一个名字"
stats=$(curl -fsS -m 5 "$STATS") || die "连不上 HAProxy 的统计页（$STATS），它启动了吗？"
[ -f "$DATA/haproxy-events.csv" ] || die "没有 $DATA/haproxy-events.csv：先启动 scripts/haproxy-events.sh"

mkdir -p "$dir"
cp "$HAPROXY_CFG" "$dir/haproxy.cfg"
{
  echo "名字: $name"
  echo "开始: $(date -Iseconds)"
  echo "主机: $(uname -srm)"
  echo "CPU: $(nproc) 个逻辑核；$(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -n 1)"
  echo "内存: $(free -m | awk '/^Mem:/{print $2 " MiB，available " $7 " MiB"}')"
  echo "systemd: $(systemctl --version | head -n 1)"
  echo "负载均衡: $(haproxy -v 2>/dev/null | head -n 1)；配置 $HAPROXY_CFG（副本 haproxy.cfg）"
  echo "lbd-events.csv: 由 scripts/haproxy-events.sh 从 HAProxy 统计页的状态变化生成，分辨率 0.2 s"
  echo "loadgen: 绑定的核 $GEN_CPUS；缺口阈值 ${SLO}s"
  echo "仓库提交: $(git rev-parse --short HEAD 2>/dev/null || echo 无)，未提交的改动 $(git status --porcelain 2>/dev/null | wc -l) 处"
  echo "压测命令: bin/loadgen ${*@Q}"
  echo "HAProxy 统计页（开始时）:"
  echo "$stats"
  echo "scaler /config:"
  curl -fsS -m 5 "$SCALER/config" || echo "（没有运行 scaler）"
  echo "scaler /instances:"
  curl -fsS -m 5 "$SCALER/instances" || true
} >"$dir/meta.txt"

start_ms=$(date +%s%3N)
date +%s >"$DATA/run-start"
echo "== loadgen（结果写进 $dir/）"
status=0
taskset -c "$GEN_CPUS" bin/loadgen -slo "${SLO}s" -stop-below 0 -out "$dir/steps.csv" -timeline "$dir/timeline.csv" "$@" 2>&1 |
  tee "$dir/loadgen.log" || status=$?
sleep 2
[ "$status" -eq 0 ] || die "loadgen 退出码 $status，见 $dir/loadgen.log"
end_ms=$(date +%s%3N)

# 与 run3.sh 相同：事件只取这次实验开始前 10 分钟以来的行；instances.csv 整个复制
from=$((start_ms - 600000))
awk -F, -v a="$from" 'NR == 1 || $1 >= a' "$DATA/haproxy-events.csv" >"$dir/lbd-events.csv"
awk -F, -v a="$start_ms" -v b="$end_ms" 'NR == 1 || ($1 >= a && $1 <= b)' "$DATA/haproxy-stats.csv" >"$dir/haproxy-stats.csv"
for f in decisions.csv marks.csv; do
  [ -f "$DATA/$f" ] && awk -F, -v a="$from" 'NR == 1 || $1 >= a' "$DATA/$f" >"$dir/$f"
done
[ -f "$DATA/instances.csv" ] && cp "$DATA/instances.csv" "$dir/instances.csv"
curl -fsS -m 5 "$STATS" >"$dir/haproxy-stats-end.csv" || echo "警告：结束时取不到 HAProxy 的统计页" >&2
echo "结束: $(date -Iseconds)" >>"$dir/meta.txt"

bin/lab3sum -dir "$dir" -slo "$SLO" | tee "$dir/summary.md"
echo "完成：$dir"
