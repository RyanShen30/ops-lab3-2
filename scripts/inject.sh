#!/usr/bin/env bash
# 任务 C 的故障注入。每次注入都在 data/marks.csv 里记一行（时刻、动作、对象），lab3sum 据此算出 lbd 多久发现、多久恢复。
#
# 用法（需要 root；实例是 scaler 启动的 lab3-inst-<端口>）：
#   sudo scripts/inject.sh kill <端口>              SIGKILL 一个实例（停止）
#   sudo scripts/inject.sh pause all|<端口> <秒>     SIGSTOP 暂停，过几秒再 SIGCONT（模拟一次网络抖动）
#   sudo scripts/inject.sh slow <端口> <配额%>       把一个实例的 CPU 配额临时调低（变慢，进程照常响应健康检查）
#   sudo scripts/inject.sh restore <端口> <配额%>    把配额调回去
#   sudo scripts/inject.sh drop all|<端口> <秒> <对端地址>
#                                                    选做 O6：用 iptables 丢弃本机实例端口与对端（另一台主机上的 lbd）
#                                                    之间双向的包，过几秒再删掉规则（真实的网络中断，对照 pause）
#   scripts/inject.sh mark <说明>                    只记一笔，不做任何操作
#
# 环境变量 HOST：实例登记到 lbd 的地址（scaler 的 -host），默认 127.0.0.1；marks.csv 的对象写成 HOST:端口，
# lab3sum 才能与 lbd-events.csv 对上。
set -euo pipefail
DATA=${DATA:-data}
HOST=${HOST:-127.0.0.1}
die() { echo "inject.sh：$*" >&2; exit 1; }

mark() {
  local f=$DATA/marks.csv
  [ -s "$f" ] || echo "unix_ms,time,action,target" >"$f"
  echo "$(date +%s%3N),$(date +%H:%M:%S.%3N),$1,$2" >>"$f"
  echo "已记录：$1 $2"
}
unit() {
  [[ ${1:-} =~ ^[0-9]+$ ]] || die "端口应为数字，例如 8102"
  local u=lab3-inst-$1.service
  systemctl is-active --quiet "$u" || die "$u 没有在运行（systemctl list-units 'lab3-inst-*' 查看）"
  echo "$u"
}

action=${1:-}
case $action in
  kill)
    u=$(unit "${2:-}")
    mark kill "$HOST:$2"
    systemctl kill --signal=SIGKILL "$u"
    ;;
  pause)
    secs=${3:-}
    [[ $secs =~ ^[0-9]+([.][0-9]+)?$ ]] || die "用法：inject.sh pause all|<端口> <秒>"
    if [ "${2:-}" = all ]; then
      mapfile -t units < <(systemctl list-units --plain --no-legend --state=active 'lab3-inst-*' | awk '{print $1}')
      [ ${#units[@]} -gt 0 ] || die "没有在运行的实例"
      target='*'
    else
      units=("$(unit "${2:-}")")
      target=$HOST:$2
    fi
    mark pause "$target"
    for u in "${units[@]}"; do systemctl kill --signal=SIGSTOP "$u"; done
    sleep "$secs"
    for u in "${units[@]}"; do systemctl kill --signal=SIGCONT "$u"; done
    mark resume "$target"
    ;;
  slow | restore)
    q=${3:-}
    [[ $q =~ ^[0-9]+$ ]] || die "用法：inject.sh $action <端口> <配额%>"
    u=$(unit "${2:-}")
    mark "$action" "$HOST:$2"
    systemctl set-property --runtime "$u" "CPUQuota=${q}%"
    ;;
  drop)
    secs=${3:-}
    peer=${4:-}
    [[ $secs =~ ^[0-9]+([.][0-9]+)?$ && $peer =~ ^[0-9.]+$ ]] || die "用法：inject.sh drop all|<端口> <秒> <对端地址>"
    command -v iptables >/dev/null || die "缺少命令 iptables"
    if [ "${2:-}" = all ]; then
      ports=$(systemctl list-units --plain --no-legend --state=active 'lab3-inst-*' | sed -n 's/^lab3-inst-\([0-9]*\)\.service.*/\1/p' | sort -n)
      [ -n "$ports" ] || die "没有在运行的实例"
      ports=$(echo "$ports" | paste -sd,)
      target='*'
    else
      unit "${2:-}" >/dev/null
      ports=$2
      target=$HOST:$2
    fi
    # 入方向：对端发往实例端口的包；出方向：实例端口发回对端的包。规则带注释，便于确认已经删掉
    in_rule=(INPUT -s "$peer" -p tcp -m multiport --dports "$ports" -m comment --comment lab3-drop -j DROP)
    out_rule=(OUTPUT -d "$peer" -p tcp -m multiport --sports "$ports" -m comment --comment lab3-drop -j DROP)
    mark drop "$target"
    iptables -I "${in_rule[@]}"
    iptables -I "${out_rule[@]}"
    sleep "$secs"
    iptables -D "${in_rule[@]}"
    iptables -D "${out_rule[@]}"
    mark resume "$target"
    ;;
  mark)
    shift
    mark mark "${*:-}"
    ;;
  *)
    die "用法：inject.sh kill|pause|slow|restore|drop|mark …（见脚本开头的说明）"
    ;;
esac
