#!/usr/bin/env bash
# Auf dem K3s-Master als root ausfuehren. Legt einen ServiceAccount mit Leserechten an
# und schreibt eine kubeconfig fuer den Pi (Standard: /root/rb-tft32-kubeconfig.yaml).
set -euo pipefail
SERVER="${SERVER:-https://192.168.10.3:6443}"
NS=kube-system
SA=rb-tft32-dash
OUT="${OUT:-/root/rb-tft32-kubeconfig.yaml}"
K="kubectl"
command -v kubectl >/dev/null 2>&1 || K="k3s kubectl"
[[ $EUID -eq 0 ]] || { echo "Bitte mit sudo ausfuehren."; exit 1; }
$K -n "$NS" create serviceaccount "$SA" >/dev/null 2>&1 || true
$K create clusterrolebinding "$SA-view" --clusterrole=view --serviceaccount="$NS:$SA" >/dev/null 2>&1 || true
# view erlaubt keine Nodes und keine Metriken; dafuer eine eigene Rolle
$K create clusterrole "$SA-nodes" --verb=get,list,watch --resource=nodes,nodes.metrics.k8s.io >/dev/null 2>&1 || true
$K create clusterrolebinding "$SA-nodes" --clusterrole="$SA-nodes" --serviceaccount="$NS:$SA" >/dev/null 2>&1 || true
TOKEN=$($K -n "$NS" create token "$SA" --duration=8760h)
CA=$(grep certificate-authority-data /etc/rancher/k3s/k3s.yaml | head -n 1 | awk '{print $2}')
umask 077
cat > "$OUT" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: k3s
  cluster:
    certificate-authority-data: $CA
    server: $SERVER
users:
- name: $SA
  user:
    token: $TOKEN
contexts:
- name: $SA
  context:
    cluster: k3s
    user: $SA
current-context: $SA
EOF
chmod 600 "$OUT"
echo "Fertig: $OUT (Leserechte per ClusterRole 'view', Token 1 Jahr gueltig)"
echo "Auf dem Pi: scp root@192.168.10.3:$OUT /etc/rb-tft32/kubeconfig"
