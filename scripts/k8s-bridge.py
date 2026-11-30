#!/usr/bin/env python3
"""选做 O4：把 k3s 中 enrolld 的 Pod 接到 lbd 上，并按 scaler 的格式记下实例的一生与伸缩决策。

HPA 代替 scaler 做决策、Deployment 代替 systemd-run 创建实例以后，还缺 scaler 的另外两件事，由本脚本补上：
  1. 把实例登记到 lbd：Pod 的主容器一启动，就以 init=down 登记 <Pod IP>:8080，由 lbd 的健康检查判为健康后才分流量
     （与 scaler 相同）；Pod 被删除时从 lbd 中删掉。lbd 重启后会重新登记。
  2. 记录：data/instances.csv、data/decisions.csv 与 scaler 的格式相同，scripts/run3.sh、lab3sum 照常使用：
       created   Deployment 控制器建出 Pod 对象（本脚本从 watch 收到的时刻）
       started   主容器 enrolld 启动（之前是调度、建沙箱和 20 s 的初始化容器 pull，即“拉镜像”）
       ready     lbd 判为健康（与 scaler 相同）；k8s-ready/k8s-unready 是 Pod 的 Ready 条件，HPA 看的是它
       stopped   Pod 被删除；restarted 是容器重启
     decisions.csv 每当 HPA 的状态变化记一行：signal 为 HPA 看到的平均 CPU 用量 ÷ 0.25 核（即利用率），
     current 为 HPA 的 currentReplicas，ready 为 Ready 的 Pod 数，computed 与 desired 为 desiredReplicas。
     HPA 在控制器内部做决策，看不到每一次“不动”的决策；状态（指标值）每次同步都会变，所以大致每次同步一行。
  另外记下：data/hpa-status.csv（HPA 的状态与 conditions 的原文）、data/k8s-metrics.csv（metrics-server 给出的
  每个 Pod 的 CPU，及其时间戳与窗口，用于计算指标延迟）、data/targets.json（Prometheus 抓取 Pod 的 /metrics）。

用法（k3s 已经运行；kubectl proxy 监听 127.0.0.1:8001；lbd 已经启动）：
  python3 -I scripts/k8s-bridge.py [-data data] [-api http://127.0.0.1:8001] [-lb http://127.0.0.1:8090]
"""
import argparse
import csv
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

NS = "lab3"
SELECTOR = "app=enrolld"
MAIN = "enrolld"
INIT = "pull"
PORT = 8080
QUOTA = 0.25  # 每个 Pod 的 CPU 上限（核），把 HPA 的平均用量换算成利用率


def now_ms():
    return int(time.time() * 1000)


class CSVLog:
    def __init__(self, path, header):
        self.lock = threading.Lock()
        new = not os.path.exists(path) or os.path.getsize(path) == 0
        self.f = open(path, "a", newline="")
        self.w = csv.writer(self.f)
        if new:
            self.w.writerow(header)
            self.f.flush()

    def write(self, row):
        with self.lock:
            self.w.writerow(row)
            self.f.flush()


