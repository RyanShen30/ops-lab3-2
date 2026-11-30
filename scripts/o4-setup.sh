#!/usr/bin/env bash
# 选做 O4：在第二台主机上离线安装 k3s，并按实验的分核表把 Pod 与 k3s 本身分开。需要 root。
#
# 用法（第二台主机上，仓库副本的根目录；k3s 的文件已经复制到 DL 目录）：
#   sudo DL=~/o4-dl scripts/o4-setup.sh
# DL 中要有：k3s（二进制）、k3s-airgap-images-amd64.tar.zst、sha256sum-amd64.txt、install.sh（https://get.k3s.io）、
#           enrolld-v1.tar（docker save lab3/enrolld:v1，见 deploy/k8s/Dockerfile）
#
# 分核（4 核主机）：核 0–1 loadgen、lbd、Prometheus、node_exporter、kubectl proxy、k8s-bridge.py；
#                  核 2 全部 Pod（kubepods.slice 的 AllowedCPUs，与 scaler -cpus 2 相同）；
#                  核 3 k3s 本身（API 服务器、控制器、调度器、kubelet、containerd，k3s.service 的 AllowedCPUs）。
# 不装 traefik、servicelb、local-storage（用不到）；metrics-server 保留，HPA 的 CPU 指标来自它。
set -euo pipefail
DL=${DL:?请用 DL=<目录> 指定 k3s 文件所在的目录}
NODE_IP=${NODE_IP:-$(hostname -I | awk '{print $1}')}
[ "$(id -u)" -eq 0 ] || { echo "需要 root" >&2; exit 1; }
cd "$DL"
grep -E ' (k3s|k3s-airgap-images-amd64.tar.zst)$' sha256sum-amd64.txt | sha256sum -c

if ! command -v k3s >/dev/null || ! systemctl is-active --quiet k3s; then
  install -m 0755 k3s /usr/local/bin/k3s
  mkdir -p /var/lib/rancher/k3s/agent/images /etc/systemd/system/k3s.service.d
  cp k3s-airgap-images-amd64.tar.zst /var/lib/rancher/k3s/agent/images/
  printf '[Service]\n# 选做 O4：k3s 本身只用核 3\nAllowedCPUs=3\n' >/etc/systemd/system/k3s.service.d/lab3-cpus.conf
  INSTALL_K3S_SKIP_DOWNLOAD=true \
    INSTALL_K3S_EXEC="server --disable=traefik --disable=servicelb --disable=local-storage --write-kubeconfig-mode=644 --node-ip=$NODE_IP" \
    sh install.sh
fi
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
for _ in $(seq 120); do
  kubectl get node -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True && break
  sleep 1
done
# k3s 启动后才异步创建 metrics-server、coredns，先等它们出现，再等可用
for _ in $(seq 180); do
  kubectl get -n kube-system deployment/metrics-server deployment/coredns >/dev/null 2>&1 && break
  sleep 1
done
kubectl wait --for=condition=Available --timeout=300s -n kube-system deployment/metrics-server deployment/coredns

# Pod 只用核 2。kubelet 用 systemd 管 cgroup 时 Pod 在 kubepods.slice 下，否则在 /sys/fs/cgroup/kubepods 下
if systemctl list-units --all --plain --no-legend kubepods.slice | grep -q kubepods.slice; then
  systemctl set-property --runtime kubepods.slice AllowedCPUs=2
  echo "kubepods.slice：AllowedCPUs=$(systemctl show -p AllowedCPUs --value kubepods.slice)，" \
    "实际 $(cat /sys/fs/cgroup/kubepods.slice/cpuset.cpus.effective)"
else
  grep -q cpuset /sys/fs/cgroup/cgroup.subtree_control || echo +cpuset >/sys/fs/cgroup/cgroup.subtree_control
  echo 2 >/sys/fs/cgroup/kubepods/cpuset.cpus
  echo "/sys/fs/cgroup/kubepods：cpuset.cpus.effective=$(cat /sys/fs/cgroup/kubepods/cpuset.cpus.effective)"
fi
echo "k3s.service：AllowedCPUs=$(systemctl show -p AllowedCPUs --value k3s.service)"

k3s ctr -n k8s.io images import enrolld-v1.tar
k3s ctr -n k8s.io images ls -q | grep -E 'enrolld|busybox'
kubectl version
kubectl get node -o wide
