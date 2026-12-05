#!/usr/bin/env bash
# Add a cluster to the demo: import it into ACM if needed, then label it okc-demo=true.
#
# Run logged in to the ACM HUB.
#
# A) Cluster ACM already manages (e.g. a hosted control plane cluster created from ACM,
#    such as managed-hcp) - no URL or token needed, it is only labeled:
#      ./scripts/import-cluster.sh managed-hcp
#
# B) Cluster ACM does not know yet - ACM logs in once with a token and installs its agent:
#      ./scripts/import-cluster.sh okc-cluster https://api.cluster-abcde.dyn.redhatworkshops.io:6443 "$TOKEN"
#    Use the cluster's EXTERNAL API URL (as shown in the ACM console or the cluster's kubeconfig).
#    Do not use the URL `oc whoami --show-server` prints inside a web terminal on that cluster
#    (e.g. https://172.31.0.1:443): it is the in-cluster service address and the hub cannot reach it.
#    Get the token on the new cluster with `oc whoami -t`, pass it from a variable, never commit it,
#    and revoke it afterwards with `oc logout` on that cluster (ACM only needs it for the import).
set -eu
NAME="${1:?cluster name}"; API="${2:-}"; TOKEN="${3:-}"

if oc get managedcluster "${NAME}" >/dev/null 2>&1; then
  echo "${NAME} is already managed by ACM - skipping import, only labeling it."
  oc label managedcluster "${NAME}" okc-demo=true --overwrite
else
  : "${API:?cluster ${NAME} is not in ACM yet: pass its external API URL and a token}"
  : "${TOKEN:?cluster ${NAME} is not in ACM yet: pass a token from 'oc whoami -t' on that cluster}"

  oc apply -f - <<EOF
apiVersion: cluster.open-cluster-management.io/v1
kind: ManagedCluster
metadata:
  name: ${NAME}
  labels:
    cloud: auto-detect
    vendor: auto-detect
    okc-demo: "true"
spec:
  hubAcceptsClient: true
---
apiVersion: agent.open-cluster-management.io/v1
kind: KlusterletAddonConfig
metadata:
  name: ${NAME}
  namespace: ${NAME}
spec:
  applicationManager: {enabled: true}
  certPolicyController: {enabled: true}
  policyController: {enabled: true}
  searchCollector: {enabled: true}
EOF

  # auto-import: ACM logs in to the new cluster with this token and installs the klusterlet
  oc create secret generic auto-import-secret -n "${NAME}" \
    --from-literal=autoImportRetry=5 --from-literal=server="${API}" --from-literal=token="${TOKEN}" \
    --dry-run=client -o yaml | oc apply -f -
fi

# the hub is a demo target too
oc label managedcluster local-cluster okc-demo=true --overwrite

echo "Waiting for ${NAME} to be available (2-5 minutes for a new import)..."
for i in $(seq 1 60); do
  [ "$(oc get managedcluster "${NAME}" -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}')" = True ] && break
  sleep 10
done
oc get managedcluster "${NAME}"
oc get placementdecisions -n openshift-gitops -l cluster.open-cluster-management.io/placement=okc-demo-placement \
  -o jsonpath='{range .items[*].status.decisions[*]}placed on: {.clusterName}{"\n"}{end}'
