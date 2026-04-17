#!/bin/bash

set -euo pipefail

GREEN="\e[32m"
RED="\e[31m"
YELLOW="\e[33m"
RESET="\e[0m"

log() { echo -e "${GREEN}[INFO]${RESET} $1"; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $1"; }
error() { echo -e "${RED}[ERROR]${RESET} $1"; }

if [[ $EUID -ne 0 ]]; then
  error "Run as root"
  exit 1
fi

echo "=============================="
echo " Kubernetes Cluster Bootstrap "
echo "=============================="

echo ""
echo "1) Master Node"
echo "2) Worker Node"
read -p "Select node type [1-2]: " NODE_TYPE

read -p "Enter node name (kubectl will show this): " NODE_NAME

if [[ -z "$NODE_NAME" ]]; then
  error "Node name cannot be empty"
  exit 1
fi

hostnamectl set-hostname "$NODE_NAME"

# ---------------- COMMON SETUP ----------------
log "Common system setup..."

swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab

modprobe overlay
modprobe br_netfilter

cat <<EOF >/etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF

cat <<EOF >/etc/sysctl.d/k8s.conf
net.ipv4.ip_forward = 1
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
EOF

sysctl --system

apt-get update -y
apt-get install -y apt-transport-https ca-certificates curl gpg

# ---------------- CONTAINERD ----------------
log "Installing containerd..."
apt-get install -y containerd

mkdir -p /etc/containerd
containerd config default | sed 's/SystemdCgroup = false/SystemdCgroup = true/' > /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd

# ---------------- K8S INSTALL ----------------
log "Installing Kubernetes components..."

mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key | gpg --dearmor -o /etc/apt/keyrings/kubernetes.gpg

echo "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/v1.35/deb/ /" \
> /etc/apt/sources.list.d/kubernetes.list

apt-get update -y
apt-get install -y kubelet kubeadm kubectl
apt-mark hold kubelet kubeadm kubectl

systemctl enable kubelet

# ================= MASTER =================
if [[ "$NODE_TYPE" == "1" ]]; then

  log "Configuring MASTER node..."

  read -p "Pod CIDR (default 10.244.0.0/16): " POD_CIDR
  POD_CIDR=${POD_CIDR:-10.244.0.0/16}

  read -p "Service CIDR (default 10.96.0.0/16): " SERVICE_CIDR
  SERVICE_CIDR=${SERVICE_CIDR:-10.96.0.0/16}

  read -p "API Advertise Address: " API_ADDR

  if [[ -z "$API_ADDR" ]]; then
    error "API address required"
    exit 1
  fi

  read -p "Extra SAN (optional): " EXTRA_SAN

  log "Initializing cluster..."

  kubeadm init \
    --pod-network-cidr="$POD_CIDR" \
    --service-cidr="$SERVICE_CIDR" \
    --apiserver-advertise-address="$API_ADDR" \
    ${EXTRA_SAN:+--apiserver-cert-extra-sans="$EXTRA_SAN"}

  # kubeconfig
  mkdir -p /root/.kube
  cp /etc/kubernetes/admin.conf /root/.kube/config

  mkdir -p /home/$SUDO_USER/.kube
  cp /etc/kubernetes/admin.conf /home/$SUDO_USER/.kube/config
  chown $SUDO_USER:$SUDO_USER /home/$SUDO_USER/.kube/config

  export KUBECONFIG=/etc/kubernetes/admin.conf

  # ---------------- CNI ----------------
  echo ""
  echo "Select CNI Plugin:"
  echo "1) Flannel"
  echo "2) Calico"

  read -p "Choice [1-2]: " CNI

  if [[ "$CNI" == "1" ]]; then
    log "Installing Flannel..."
    kubectl apply -f https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml

  elif [[ "$CNI" == "2" ]]; then
    log "Installing Calico..."
    kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.27.0/manifests/calico.yaml

  else
    error "Invalid CNI"
    exit 1
  fi

  # ---------------- JOIN COMMAND ----------------
  log "Generating join command..."

  JOIN_CMD=$(kubeadm token create --print-join-command)

  echo ""
  echo "=============================="
  echo " WORKER JOIN COMMAND "
  echo "=============================="
  echo ""
  echo "$JOIN_CMD"
  echo ""
  echo "Save this command and run it on worker nodes"
  echo ""

  echo "$JOIN_CMD" > /root/kubeadm-join.sh
  chmod +x /root/kubeadm-join.sh

  log "MASTER setup completed"

# ================= WORKER =================
elif [[ "$NODE_TYPE" == "2" ]]; then

  log "Worker node setup..."

  read -p "Paste JOIN command from master: " JOIN_CMD

  if [[ -z "$JOIN_CMD" ]]; then
    error "Join command required"
    exit 1
  fi

  log "Joining cluster..."

  $JOIN_CMD

  log "Worker joined successfully"

else
  error "Invalid selection"
  exit 1
fi

# ================= FINAL STATUS =================
echo ""
log "Cluster status:"
kubectl get nodes || true
