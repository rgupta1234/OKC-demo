#!/usr/bin/env bash
# =============================================================================
# OKC-demo: everything done by hand on Dec 5, 2026, as one script.
#
# Takes an ACM hub (OpenShift + ACM + OpenShift Virtualization + MetalLB + GitOps)
# that already has a hosted control plane cluster on OpenShift Virtualization
# (default: managed-hcp in namespace clusters) and makes the OKC demo work:
#
#   1. Worker node pool for the hosted cluster (it had none)
#   2. Load balancer (MetalLB) for the hosted cluster's *.apps traffic
#   3. Lab DNS for *.apps.<hc>.<base domain> (CoreDNS on the hub + hub DNS forward)
#   4. Hosted console reachable from a browser via the hub's public domain
#   5. OpenShift Virtualization on the hosted cluster (software emulation)
#   6. Storage fixes for the hosted cluster's KubeVirt CSI storage
#   7. The demo itself: label clusters, apply the GitOps bootstrap from GitHub
#
# Run it on the HUB, logged in as cluster-admin (the hub web terminal works):
#   chmod +x okc-demo-setup-all.sh && ./okc-demo-setup-all.sh
#
# Safe to re-run: every step uses apply/patch and skips what already exists.
# Run it where the hosted API is reachable - usually the HUB web terminal, not a laptop.
# Steps 2-4 run only when the hosted cluster has its own base domain (not under the hub's).
# Lab-only shortcuts are marked LAB. Do not use those on production clusters.
# =============================================================================
set -euo pipefail

# ---- Settings (override with environment variables) --------------------------
HC_NAME="${HC_NAME:-managed-hcp}"              # hosted cluster name
HC_NS="${HC_NS:-clusters}"                     # namespace of the HostedCluster
NODEPOOL="${NODEPOOL:-${HC_NAME}-workers}"
WORKERS="${WORKERS:-4}"                        # 2 was not enough memory once Virtualization was added
WORKER_CORES="${WORKER_CORES:-4}"
WORKER_MEMORY="${WORKER_MEMORY:-8Gi}"
WORKER_DISK="${WORKER_DISK:-32Gi}"
REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/rgupta1234/OKC-demo/main}"
CP_NS="${HC_NS}-${HC_NAME}"                    # control plane namespace on the hub
HCP_KUBECONFIG="${HCP_KUBECONFIG:-$PWD/${HC_NAME}.kubeconfig}"

hc()   { oc --kubeconfig "${HCP_KUBECONFIG}" "$@"; }   # run oc against the hosted cluster
step() { echo; echo "=== $* ==="; }
wait_for() {  # wait_for "<description>" <timeout seconds> <command...>
  local what="$1" t="$2"; shift 2
  echo -n "Waiting for ${what} "
  for ((i=0; i<t; i+=10)); do
    if "$@" >/dev/null 2>&1; then echo " ok"; return 0; fi
    echo -n "."; sleep 10
  done
  echo " TIMED OUT"; return 1
}

step "0. Checks"
oc whoami >/dev/null
oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" >/dev/null
BASE_DOMAIN=$(oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" -o jsonpath='{.spec.dns.baseDomain}')
APPS_DOMAIN="apps.${HC_NAME}.${BASE_DOMAIN}"
RELEASE=$(oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" -o jsonpath='{.spec.release.image}')
HUB_APPS=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
CONSOLE_HOST="console-${HC_NAME}.${HUB_APPS}"
echo "Hosted cluster: ${HC_NAME}  apps domain: ${APPS_DOMAIN}"
echo "Release image:  ${RELEASE}"
echo "Hub apps:       ${HUB_APPS}"
oc extract "secret/${HC_NAME}-admin-kubeconfig" -n "${HC_NS}" --to=- --confirm > "${HCP_KUBECONFIG}"
echo "Hosted cluster kubeconfig: ${HCP_KUBECONFIG}"

# The hosted API must be reachable from where this runs. In labs it is often a private
# MetalLB IP (10.x) that only the hub can reach: then run this in the HUB web terminal.
HC_API=$(grep -m1 "server:" "${HCP_KUBECONFIG}" | awk '{print $2}')
echo "Hosted cluster API: ${HC_API}"
if ! hc get --raw /readyz --request-timeout=10s >/dev/null 2>&1; then
  echo "ERROR: cannot reach the hosted cluster API (${HC_API}) from this machine."
  echo "       Run this script in the hub web terminal instead (console >_ icon)."
  exit 1
fi

# Default ingress: the hosted apps domain sits under the hub's apps domain, and the hub
# router already passes *.apps traffic to the workers. Then steps 2-4 are not needed.
case "${APPS_DOMAIN}" in
  *".${HUB_APPS}") CUSTOM_DOMAIN=false ;;
  *) CUSTOM_DOMAIN=true ;;
