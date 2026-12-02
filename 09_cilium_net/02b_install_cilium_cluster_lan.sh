#!/usr/bin/env bash
set -euo pipefail

# 适用场景：
#   - 已 kubeadm init，节点 NotReady（尚无 CNI 或 CNI 已清理）
#   - 使用本机局域网 IP 访问 API（如 eth0），不依赖 Tailscale
#   - 与 05_k8s_init/kubeadm-init.yml 中的 advertiseAddress / podSubnet 对齐
#
# 旧脚本 02_install_cilium_cluster.sh 面向 Flannel→Cilium + Tailscale，请勿混用。

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBEADM_INIT_YML="${SCRIPT_DIR}/../05_k8s_init/kubeadm-init.yml"

DEFAULT_API_HOST="172.16.0.183"
DEFAULT_API_PORT="6443"
DEFAULT_POD_CIDR="10.0.0.0/16"

echo "======================================================"
echo " Step 2b: 安装 Cilium 集群网络（局域网 / 无 Tailscale）"
echo "======================================================"
echo
echo "前提："
echo "  1. 已在 master 上安装 cilium CLI（./01_install_cilium_cli.sh）"
echo "  2. kubectl 可访问集群"
echo "  3. 建议先确认节点列表能显示（NotReady 正常）"
echo

# ------------------------------------------------------
# 0. 基础检查
# ------------------------------------------------------
if ! command -v cilium >/dev/null 2>&1; then
  echo "❌ 未找到 cilium CLI，请先执行: ./01_install_cilium_cli.sh"
  exit 1
fi

if ! command -v kubectl >/dev/null 2>&1; then
  echo "❌ 未找到 kubectl"
  exit 1
fi

if ! kubectl get nodes >/dev/null 2>&1; then
  echo "❌ kubectl 无法访问集群，请检查 kubeconfig"
  exit 1
fi

echo ">>> cilium CLI: $(cilium version --client 2>/dev/null | head -n1 || cilium version 2>/dev/null | head -n1)"
echo

# ------------------------------------------------------
# 1. 从 kubeadm-init.yml 读取 API / Pod CIDR（可覆盖）
# ------------------------------------------------------
API_HOST="$DEFAULT_API_HOST"
API_PORT="$DEFAULT_API_PORT"
POD_CIDR="$DEFAULT_POD_CIDR"

if [[ -f "$KUBEADM_INIT_YML" ]]; then
  YML_IP=$(awk '/^[[:space:]]*advertiseAddress:/{print $2; exit}' "$KUBEADM_INIT_YML" || true)
  YML_PORT=$(awk '/^[[:space:]]*bindPort:/{print $2; exit}' "$KUBEADM_INIT_YML" || true)
  YML_POD=$(awk '/^[[:space:]]*podSubnet:/{print $2; exit}' "$KUBEADM_INIT_YML" || true)
  [[ -n "${YML_IP:-}" ]] && API_HOST="$YML_IP"
  [[ -n "${YML_PORT:-}" ]] && API_PORT="$YML_PORT"
  [[ -n "${YML_POD:-}" ]] && POD_CIDR="$YML_POD"
  echo ">>> 已从 kubeadm-init.yml 读取配置"
else
  echo ">>> 未找到 kubeadm-init.yml，使用默认值"
fi

echo "    k8sServiceHost = $API_HOST"
echo "    k8sServicePort = $API_PORT"
echo "    pod CIDR       = $POD_CIDR"
echo
read -p "若需修改 API Host，请输入新 IP（直接 Enter 保持 [$API_HOST]）: " INPUT_HOST
[[ -n "${INPUT_HOST}" ]] && API_HOST="$INPUT_HOST"

read -p "确认以上参数正确，按 Enter 继续..."

# ------------------------------------------------------
# 2. 可选：清理 flannel（没有则跳过）
# ------------------------------------------------------
echo
echo ">>> 检查是否存在 flannel ..."
if kubectl get ns kube-flannel >/dev/null 2>&1; then
  echo "发现 kube-flannel，将删除该命名空间"
  read -p "按 Enter 卸载 flannel ..."
  kubectl delete ns kube-flannel --ignore-not-found=true
  echo "请在【所有节点】执行（清 CNI 残留）："
  cat <<'EOF'
sudo rm -f /etc/cni/net.d/*
sudo rm -rf /run/flannel
sudo systemctl restart kubelet
EOF
  read -p "所有节点清理完成后按 Enter ..."
else
  echo "未发现 kube-flannel，跳过卸载"
fi

# ------------------------------------------------------
# 3. 节点状态
# ------------------------------------------------------
echo
echo ">>> 当前节点（安装前 NotReady 正常）："
kubectl get nodes -o wide
read -p "按 Enter 开始安装 Cilium ..."

# ------------------------------------------------------
# 4. 安装模式
# ------------------------------------------------------
echo
echo "请选择安装模式："
echo "  1) native routing（与旧 02 类似，但用局域网 IP；推荐本机练习）"
echo "  2) 简化默认（少参数，排障时更稳）"
read -p "请输入 [1/2]，默认 1: " MODE
MODE="${MODE:-1}"

echo
echo ">>> 开始 cilium install ..."

if [[ "$MODE" == "2" ]]; then
  cilium install \
    --set k8sServiceHost="$API_HOST" \
    --set k8sServicePort="$API_PORT"
else
  cilium install \
    --set routingMode=native \
    --set autoDirectNodeRoutes=true \
    --set ipv4NativeRoutingCIDR="$POD_CIDR" \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost="$API_HOST" \
    --set k8sServicePort="$API_PORT"
fi

# ------------------------------------------------------
# 5. 等待并验证
# ------------------------------------------------------
echo
echo ">>> 等待 Cilium 就绪（可能需要几分钟）..."
cilium status --wait

echo
echo "======================================================"
echo " 安装完成，基础验证"
echo "======================================================"
kubectl get pods -n kube-system -l k8s-app=cilium -o wide 2>/dev/null || \
  kubectl get pods -n kube-system | grep -i cilium || true
kubectl get nodes -o wide

echo
echo "冒烟建议："
echo "  kubectl run nginx --image=nginx --restart=Never"
echo "  kubectl get pod nginx -o wide"
echo "  kubectl delete pod nginx"
echo
echo "======================================================"
echo " Cilium（局域网模式）已接管集群网络"
echo "======================================================"
