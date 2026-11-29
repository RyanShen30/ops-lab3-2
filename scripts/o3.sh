#!/usr/bin/env bash
# 选做 O3：写路径 /api/enroll，每笔 fsync（-sync each）。全部实例的数据目录都在 data/ 下，共用一块盘。
#   o3-fsync  不经 lbd：enrolld -bench-fsync 在 data/ 所在的盘上做 2000 次“追加 + fsync”，看单次 fsync 的耗时
#   o3-one    固定 1 个实例，分阶段加压（$RATES，每阶段 20 秒），测单个实例的写能力（类似 B0）
#   o3-four   固定 4 个实例，同样的阶段：加实例能否提高写 TPS
#   o3-qps    B2 的方法，信号二：-mode reactive -min 2 -max 4 -target $CW，到达曲线 $PLAN
#   o3-cpu    B2 的方法，信号一（CPU 利用率，目标 0.7），同一条曲线
#   o3-group  对照：固定 1 个实例，改用组提交（-sync group），同样的阶段
# 每次经 lbd 的运行结束后，用 promsteps 按阶段查询 deploy/queries-o3.txt，写进 runs/<名字>/o3.csv。
#
# 用法（仓库根目录；node_exporter、Prometheus 已经启动；需要 root）：
#   sudo RATES=… CW=… PLAN=… scripts/o3.sh <名字>…
set -euo pipefail
cd "$(dirname "$0")/.."
user=${SUDO_USER:?请用 sudo 运行}
as_user() { runuser -u "$user" -- "$@"; }
export GEN_CPUS=0-1
RATES=${RATES:-100,200,400,600,800,1000}
ARGS="-warmup 60s -work 1000000 -sync each"
BODY='{"student":"s{{seq}}","course":"c1"}'
URL=http://127.0.0.1:8080/api/enroll
CPU='avg(rate(cgroup_cpu_usage_seconds_total{job="instances"}[15s])) / ${quota}'
QPS='sum(rate(lb_requests_total{backend!="none"}[15s])) / count(up{job="instances"} == 1)'
disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE --target data)" 2>/dev/null || true)
[ -n "$disk" ] || disk=vda

if ! curl -fsS -m 2 http://127.0.0.1:8090/config >/dev/null 2>&1; then
  echo "== 启动 lbd（默认参数）"
  as_user bash -c 'nohup taskset -c 0-1 bin/lbd >>data/lbd.log 2>&1 &'
  sleep 2
fi
ready_count() { curl -fsS -m 2 http://127.0.0.1:8091/instances 2>/dev/null | grep -c '"state": "ready"' || true; }

for name in "$@"; do
  if [ "$name" = o3-fsync ]; then
    mkdir -p "runs/$name"
    chown "$user:" "runs/$name"
    as_user mkdir -p data/o3-bench
    { echo "开始: $(date -Iseconds)"; echo "数据目录: data/o3-bench → $(findmnt -no SOURCE,FSTYPE --target data)，盘 $disk"
      echo "命令: bin/enrolld -bench-fsync 2000 -data data/o3-bench"; as_user bin/enrolld -bench-fsync 2000 -data data/o3-bench; } \
      2>&1 | as_user tee "runs/$name/bench-fsync.txt"
    continue
  fi
  iargs=$ARGS
  case $name in
    o3-group) sargs=(-mode fixed -replicas 1); want=1; load=(-rates "$RATES" -step 20s); iargs="-warmup 60s -work 1000000 -sync group" ;;
    o3-one) sargs=(-mode fixed -replicas 1); want=1; load=(-rates "$RATES" -step 20s) ;;
    o3-four) sargs=(-mode fixed -replicas 4); want=4; load=(-rates "$RATES" -step 20s) ;;
    o3-qps) sargs=(-mode reactive -min 2 -max 4 -target "${CW:?需要 CW}" -signal "$QPS"); want=2; load=(-plan "${PLAN:?需要 PLAN}") ;;
    o3-cpu) sargs=(-mode reactive -min 2 -max 4 -signal "$CPU"); want=2; load=(-plan "${PLAN:?需要 PLAN}") ;;
    *) echo "不认识的名字 $name" >&2; exit 1 ;;
  esac
  echo "== $(date +%T) $name：启动 scaler ${sargs[*]}；实例参数 $iargs"
  taskset -c 0-1 bin/scaler "${sargs[@]}" -cpus 2 -args "$iargs" >"data/scaler-$name.log" 2>&1 &
  pid=$!
  for _ in $(seq 300); do
    [ "$(ready_count)" -ge "$want" ] && break
    sleep 1
  done
  [ "$(ready_count)" -ge "$want" ] || { echo "$want 个实例 300 s 内没有就绪" >&2; kill -INT "$pid"; exit 1; }
  echo "== $(date +%T) $name：$want 个实例已就绪，开始加压"
  as_user scripts/run3.sh "$name" -url "$URL" -body "$BODY" "${load[@]}" >"data/run3-$name.log" 2>&1 ||
    echo "run3.sh 失败，见 data/run3-$name.log" >&2
  sleep 5
  as_user bash -c "bin/promsteps -steps runs/$name/steps.csv -queries deploy/queries-o3.txt -var disk=$disk >runs/$name/o3.csv" ||
    echo "promsteps 失败" >&2
  cp "data/scaler-$name.log" "runs/$name/scaler.log" && chown "$user:" "runs/$name/scaler.log"
  echo "== $(date +%T) $name：停止 scaler"
  kill -INT "$pid"
  wait "$pid" || true
  sleep 10
done
echo "== $(date +%T) 全部完成"