esac
if [ "${CUSTOM_DOMAIN}" = true ]; then
  CONSOLE_URL="https://${CONSOLE_HOST}"
  echo "Custom base domain: steps 2-4 (load balancer, lab DNS, console route) will run."
else
  CONSOLE_URL="https://console-openshift-console.${APPS_DOMAIN}"
  echo "Hosted apps are under the hub apps domain: skipping steps 2-4 (not needed)."
fi

# -----------------------------------------------------------------------------
step "1. Worker node pool (${WORKERS} x ${WORKER_CORES} cores / ${WORKER_MEMORY})"
cat <<EOF | oc apply -f -
apiVersion: hypershift.openshift.io/v1beta1
kind: NodePool
metadata:
  name: ${NODEPOOL}
  namespace: ${HC_NS}
spec:
  clusterName: ${HC_NAME}
  replicas: ${WORKERS}
  management:
    autoRepair: false
    upgradeType: Replace
  platform:
    type: KubeVirt
    kubevirt:
      compute:
        cores: ${WORKER_CORES}
        memory: ${WORKER_MEMORY}
      rootVolume:
        type: Persistent
        persistent:
          size: ${WORKER_DISK}
  release:
    image: ${RELEASE}
EOF
nodes_ready() {
  [ "$(hc get nodes --no-headers --request-timeout=15s 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ')" -ge "${WORKERS}" ]
}
echo "(watch it: oc get nodepool -n ${HC_NS}; oc --kubeconfig ${HCP_KUBECONFIG} get nodes)"
wait_for "${WORKERS} Ready worker nodes (10-20 min)" 2400 nodes_ready
hc get nodes

if [ "${CUSTOM_DOMAIN}" = true ]; then
# -----------------------------------------------------------------------------
step "2. MetalLB load balancer for *.${APPS_DOMAIN}"
# The hosted router is published as NodePorts on the worker VMs; read them.
wait_for "hosted router NodePort service" 900 hc get svc router-nodeport-default -n openshift-ingress
HTTP_NP=$(hc get svc router-nodeport-default -n openshift-ingress -o jsonpath='{.spec.ports[?(@.name=="http")].nodePort}')
HTTPS_NP=$(hc get svc router-nodeport-default -n openshift-ingress -o jsonpath='{.spec.ports[?(@.name=="https")].nodePort}')
echo "Router NodePorts: http=${HTTP_NP} https=${HTTPS_NP}"
cat <<EOF | oc apply -f -
apiVersion: v1
kind: Service
metadata:
  name: ${HC_NAME}-apps
  namespace: ${CP_NS}
spec:
  type: LoadBalancer
  selector:
    kubevirt.io: virt-launcher        # the worker VMs
  ports:
  - {name: http,  port: 80,  targetPort: ${HTTP_NP},  protocol: TCP}
  - {name: https, port: 443, targetPort: ${HTTPS_NP}, protocol: TCP}