class Bridge:
    def __init__(self, a):
        self.api, self.lb, self.data = a.api.rstrip("/"), a.lb.rstrip("/"), a.data
        self.started = time.time()
        self.lock = threading.Lock()
        self.pods = {}  # uid -> 状态
        self.inst = CSVLog(os.path.join(self.data, "instances.csv"),
                           ["unix_ms", "time", "t_run", "instance", "version", "event", "detail"])
        self.dec = CSVLog(os.path.join(self.data, "decisions.csv"),
                          ["unix_ms", "time", "t_run", "signal", "current", "ready", "min", "max", "computed", "desired", "action"])
        self.hpa = CSVLog(os.path.join(self.data, "hpa-status.csv"),
                          ["unix_ms", "time", "t_run", "current_replicas", "desired_replicas", "utilization_pct", "average_value",
                           "last_scale_time", "conditions"])
        self.met = CSVLog(os.path.join(self.data, "k8s-metrics.csv"),
                          ["unix_ms", "time", "t_run", "pod", "addr", "metric_timestamp", "window", "cpu_cores", "age_s"])

    # ---- 工具
    def t_run(self, ms):
        p = os.path.join(self.data, "run-start")
        try:
            if os.path.getmtime(p) < self.started:
                return ""
            with open(p) as f:
                start = int(f.read().strip())
        except (OSError, ValueError):
            return ""
        return "%.1f" % (ms / 1000 - start)

    def stamp(self, ms):
        return [str(ms), time.strftime("%H:%M:%S", time.localtime(ms / 1000)) + ".%03d" % (ms % 1000), self.t_run(ms)]

    def get(self, url, timeout=5):
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return json.load(r)

    def lb_call(self, method, path):
        try:
            req = urllib.request.Request(self.lb + path, method=method)
            urllib.request.urlopen(req, timeout=3).read()
            return True
        except (urllib.error.URLError, OSError) as e:
            print("lbd %s %s：%s" % (method, path, e), file=sys.stderr)
            return False

    def log(self, p, ev, detail):
        ms = now_ms()
        self.inst.write(self.stamp(ms) + [p["name"], "v1", ev, detail])
        print("%s %s %s %s" % (time.strftime("%H:%M:%S"), p["name"], ev, detail), flush=True)

    def write_targets(self):
        with self.lock:
            targets = sorted(p["addr"] for p in self.pods.values() if p.get("addr") and p["started"] and not p["gone"])
        path = os.path.join(self.data, "targets.json")
        with open(path + ".tmp", "w") as f:
            json.dump([{"targets": targets, "labels": {"group": "lab3"}}], f, indent=2)
        os.replace(path + ".tmp", path)

    # ---- Pod
    def on_pod(self, typ, pod):
        md, st = pod["metadata"], pod.get("status", {})
        uid = md["uid"]
        with self.lock:
            p = self.pods.get(uid)
            if p is None:
                if typ == "DELETED" or md.get("deletionTimestamp"):
                    return
                p = {"name": md["name"], "addr": "", "started": False, "ready_lb": False, "k8s_ready": None, "restarts": 0,
                     "init": "", "gone": False, "registered": 0.0}
                self.pods[uid] = p
                self.log(p, "created", "Deployment 建出 Pod（creationTimestamp %s）" % md.get("creationTimestamp", ""))
        changed_targets = False
        init = next((c for c in st.get("initContainerStatuses") or [] if c["name"] == INIT), None)
        if init:
            state = next(iter(init.get("state", {})), "")
            if state != p["init"]:
                p["init"] = state
                if state == "running":
                    sched = next((c for c in st.get("conditions") or [] if c["type"] == "PodScheduled"), {})
                    self.log(p, "pulling", "初始化容器 pull 开始（模拟拉镜像 20 s）；调度于 %s，节点 %s" % (
                        sched.get("lastTransitionTime", ""), pod["spec"].get("nodeName", "")))
                elif state == "terminated":
                    self.log(p, "pulled", "初始化容器 pull 结束（%s）" % init["state"]["terminated"].get("finishedAt", ""))
        main = next((c for c in st.get("containerStatuses") or [] if c["name"] == MAIN), None)
        if st.get("podIP") and not p["addr"]:
            p["addr"] = "%s:%d" % (st["podIP"], PORT)
        if main and "running" in main.get("state", {}) and not p["started"] and p["addr"] and not p["gone"]:
            p["started"] = True
            self.log(p, "started", "主容器已启动，预热中；%s（startedAt %s）" % (p["addr"], main["state"]["running"].get("startedAt", "")))
            self.lb_call("POST", "/backends?init=down&addr=" + urllib.parse.quote(p["addr"]))
            p["registered"] = time.time()
            changed_targets = True
        if main and main.get("restartCount", 0) > p["restarts"]:
            p["restarts"] = main["restartCount"]
            self.log(p, "restarted", "容器第 %d 次重启" % p["restarts"])
        ready = next((c["status"] == "True" for c in st.get("conditions") or [] if c["type"] == "Ready"), None)
        if ready is not None and ready != p["k8s_ready"] and (p["k8s_ready"] is not None or ready):
            self.log(p, "k8s-ready" if ready else "k8s-unready", "Pod 的 Ready 条件为 %s" % ready)
        if ready is not None:
            p["k8s_ready"] = ready
        if (typ == "DELETED" or md.get("deletionTimestamp")) and not p["gone"]:
            p["gone"] = True
            if p["addr"]:
                self.lb_call("DELETE", "/backends?addr=" + urllib.parse.quote(p["addr"]))
            self.log(p, "stopped", "Pod 被删除（%s）" % ("DELETED" if typ == "DELETED" else "deletionTimestamp"))
            changed_targets = True
        if changed_targets:
            self.write_targets()

    def watch_pods(self):
        base = "%s/api/v1/namespaces/%s/pods?labelSelector=%s" % (self.api, NS, urllib.parse.quote(SELECTOR))
        while True:
            try:
                lst = self.get(base)
                for pod in lst["items"]:
                    self.on_pod("ADDED", pod)
                rv = lst["metadata"]["resourceVersion"]
                url = base + "&watch=1&allowWatchBookmarks=false&timeoutSeconds=3600&resourceVersion=" + rv
                with urllib.request.urlopen(url, timeout=3700) as r:
                    for line in r:
                        ev = json.loads(line)
                        if ev.get("type") == "ERROR":
                            break
                        self.on_pod(ev["type"], ev["object"])
            except Exception as e:  # noqa: BLE001 断开后重新 list + watch
                print("watch pods：%s" % e, file=sys.stderr)
                time.sleep(1)

    # ---- lbd 的健康判定
    def poll_lbd(self):
        while True:
            time.sleep(0.25)
            try:
                bs = self.get(self.lb + "/backends", timeout=2)
            except Exception:  # noqa: BLE001 lbd 没有运行
                continue
            up = {b["addr"]: b["up"] for b in bs}
            with self.lock:
                pods = list(self.pods.values())
            for p in pods:
                if not p["started"] or p["gone"]:
                    continue
                if p["addr"] not in up:
                    if time.time() - p["registered"] > 3:
                        self.log(p, "registered", "lbd 里没有它（lbd 重启过？），重新登记，等健康检查")
                        self.lb_call("POST", "/backends?init=down&addr=" + urllib.parse.quote(p["addr"]))
                        p["registered"] = time.time()
                    continue
                if up[p["addr"]] and not p["ready_lb"]:
                    p["ready_lb"] = True
                    self.log(p, "ready", "lbd 判为健康")
                elif not up[p["addr"]] and p["ready_lb"]:
                    p["ready_lb"] = False
                    self.log(p, "unready", "lbd 判为不健康")

    # ---- HPA
    def poll_hpa(self):
        url = "%s/apis/autoscaling/v2/namespaces/%s/horizontalpodautoscalers/%s" % (self.api, NS, MAIN)
        last, last_desired = None, None
        while True:
            time.sleep(0.5)
            try:
                h = self.get(url, timeout=3)
            except Exception:  # noqa: BLE001 还没有 HPA
                continue
            st, spec = h.get("status", {}), h["spec"]
            cur = next((m["resource"]["current"] for m in st.get("currentMetrics") or []
                        if m.get("type") == "Resource" and m["resource"]["name"] == "cpu"), {})
            util, avg = cur.get("averageUtilization"), cur.get("averageValue", "")
            conds = "; ".join("%s=%s %s: %s" % (c["type"], c["status"], c.get("reason", ""), c.get("message", ""))
                              for c in st.get("conditions") or [])
            key = (st.get("currentReplicas"), st.get("desiredReplicas"), util, avg, st.get("lastScaleTime"), conds)
            if key == last:
                continue
            last = key
            ms = now_ms()
            self.hpa.write(self.stamp(ms) + [st.get("currentReplicas", ""), st.get("desiredReplicas", ""), "" if util is None else util,
                                             avg, st.get("lastScaleTime", ""), conds])
            sig = "%.3f" % (cores(avg) / QUOTA) if avg else ""
            with self.lock:
                nready = sum(1 for p in self.pods.values() if p["k8s_ready"] and not p["gone"])
            d = st.get("desiredReplicas", "")
            action = "none"
            if last_desired is not None and d != last_desired:
                action = "scale %s→%s（HPA）" % (last_desired, d)
            last_desired = d
            self.dec.write(self.stamp(ms) + [sig, st.get("currentReplicas", ""), nready, spec.get("minReplicas", ""),
                                             spec.get("maxReplicas", ""), d, d, action])

    # ---- metrics-server
    def poll_metrics(self):
        url = "%s/apis/metrics.k8s.io/v1beta1/namespaces/%s/pods?labelSelector=%s" % (self.api, NS, urllib.parse.quote(SELECTOR))
        seen = {}
        while True:
            time.sleep(1)
            try:
                items = self.get(url, timeout=3)["items"]
            except Exception:  # noqa: BLE001 metrics-server 暂时不可用
                continue
            ms = now_ms()
            with self.lock:
                addr = {p["name"]: p["addr"] for p in self.pods.values()}
            for it in items:
                name, ts = it["metadata"]["name"], it.get("timestamp", "")
                if seen.get(name) == ts:
                    continue
                seen[name] = ts
                cpu = sum(cores(c["usage"]["cpu"]) for c in it.get("containers", []) if c["name"] == MAIN)
                age = ms / 1000 - rfc3339(ts) if ts else ""
                self.met.write(self.stamp(ms) + [name, addr.get(name, ""), ts, it.get("window", ""), "%.4f" % cpu,
                                                 "%.1f" % age if age != "" else ""])


