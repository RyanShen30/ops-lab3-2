#!/usr/bin/env bash
# 选做 O6：两台主机。实例（固定 3 个，核 2）始终在本机；loadgen、lbd 分别放在本机或第二台主机上，
# 负载均为 172 请求/秒（2C），两个 90 秒的阶段：第 1 阶段不注入（比较稳态延迟），第 2 阶段第 100 秒注入一次 2 秒的中断。
#   o6-local    loadgen、lbd 都在本机（对照，同 c2-default）                 第 100 秒 pause all 2
#   o6-client   loadgen 在第二台，经内网访问本机的 lbd（放通本机的 8080）    第 100 秒 pause all 2
#   o6-lb       loadgen、lbd 都在第二台，lbd 经内网转发到本机的实例          第 100 秒 pause all 2
#   o6-lb-drop  同 o6-lb；注入改为真实的网络中断：丢弃两台之间实例端口的包 2 秒 第 100 秒 drop all 2
#
# 实例监听本机的内网地址（scaler -host）。本机用 iptables 只允许第二台主机访问 8080 与实例端口（相当于安全组只对
# 第二台的内网地址放通），结束时删除这些规则。第二台主机上的 lbd 只监听它自己的 127.0.0.1；它的管理接口经
# ssh -L 转发到本机的 127.0.0.1:8090，scaler 和 Prometheus 照常使用，不另开端口。
#
# 用法（仓库根目录；node_exporter、Prometheus 已经启动；需要 root）：sudo scripts/o6.sh [名字…]
# 环境变量：PEER_IP（第二台主机，默认 192.168.0.179）、SELF_IP（本机，默认 192.168.0.227）、SSH_KEY、REMOTE_DIR
set -euo pipefail
cd "$(dirname "$0")/.."
user=${SUDO_USER:?请用 sudo 运行}
home=$(getent passwd "$user" | cut -d: -f6)
PEER_IP=${PEER_IP:-192.168.0.179}
SELF_IP=${SELF_IP:-192.168.0.227}
SSH_KEY=${SSH_KEY:-$home/.ssh/lab2_b_ed25519}
REMOTE_DIR=${REMOTE_DIR:-lab3-o6}
peer=$user@$PEER_IP
LOAD=172@90s,172@90s
URL_PATH=/api/courses/1
names=("$@")
[ ${#names[@]} -gt 0 ] || names=(o6-local o6-client o6-lb o6-lb-drop)

as_user() { runuser -u "$user" -- "$@"; }
rsh() { as_user ssh -n -i "$SSH_KEY" -o BatchMode=yes "$peer" "$@"; }
inject() { HOST=$SELF_IP scripts/inject.sh "$@" || echo "inject.sh $* 返回非零" >&2; }
at() { # 等到负载开始后第 $1 秒
  local start wait
  start=$(cat data/run-start)
  wait=$((start + $1 - $(date +%s)))
  [ "$wait" -le 0 ] || sleep "$wait"
}
up_count() { curl -fsS -m 2 http://127.0.0.1:8090/backends 2>/dev/null | grep -o '"up": *true' | wc -l; }
wait_up() {
  for _ in $(seq 300); do
    [ "$(up_count)" -ge 3 ] && return 0
    sleep 1
  done
  echo "3 个实例 300 s 内没有全部被 lbd 判为健康" >&2
  return 1
}

# ---- 本机防火墙：8080 与实例端口只对第二台主机放通（eth0 上，本机回环不受影响）
fw_on() {
  iptables -N LAB3-O6 2>/dev/null || iptables -F LAB3-O6
  iptables -A LAB3-O6 -s "$PEER_IP" -j RETURN
  iptables -A LAB3-O6 -j DROP
  iptables -C INPUT -p tcp -m multiport --dports 8080,8101:8104 -d "$SELF_IP" ! -i lo -j LAB3-O6 2>/dev/null ||
    iptables -I INPUT -p tcp -m multiport --dports 8080,8101:8104 -d "$SELF_IP" ! -i lo -j LAB3-O6
}
fw_off() {
  iptables -D INPUT -p tcp -m multiport --dports 8080,8101:8104 -d "$SELF_IP" ! -i lo -j LAB3-O6 2>/dev/null || true
  iptables -F LAB3-O6 2>/dev/null || true
  iptables -X LAB3-O6 2>/dev/null || true
  # inject.sh drop 中途被打断时留下的规则
  while iptables -S | grep -q 'lab3-drop'; do
    rule=$(iptables -S | grep 'lab3-drop' | head -n 1 | sed 's/^-A /-D /')
    eval "iptables $rule"
  done
}

# ---- lbd：本机或第二台
TUNNEL_ARG=127.0.0.1:8090:127.0.0.1:8090
# 停掉转发：$tunnel 是 runuser 的进程号，它收到 SIGTERM 不会转给 ssh，所以按命令行找到 ssh 本身
kill_tunnel() {
  local p
  for p in $(pgrep -x ssh); do
    tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q -- "-L $TUNNEL_ARG" && kill "$p" 2>/dev/null
  done
  [ -z "${tunnel:-}" ] || wait "$tunnel" 2>/dev/null || true
  tunnel=
}
stop_lbd() {
  pkill -INT -x lbd 2>/dev/null || true
  rsh "pkill -INT -x lbd" 2>/dev/null || true
  kill_tunnel
  sleep 2
}
start_lbd_local() { # $1 业务监听地址
  as_user bash -c "nohup setsid taskset -c 0-1 bin/lbd -addr $1 >>data/lbd.log 2>&1 </dev/null &"
  sleep 1
}
start_lbd_peer() {
  rsh "cd $REMOTE_DIR && mkdir -p data && (nohup setsid taskset -c 0-1 bin/lbd >>data/lbd.log 2>&1 </dev/null &)"
  as_user ssh -n -i "$SSH_KEY" -o BatchMode=yes -o ExitOnForwardFailure=yes -N -L "$TUNNEL_ARG" "$peer" &
  tunnel=$!
  sleep 2
}

cleanup() {
  set +e
  echo "== $(date +%T) 清理：停止 scaler、lbd、转发，删除防火墙规则"
  [ -z "${scaler_pid:-}" ] || { kill -INT "$scaler_pid"; wait "$scaler_pid"; }
  stop_lbd
  fw_off
  iptables -S | grep -E 'LAB3-O6|lab3-drop' && echo "警告：还有残留的规则" >&2
}
trap cleanup EXIT

echo "== $(date +%T) 复制 loadgen、lbd 到 $peer:$REMOTE_DIR/bin/"
rsh "mkdir -p $REMOTE_DIR/bin $REMOTE_DIR/data $REMOTE_DIR/runs"
as_user scp -q -i "$SSH_KEY" bin/loadgen bin/lbd "$peer:$REMOTE_DIR/bin/"
stop_lbd
fw_on
start_lbd_local 127.0.0.1:8080
echo "== $(date +%T) 启动 scaler：3 个实例，核 2，监听 $SELF_IP"
taskset -c 0-1 bin/scaler -mode fixed -replicas 3 -cpus 2 -host "$SELF_IP" >data/scaler-o6.log 2>&1 &
scaler_pid=$!
wait_up

for name in "${names[@]}"; do
  case $name in
    o6-local)
      stop_lbd; start_lbd_local 127.0.0.1:8080
      env_run=(GEN_HOST= LB_HOST=) url=http://127.0.0.1:8080$URL_PATH ;;
    o6-client)
      stop_lbd; start_lbd_local "$SELF_IP:8080"
      env_run=(GEN_HOST="$peer" LB_HOST=) url=http://$SELF_IP:8080$URL_PATH ;;
    o6-lb | o6-lb-drop)
      stop_lbd; start_lbd_peer
      env_run=(GEN_HOST="$peer" LB_HOST="$peer") url=http://127.0.0.1:8080$URL_PATH ;;
    *) echo "不认识的名字 $name" >&2; exit 1 ;;
  esac
  wait_up
  sleep 5 # 让新的 lbd 至少有几轮健康检查都成功
  echo "== $(date +%T) $name：3 个实例已健康，开始加压（${env_run[*]}）"
  before=$(stat -c %Y data/run-start 2>/dev/null || echo 0)
  as_user env "${env_run[@]}" PEER="$peer" SELF_IP="$SELF_IP" SSH_KEY="$SSH_KEY" REMOTE_DIR="$REMOTE_DIR" GEN_CPUS=0-1 \
    scripts/run3-o6.sh "$name" -url "$url" -plan "$LOAD" >"data/run3-$name.log" 2>&1 &
  run=$!
  for _ in $(seq 100); do
    [ "$(stat -c %Y data/run-start 2>/dev/null || echo 0)" -gt "$before" ] && break
    sleep 0.2
  done
  case $name in
    o6-lb-drop) at 100 && inject drop all 2 "$PEER_IP" ;;
    *) at 100 && inject pause all 2 ;;
  esac
  wait "$run" || { echo "run3-o6.sh 失败，见 data/run3-$name.log" >&2; exit 1; }
  cp data/scaler-o6.log "runs/$name/scaler.log"
  { echo "# 本机这次运行时的防火墙规则（iptables -S INPUT、LAB3-O6）"; iptables -S INPUT; iptables -S LAB3-O6; } >"runs/$name/firewall.txt"
  chown "$user:" "runs/$name/scaler.log" "runs/$name/firewall.txt"
  echo "== $(date +%T) $name 完成"
  sleep 5
done
echo "== $(date +%T) 全部完成"
