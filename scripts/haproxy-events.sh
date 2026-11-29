#!/usr/bin/env bash
# 选做 O5：每 0.2 s 读一次 HAProxy 的统计页（CSV）。
#   data/haproxy-events.csv  后端状态的变化，格式与 lbd 的事件日志相同（unix_ms,time,backend,event,detail），
#                            event 为 added、down、up，lab3sum 据此算判定与恢复用时
#   data/haproxy-stats.csv   每秒一行/每台：状态、在途、HAProxy 统计的平均响应时间（最近 1024 个请求）、5xx、重试与重派
# 用法（仓库根目录，HAProxy 已经启动）：scripts/haproxy-events.sh [统计页的 CSV 地址]；Ctrl-C 结束
# 判定时刻的分辨率为 0.2 s。HAProxy 的状态 “UP 1/3” 表示仍为健康、已连续失败 1 次，“DOWN 1/2” 表示仍为不健康、
# 已连续成功 1 次，所以按第一个词判断健康与否。
set -euo pipefail
STATS=${1:-"http://127.0.0.1:8095/stats;csv"}
DATA=${DATA:-data}
ev=$DATA/haproxy-events.csv
snap=$DATA/haproxy-stats.csv
[ -s "$ev" ] || echo "unix_ms,time,backend,event,detail" >"$ev"
[ -s "$snap" ] || echo "unix_ms,time,backend,status,scur,qcur,rtime_ms,ttime_ms,stot,hrsp_5xx,econ,eresp,wretr,wredis,chkfail,check_status,check_duration_ms" >"$snap"

declare -A state
last_snap=0
while :; do
  now=$(date +%s%3N)
  if ! csv=$(curl -fsS -m 1 "$STATS" 2>/dev/null); then
    sleep 0.2
    continue
  fi
  t=$(date -d "@${now:0:10}.${now:10:3}" +%H:%M:%S.%3N)
  # 每台后端一行：端口|状态|在途|排队|rtime|ttime|累计|5xx|连接错误|响应错误|重试|重派|检查失败|检查结果|检查耗时|最后一次检查的说明
  while IFS='|' read -r port status scur qcur rtime ttime stot h5 econ eresp wretr wredis chkfail cst cdur lastchk; do
    addr=127.0.0.1:$port
    lastchk=${lastchk//\"/}
    up=down
    [[ $status == UP* || $status == "no check" ]] && up=up
    if [ -z "${state[$addr]+x}" ]; then
      echo "$now,$t,$addr,added,init=$up" >>"$ev"
    elif [ "${state[$addr]}" != "$up" ]; then
      echo "$now,$t,$addr,$up,\"$status；$cst $lastchk\"" >>"$ev"
    fi
    state[$addr]=$up
    if [ $((now - last_snap)) -ge 1000 ]; then
      echo "$now,$t,$addr,$status,$scur,$qcur,$rtime,$ttime,$stot,$h5,$econ,$eresp,$wretr,$wredis,$chkfail,$cst,$cdur" >>"$snap"
    fi
  done < <(awk -F, '
    NR == 1 { sub(/^# /, ""); for (i = 1; i <= NF; i++) col[$i] = i; next }
    $1 == "be" && $2 != "BACKEND" {
      port = $2; sub(/^s/, "", port)
      printf "%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n", port, $col["status"], $col["scur"], $col["qcur"],
        $col["rtime"], $col["ttime"], $col["stot"], $col["hrsp_5xx"], $col["econ"], $col["eresp"], $col["wretr"],
        $col["wredis"], $col["chkfail"], $col["check_status"], $col["check_duration"], $col["last_chk"]
    }' <<<"$csv")
  [ $((now - last_snap)) -ge 1000 ] && last_snap=$now
  sleep 0.2
done
