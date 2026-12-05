#!/usr/bin/env bash
# Import the new (nested OpenShift Virtualization) cluster into ACM and label it okc-demo=true.
#
# Run logged in to the ACM HUB:
#   ./scripts/import-cluster.sh <cluster-name> <new-cluster-api-url> <new-cluster-token>
# Example:
#   ./scripts/import-cluster.sh okc-cluster https://api.cluster-abcde.dyn.redhatworkshops.io:6443 sha256~xxxx
# Get the token on the NEW cluster with:  oc whoami -t
set -eu
NAME="${1:?cluster name}"; API="${2:?API URL of the new cluster}"; TOKEN="${3:?token for the new cluster}"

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

# the hub is a demo target too
oc label managedcluster local-cluster okc-demo=true --overwrite

echo "Waiting for ${NAME} to join (2-5 minutes)..."
for i in $(seq 1 60); do
  [ "$(oc get managedcluster "${NAME}" -o jsonpath='{.status.conditions[?(@.type=="ManagedClusterConditionAvailable")].status}')" = True ] && break
  sleep 10
done
oc get managedcluster "${NAME}"
oc get placementdecisions -n openshift-gitops -l cluster.open-cluster-management.io/placement=okc-demo-placement \
  -o jsonpath='{range .items[*].status.decisions[*]}placed on: {.clusterName}{"\n"}{end}'