EOF
lb_ip() { oc get svc "${HC_NAME}-apps" -n "${CP_NS}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}'; }
lb_ready() { [ -n "$(lb_ip)" ]; }
wait_for "a MetalLB IP" 300 lb_ready
APPS_IP=$(lb_ip)
echo "Apps load balancer IP: ${APPS_IP}"

# -----------------------------------------------------------------------------
step "3. LAB DNS: *.${APPS_DOMAIN} -> ${APPS_IP}"
oc get project demo-dns >/dev/null 2>&1 || oc new-project demo-dns >/dev/null
APPS_RE=$(echo "${APPS_DOMAIN}" | sed 's/\./\\./g')
cat <<EOF | oc apply -n demo-dns -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: coredns
data:
  Corefile: |
    ${BASE_DOMAIN}:5353 {
        template IN A ${BASE_DOMAIN} {
            match "^(.*\.)?${APPS_RE}\.$"
            answer "{{ .Name }} 60 IN A ${APPS_IP}"
            fallthrough
        }
        errors
        log
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: coredns
spec:
  replicas: 1
  selector: {matchLabels: {app: demo-dns}}
  template:
    metadata: {labels: {app: demo-dns}}
    spec:
      containers:
      - name: coredns
        image: docker.io/coredns/coredns:1.11.1
        args: ["-conf", "/etc/coredns/Corefile"]
        securityContext:          # the coredns binary needs this capability to start on OpenShift
          allowPrivilegeEscalation: false
          capabilities: {drop: ["ALL"], add: ["NET_BIND_SERVICE"]}
        ports:
        - {containerPort: 5353, protocol: UDP}
        - {containerPort: 5353, protocol: TCP}
        volumeMounts:
        - {name: config, mountPath: /etc/coredns}
      volumes:
      - name: config
        configMap: {name: coredns}
---
apiVersion: v1
kind: Service
metadata:
  name: demo-dns
spec:
  selector: {app: demo-dns}
  ports:
  - {name: dns-udp, port: 53, targetPort: 5353, protocol: UDP}
  - {name: dns-tcp, port: 53, targetPort: 5353, protocol: TCP}
EOF
oc rollout restart deploy/coredns -n demo-dns >/dev/null
oc rollout status deploy/coredns -n demo-dns --timeout=180s
DNS_IP=$(oc get svc demo-dns -n demo-dns -o jsonpath='{.spec.clusterIP}')
# LAB: hub DNS forwards the hosted cluster's base domain to it (worker VMs use the hub DNS)
oc patch dns.operator.openshift.io/default --type merge -p \
  "{\"spec\":{\"servers\":[{\"name\":\"demo-local\",\"zones\":[\"${BASE_DOMAIN}\"],\"forwardPlugin\":{\"upstreams\":[\"${DNS_IP}:53\"]}}]}}"

fi   # end steps 2-3

hc_completed() {
  [ "$(oc get hostedcluster "${HC_NAME}" -n "${HC_NS}" -o jsonpath='{.status.version.history[0].state}')" = Completed ]
}
wait_for "hosted cluster install to complete (console + ingress healthy)" 1800 hc_completed
oc get hostedcluster "${HC_NAME}" -n "${HC_NS}"

if [ "${CUSTOM_DOMAIN}" = true ]; then
# -----------------------------------------------------------------------------
step "4. Hosted console in a browser: https://${CONSOLE_HOST}"
TMP=$(mktemp -d)
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout "${TMP}/console.key" -out "${TMP}/console.crt" \
  -subj "/CN=${CONSOLE_HOST}" -addext "subjectAltName=DNS:${CONSOLE_HOST}" 2>/dev/null
hc -n openshift-config create secret tls console-custom-cert \
  --cert="${TMP}/console.crt" --key="${TMP}/console.key" --dry-run=client -o yaml | hc apply -f -
hc patch ingresses.config.openshift.io cluster --type merge -p \
  "{\"spec\":{\"componentRoutes\":[{\"name\":\"console\",\"namespace\":\"openshift-console\",\"hostname\":\"${CONSOLE_HOST}\",\"servingCertKeyPairSecret\":{\"name\":\"console-custom-cert\"}}]}}"
oc get route "${HC_NAME}-console" -n "${CP_NS}" >/dev/null 2>&1 || \
  oc create route passthrough "${HC_NAME}-console" -n "${CP_NS}" \
    --service "${HC_NAME}-apps" --port https --hostname "${CONSOLE_HOST}"
fi   # end step 4

# -----------------------------------------------------------------------------
step "5. OpenShift Virtualization on ${HC_NAME}"
cat <<'EOF' | hc apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-cnv
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: kubevirt-hyperconverged-group
  namespace: openshift-cnv
spec:
  targetNamespaces: [openshift-cnv]
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: hco-operatorhub
  namespace: openshift-cnv
spec:
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  name: kubevirt-hyperconverged
  channel: stable
  installPlanApproval: Automatic
EOF
csv_ok() { hc get csv -n openshift-cnv -o jsonpath='{.items[*].status.phase}' | grep -q Succeeded; }
wait_for "the Virtualization operator (3-5 min)" 900 csv_ok
wait_for "the HyperConverged API" 300 hc get crd hyperconvergeds.hco.kubevirt.io
# useEmulation: the worker VMs have no /dev/kvm, so VMs run in software emulation (slow, fine for a demo)
cat <<'EOF' | hc apply -f -
apiVersion: hco.kubevirt.io/v1beta1
kind: HyperConverged
metadata:
  name: kubevirt-hyperconverged
  namespace: openshift-cnv
  annotations:
    kubevirt.kubevirt.io/jsonpatch: '[{"op":"add","path":"/spec/configuration/developerConfiguration/useEmulation","value":true}]'
spec: {}
EOF
hc wait hyperconverged kubevirt-hyperconverged -n openshift-cnv --for=condition=Available --timeout=20m

# -----------------------------------------------------------------------------
step "6. Storage fixes for the hosted cluster (KubeVirt CSI)"
# CDI does not know csi.kubevirt.io: tell it the access/volume mode, and clone by copying
# (snapshot-based "smart clone" got stuck in this nested setup).
wait_for "the StorageProfile" 300 hc get storageprofile kubevirt-csi-infra-default
hc patch storageprofile kubevirt-csi-infra-default --type merge -p \
  '{"spec":{"claimPropertySets":[{"accessModes":["ReadWriteOnce"],"volumeMode":"Filesystem"}],"cloneStrategy":"copy"}}'

# -----------------------------------------------------------------------------
step "7. The demo: label clusters, apply the GitOps bootstrap"
oc label managedcluster "${HC_NAME}" local-cluster okc-demo=true --overwrite
oc apply -f "${REPO_RAW}/bootstrap/okc-demo-bootstrap.yaml"
sleep 30
oc get applications.argoproj.io -n openshift-gitops | grep -E 'NAME|okc-demo' || true

# -----------------------------------------------------------------------------
GITOPS_HOST=$(oc get route openshift-gitops-server -n openshift-gitops -o jsonpath='{.spec.host}')
cat <<EOF

=== Done ===
Hosted console:   ${CONSOLE_URL}   (log in as kubeadmin; password:
                  oc get secret ${HC_NAME}-kubeadmin-password -n ${HC_NS} -o jsonpath='{.data.password}' | base64 -d)
Argo CD:          https://${GITOPS_HOST}
Instant sync:     add a GitHub webhook to the repo (Settings > Webhooks > Add webhook):
                    Payload URL  https://${GITOPS_HOST}/api/webhook
                    Content type application/json, push events only
Watch the VM:     oc --kubeconfig ${HCP_KUBECONFIG} get dv,vm,vmi -n okc-demo
                  (first boot: boot images import, disk copy, emulated boot - 15-30 min)

Demo: in vm/okc-demo-vm.yaml change sockets 1->2 and guest 2Gi->4Gi (keep cores: 1), push.
  hub VM: hot-plugs live.   ${HC_NAME} VM: shows RestartRequired (RWO storage), restart it.

LAB undo (DNS, custom-domain runs only): oc patch dns.operator.openshift.io/default --type json -p '[{"op":"remove","path":"/spec/servers"}]'
                oc delete project demo-dns
EOF
