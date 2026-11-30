#!/usr/bin/env bash
# 选做 O4：在第二台主机上，用同一条“开放日”曲线连续运行两次，比较 scaler 的反应式伸缩与 Kubernetes HPA 的默认行为：
#   o4-scaler  scaler -mode reactive -min 2 -max 4 -signal "$CPU"（同 B2 信号一），实例由 systemd 启动
#   o4-hpa     k3s 的 Deployment + HPA（最少 2、最多 4、CPU 70%，默认 behavior），见 deploy/k8s/enrolld.yaml；
#              scripts/k8s-bridge.py 把 Pod 登记到 lbd，并按 scaler 的格式记录实例与决策
# 两次的负载均衡（lbd 默认参数）、实例规格（25% CPU、128 MiB、核 2、拉镜像 20 s、预热 60 s）、曲线都相同。
#
# 用法（第二台主机上，仓库副本的根目录；已运行 scripts/o4-setup.sh；需要 root）：sudo scripts/o4.sh [名字…]
# 会以普通用户启动 node_exporter、Prometheus（若没有在运行）与 lbd；结束后停掉 lbd、scaler、kubectl proxy、bridge。
set -euo pipefail
cd "$(dirname "$0")/.."
user=${SUDO_USER:?请用 sudo 运行}
as_user() { runuser -u "$user" -- "$@"; }
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
PLAN=${PLAN:-34@120s,34~340@30s,340@300s,340~34@60s,34@120s}
URL=http://127.0.0.1:8080/api/courses/1
CPU='avg(rate(cgroup_cpu_usage_seconds_total{job="instances"}[15s])) / ${quota}'
PROM=http://127.0.0.1:9090
names=("$@")
[ ${#names[@]} -gt 0 ] || names=(o4-scaler o4-hpa)
mkdir -p data runs && chown "$user:" data runs

up_count() { curl -fsS -m 2 http://127.0.0.1:8090/backends 2>/dev/null | grep -o '"up": *true' | wc -l; }
wait_up() { # $1 个实例被 lbd 判为健康
  for _ in $(seq 400); do
    [ "$(up_count)" -ge "$1" ] && return 0
    sleep 1
  done
  echo "$1 个实例 400 s 内没有全部被 lbd 判为健康" >&2
  return 1
}
start_lbd() {
  pkill -INT -x lbd 2>/dev/null || true
  sleep 2
  as_user bash -c "nohup setsid taskset -c 0-1 bin/lbd >>data/lbd.log 2>&1 </dev/null &"
  sleep 1
}
# 负载期间按 1 s 的步长，从 Prometheus 导出 scaler 的信号一（对 o4-hpa 也算，作为 HPA 指标的对照）与被抓取的实例数
export_signal() { # $1 目录
  local dir=$1 a b
  a=$(head -n 2 "$dir/timeline.csv" | tail -n 1 | cut -d, -f2)
  b=$(tail -n 1 "$dir/timeline.csv" | cut -d, -f2)
  python3 -I - "$PROM" "$a" "$b" >"$dir/signal.csv" <<'PY'
import json, sys, urllib.parse, urllib.request
prom, a, b = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
qs = {"cpu_util": 'avg(rate(cgroup_cpu_usage_seconds_total{job="instances"}[15s])) / 0.25',
      "scraped_instances": 'count(up{job="instances"} == 1)'}
cols = {}
for k, q in qs.items():
    u = prom + "/api/v1/query_range?" + urllib.parse.urlencode({"query": q, "start": a, "end": b + 1, "step": 1})
    r = json.load(urllib.request.urlopen(u, timeout=30))["data"]["result"]
    cols[k] = {int(float(t)): v for t, v in (r[0]["values"] if r else [])}
print("sec,unix," + ",".join(qs))
for t in range(a, b + 2):
    print("%d,%d,%s" % (t - a, t, ",".join(cols[k].get(t, "") for k in qs)))
PY
  # 每个实例的 GOMAXPROCS 与 cgroup 的 CPU 上限，核对两种方案的实例规格相同
  python3 -I - "$PROM" "$a" "$b" >"$dir/instances-config.txt" <<'PY'
import json, sys, urllib.parse, urllib.request
prom, a, b = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
print("# 负载期间（%d～%d）Prometheus 中每个实例的 GOMAXPROCS 与 cgroup 的 CPU 上限" % (a, b))
for q in ['max_over_time(go_gomaxprocs{job="instances"}[%ds])' % (b - a + 1),
          'max_over_time(cgroup_cpu_limit_cores{job="instances"}[%ds])' % (b - a + 1)]:
    u = prom + "/api/v1/query?" + urllib.parse.urlencode({"query": q, "time": b})
    print("\n# " + q)
    for x in json.load(urllib.request.urlopen(u, timeout=10))["data"]["result"]:
        print("%s %s" % (x["metric"].get("instance"), x["value"][1]))
PY
}

if ! curl -fsS -m 2 "$PROM/-/ready" >/dev/null 2>&1; then
  echo "== $(date +%T) 启动 node_exporter、Prometheus（核 0–1）"
  as_user bash -c "nohup setsid taskset -c 0-1 tools/node_exporter --web.listen-address=127.0.0.1:9100 >data/node_exporter.log 2>&1 </dev/null &"
  as_user bash -c "nohup setsid taskset -c 0-1 tools/prometheus --config.file=deploy/prometheus.yml --storage.tsdb.path=/dev/shm/lab3-prom-o4 \
    --web.listen-address=127.0.0.1:9090 >data/prometheus.log 2>&1 </dev/null &"
  for _ in $(seq 30); do curl -fsS -m 2 "$PROM/-/ready" >/dev/null 2>&1 && break; sleep 1; done
fi

for name in "${names[@]}"; do
  # 每次都确认 Pod 只在核 2 上（set-property --runtime 在重启后失效）
  systemctl set-property --runtime kubepods.slice AllowedCPUs=2
  start_lbd
  case $name in
    o4-scaler)
      echo "== $(date +%T) $name：启动 scaler"
      taskset -c 0-1 bin/scaler -mode reactive -min 2 -max 4 -cpus 2 -signal "$CPU" >"data/scaler-$name.log" 2>&1 &
      ctl=$!
      wait_up 2
      ;;
    o4-hpa)
      echo "== $(date +%T) $name：kubectl proxy、k8s-bridge.py，部署 Deployment 与 HPA"
      as_user bash -c "nohup setsid taskset -c 0-1 kubectl proxy --address=127.0.0.1 --port=8001 >data/kubectl-proxy.log 2>&1 </dev/null &"
      sleep 2
      taskset -c 0-1 python3 -I scripts/k8s-bridge.py -data data >"data/bridge-$name.log" 2>&1 &
      ctl=$!
      sleep 2
      kubectl apply -f deploy/k8s/enrolld.yaml
      wait_up 2
      # 等 HPA 拿到指标（ScalingActive=True、有 currentMetrics），否则开始时它还不会决策
      for _ in $(seq 120); do
        kubectl get hpa -n lab3 enrolld -o jsonpath='{.status.currentMetrics[0].resource.current.averageValue}' | grep -q . && break
        sleep 1
      done
      ;;
    *) echo "不认识的名字 $name" >&2; exit 1 ;;
  esac
  sleep 5
  echo "== $(date +%T) $name：最少的 2 个实例已健康，开始加压"
  as_user env GEN_CPUS=0-1 scripts/run3.sh "$name" -url "$URL" -plan "$PLAN" >"data/run3-$name.log" 2>&1 ||
    { echo "run3.sh 失败，见 data/run3-$name.log" >&2; exit 1; }
  dir=runs/$name
  export_signal "$dir" || echo "导出 signal.csv 失败" >&2
  case $name in
    o4-scaler)
      cp "data/scaler-$name.log" "$dir/scaler.log"
      kill -INT "$ctl"
      wait "$ctl" || true
      ;;
    o4-hpa)
      start_ms=$(( $(head -n 2 "$dir/timeline.csv" | tail -n 1 | cut -d, -f2) * 1000 - 600000 ))
      for f in hpa-status.csv k8s-metrics.csv; do
        awk -F, -v a="$start_ms" 'NR == 1 || $1 >= a' "data/$f" >"$dir/$f"
      done
      {
        echo "# kubectl get hpa,deployment -n lab3 -o yaml（负载结束时）"
        kubectl get hpa,deployment -n lab3 -o yaml
      } >"$dir/k8s-objects.yaml"
      {
        echo "# kubectl get pods -n lab3 -o wide"
        kubectl get pods -n lab3 -o wide
        echo
        echo "# kubectl get events -n lab3（按时间排序）"
        kubectl get events -n lab3 --sort-by=.lastTimestamp -o custom-columns=FIRST:.firstTimestamp,LAST:.lastTimestamp,COUNT:.count,OBJECT:.involvedObject.name,REASON:.reason,MESSAGE:.message
        echo
        echo "# kubectl describe hpa -n lab3 enrolld"
        kubectl describe hpa -n lab3 enrolld
      } >"$dir/k8s-events.txt"
      {
        echo "# k3s：$(k3s --version | head -n 1)"
        echo "# kube-controller-manager 的参数（k3s 日志）"
        journalctl -u k3s --no-pager | grep -o 'Running kube-controller-manager.*' | tail -n 1
        echo
        echo "# metrics-server 的参数"
        kubectl get deployment -n kube-system metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}'
        echo
        echo
        echo "# Pod 的 cgroup 与分核"
        echo "kubepods.slice AllowedCPUs=$(systemctl show -p AllowedCPUs --value kubepods.slice)，cpuset.cpus.effective=$(cat /sys/fs/cgroup/kubepods.slice/cpuset.cpus.effective)"
        echo "k3s.service AllowedCPUs=$(systemctl show -p AllowedCPUs --value k3s.service)"
      } >"$dir/k8s-config.txt"
      kubectl delete -f deploy/k8s/enrolld.yaml --wait=true
      sleep 5
      kill "$ctl" 2>/dev/null || true
      wait "$ctl" 2>/dev/null || true
      cp "data/bridge-$name.log" "$dir/bridge.log"
      pkill -f 'kubectl proxy --address=127.0.0.1 --port=8001' || true
      ;;
  esac
  chown -R "$user:" "$dir"
  echo "== $(date +%T) $name 完成"
  sleep 10
done
pkill -INT -x lbd || true
echo "== $(date +%T) 全部完成"