def cores(q):
    """Kubernetes 的 CPU 数量（例如 212m、123456789n、1）换成核。"""
    q = str(q)
    for suf, mul in (("n", 1e-9), ("u", 1e-6), ("m", 1e-3)):
        if q.endswith(suf):
            return float(q[:-1]) * mul
    return float(q) if q else 0.0


def rfc3339(s):
    """2026-11-30T05:01:02Z 这种时间戳换成 Unix 秒（metrics-server 的时间戳精确到秒）。"""
    import calendar
    s = s.rstrip("Z")
    frac = 0.0
    if "." in s:
        s, f = s.split(".", 1)
        frac = float("0." + f)
    return calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%S")) + frac


def main():
    ap = argparse.ArgumentParser(description="选做 O4：k3s 的 Pod 与 lbd 之间的桥，并按 scaler 的格式记录")
    ap.add_argument("-data", default="data")
    ap.add_argument("-api", default="http://127.0.0.1:8001", help="kubectl proxy 的地址")
    ap.add_argument("-lb", default="http://127.0.0.1:8090", help="lbd 的管理接口")
    a = ap.parse_args()
    os.makedirs(a.data, exist_ok=True)
    b = Bridge(a)
    for fn in (b.watch_pods, b.poll_lbd, b.poll_hpa, b.poll_metrics):
        threading.Thread(target=fn, daemon=True).start()
    print("k8s-bridge：Pod → lbd %s；记录写进 %s/" % (a.lb, a.data), flush=True)
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
