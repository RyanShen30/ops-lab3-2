#!/usr/bin/env bash
# 选做 O2：在同一条“开放日”曲线下连续运行三次 B2（信号一），只改现有节点的空位数（scaler 的 -slots）。
#   o2-base    空位不限（即重跑 B2）
#   o2-slots3  现有节点 3 个空位，第 4 个实例要等加节点（-node-wait 240s）
#   o2-slots2  现有节点 2 个空位，两个新实例都要等加节点
#
# 用法（仓库根目录；node_exporter、Prometheus 已经启动；需要 root，因为 scaler 要用 systemd-run）：
#   sudo scripts/o2.sh [名字…]        不给名字时三次都跑
# lbd 没在运行时以普通用户启动它；run3.sh 也以普通用户运行，runs/ 里的文件归普通用户所有。
set -euo pipefail
cd "$(dirname "$0")/.."
user=${SUDO_USER:?请用 sudo 运行}
as_user() { runuser -u "$user" -- "$@"; }

CPU='avg(rate(cgroup_cpu_usage_seconds_total{job="instances"}[15s])) / ${quota}'
PLAN=$(scripts/plan.sh 34 340)
export GEN_CPUS=0-1

declare -A extra=(
  [o2-base]=""
  [o2-slots3]="-slots 3 -node-wait 240s"
  [o2-slots2]="-slots 2 -node-wait 240s"
)
names=("$@")
[ ${#names[@]} -gt 0 ] || names=(o2-base o2-slots3 o2-slots2)

if ! curl -fsS -m 2 http://127.0.0.1:8090/config >/dev/null 2>&1; then
  echo "== 启动 lbd（默认参数）"
  as_user bash -c 'nohup taskset -c 0-1 bin/lbd >>data/lbd.log 2>&1 &'
  sleep 2
fi

ready_count() { curl -fsS -m 2 http://127.0.0.1:8091/instances 2>/dev/null | grep -c '"state": "ready"' || true; }

for name in "${names[@]}"; do
  [ -n "${extra[$name]+x}" ] || { echo "不认识的名字 $name" >&2; exit 1; }
  echo "== $(date +%T) $name：启动 scaler ${extra[$name]}"
  # shellcheck disable=SC2086
  taskset -c 0-1 bin/scaler -mode reactive -min 2 -max 4 -cpus 2 -signal "$CPU" ${extra[$name]} \
    >"data/scaler-$name.log" 2>&1 &
  pid=$!
  for _ in $(seq 300); do
    [ "$(ready_count)" -ge 2 ] && break
    sleep 1
  done
  [ "$(ready_count)" -ge 2 ] || { echo "最少的 2 个实例 300 s 内没有就绪" >&2; kill -INT "$pid"; exit 1; }
  echo "== $(date +%T) $name：2 个实例已就绪，开始加压"
  as_user scripts/run3.sh "$name" -url http://127.0.0.1:8080/api/courses/1 -plan "$PLAN" >"data/run3-$name.log" 2>&1 ||
    echo "run3.sh 失败，见 data/run3-$name.log" >&2
  cp "data/scaler-$name.log" "runs/$name/scaler.log" && chown "$user:" "runs/$name/scaler.log"
  echo "== $(date +%T) $name：停止 scaler"
  kill -INT "$pid"
  wait "$pid" || true
  sleep 10
done
echo "== $(date +%T) 全部完成"
