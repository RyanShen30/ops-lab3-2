#!/usr/bin/env bash
# 选做 O5：用 HAProxy 代替 lbd，重做 C1（停止与卡住）和 C3（变慢），每次 172 请求/秒、240 秒，固定 3 个实例。
#   o5-c1      第 60 秒 kill 8102，第 160 秒 pause 8103 20 秒（同 c1-stop）
#   o5-c3      第 60 秒把 8102 的配额调到 12%，第 180 秒调回 25%（同 c3-slow），轮询
#   o5-c3-lc   同 o5-c3，但 HAProxy 用 balance leastconn（HAProxy 没有按延迟的离群摘除，这是它缓解慢实例的做法）
#
# 用法（仓库根目录；node_exporter、Prometheus 已经启动；需要 root）：sudo scripts/o5.sh [名字…]
# 会停掉正在运行的 lbd（它占着 8080），以普通用户启动 HAProxy 与 scripts/haproxy-events.sh；结束后停掉二者。
set -euo pipefail
cd "$(dirname "$0")/.."
user=${SUDO_USER:?请用 sudo 运行}
as_user() { runuser -u "$user" -- "$@"; }
export GEN_CPUS=0-1
STATS="http://127.0.0.1:8095/stats;csv"
LOAD=172@240s
names=("$@")
[ ${#names[@]} -gt 0 ] || names=(o5-c1 o5-c3 o5-c3-lc)

if pgrep -x lbd >/dev/null; then
  echo "== 停止 lbd"
  pkill -INT -x lbd || true
  sleep 2
fi
sed 's/^\( *balance\) roundrobin/\1 leastconn/' deploy/haproxy.cfg >data/haproxy-leastconn.cfg
chown "$user:" data/haproxy-leastconn.cfg

start_haproxy() {
  pkill -x haproxy || true
  sleep 1
  as_user bash -c "nohup taskset -c 0-1 haproxy -db -f '$1' >>data/haproxy.log 2>&1 &"
  sleep 1
  curl -fsS -m 2 "$STATS" >/dev/null || { echo "HAProxy 没有起来，见 data/haproxy.log" >&2; exit 1; }
}
up_count() { curl -fsS -m 2 "$STATS" 2>/dev/null | awk -F, '$1 == "be" && $2 ~ /^s81/ && $18 ~ /^UP/' | wc -l; }
# 注入：systemd 255 的 systemctl kill 在 SIGKILL 之后可能报“Failed to send signal … to auxiliary processes”并返回非零，
# 信号其实已经发出（instances.csv 里有 died）。这里不让它中断整个脚本；pause 之后无论如何再补发一次 SIGCONT。
inject() { scripts/inject.sh "$@" || echo "inject.sh $* 返回非零（见上一行的 systemctl 报错）" >&2; }
# 等到负载开始后第 $1 秒
at() {
  local start
  start=$(cat data/run-start)
  local wait=$((start + $1 - $(date +%s)))
  [ "$wait" -le 0 ] || sleep "$wait"
}

as_user bash -c 'nohup setsid scripts/haproxy-events.sh >>data/haproxy-events.log 2>&1 &'

for name in "${names[@]}"; do
  cfg=deploy/haproxy.cfg
  [ "$name" = o5-c3-lc ] && cfg=data/haproxy-leastconn.cfg
  echo "== $(date +%T) $name：HAProxy 配置 $cfg"
  start_haproxy "$cfg"
  taskset -c 0-1 bin/scaler -mode fixed -replicas 3 -cpus 2 >"data/scaler-$name.log" 2>&1 &
  pid=$!
  for _ in $(seq 300); do
    [ "$(up_count)" -ge 3 ] && break
    sleep 1
  done
  [ "$(up_count)" -ge 3 ] || { echo "3 个实例 300 s 内没有全部被 HAProxy 判为健康" >&2; kill -INT "$pid"; exit 1; }
  echo "== $(date +%T) $name：3 个实例已健康，开始加压"
  before=$(stat -c %Y data/run-start 2>/dev/null || echo 0)
  HAPROXY_CFG=$cfg as_user scripts/run3-haproxy.sh "$name" -url http://127.0.0.1:8080/api/courses/1 -plan "$LOAD" \
    >"data/run3-$name.log" 2>&1 &
  run=$!
  for _ in $(seq 50); do
    [ "$(stat -c %Y data/run-start 2>/dev/null || echo 0)" -gt "$before" ] && break
    sleep 0.2
  done
  case $name in
    o5-c1)
      at 60 && inject kill 8102
      at 160 && inject pause 8103 20
      systemctl kill --signal=SIGCONT lab3-inst-8103.service 2>/dev/null || true
      ;;
    o5-c3 | o5-c3-lc)
      at 60 && inject slow 8102 12
      at 180 && inject restore 8102 25
      ;;
  esac
  wait "$run" || echo "run3-haproxy.sh 失败，见 data/run3-$name.log" >&2
  cp "data/scaler-$name.log" "runs/$name/scaler.log" && chown "$user:" "runs/$name/scaler.log"
  echo "== $(date +%T) $name：停止 scaler"
  kill -INT "$pid"
  wait "$pid" || true
  sleep 10
done
pkill -f scripts/haproxy-events.sh || true
pkill -x haproxy || true
echo "== $(date +%T) 全部完成"
