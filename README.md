# OKC-demo: Argo CD deploys and scales an OpenShift Virtualization VM on two clusters on every git commit

The hub's OpenShift GitOps (Argo CD), driven by Red Hat Advanced Cluster Management, keeps the same VM
on **two clusters** in sync with this repo: the hub itself (`local-cluster`) and a nested
OpenShift Virtualization cluster. Change the VM's CPU or memory in git, push, and the
running VM is resized within about 3 minutes, with no manual step.

```
 git push ──► GitHub (this repo, vm/)
                 │  Argo CD polls every ~3 min
                 ▼
   ACM hub: openshift-gitops ── ApplicationSet ── Placement (okc-demo=true)
                 │                                   │
                 ▼                                   ▼
   local-cluster (hub)                     nested OCP Virt cluster
   okc-demo/okc-demo-vm                    okc-demo/okc-demo-vm
```

## Repo layout

| Path | What it is |
|---|---|
| `vm/okc-demo-vm.yaml` | The VM. **Edit this file during the demo.** |
| `bootstrap/okc-demo-bootstrap.yaml` | One-time hub setup: ClusterSetBinding, Placement, GitOpsCluster, ApplicationSet |
| `scripts/import-cluster.sh` | Imports the nested cluster into ACM and labels both clusters `okc-demo=true` |

## Prerequisites

- ACM hub with OpenShift GitOps installed (namespace `openshift-gitops`)
- Both clusters have OpenShift Virtualization installed and a default StorageClass
  (RWX-capable storage lets CPU/memory changes apply live; otherwise the VM needs a restart)
- For a hosted control plane cluster on OpenShift Virtualization (such as `managed-hcp`), its
  workers are themselves VMs, so the demo VM runs nested: the hub must allow nested
  virtualization for the worker VMs, and OpenShift Virtualization must be installed on the
  hosted cluster too

## Setup (once)

All commands run on the **HUB**:

```bash
git clone https://github.com/rgupta1234/OKC-demo.git && cd OKC-demo
```

**1. Add the second cluster to the demo.** Pick the case that fits:

- **A. ACM already manages it** - for example the hosted control plane cluster `managed-hcp`,
  created from ACM on OpenShift Virtualization. It is already imported, so no API URL or token
  is needed; the script only labels it:

  ```bash
  ./scripts/import-cluster.sh managed-hcp
  ```

- **B. ACM does not know it yet** - the script imports it with a one-time token:

  ```bash
  # On the NEW cluster, from your own terminal (not its web terminal):
  oc whoami --show-server      # external API URL, e.g. https://api.<cluster>.<domain>:6443
  TOKEN=$(oc whoami -t)

  # On the HUB:
  ./scripts/import-cluster.sh okc-cluster https://api.<cluster>.<domain>:6443 "$TOKEN"
  ```

  Use the cluster's **external** API URL. Inside a web terminal on that cluster,
  `oc whoami --show-server` prints the in-cluster service address (such as `https://172.31.0.1:443`),
  which the hub cannot reach. Never commit the token; after the cluster shows `AVAILABLE True`,
  revoke it with `oc logout` on the new cluster.

**2. Wire Argo CD to ACM:**

```bash
oc apply -f bootstrap/okc-demo-bootstrap.yaml

# Argo CD should now show one application per cluster, for example:
#   okc-demo-vm-local-cluster   and   okc-demo-vm-managed-hcp
oc get applications -n openshift-gitops

# Argo CD must know both clusters (ACM's GitOpsCluster registers them):
oc get secrets -n openshift-gitops -l argocd.argoproj.io/secret-type=cluster
```

The VM `okc-demo/okc-demo-vm` is created on both clusters (login `fedora` / `okc-demo`).

To add or remove a cluster from the demo, just change its label:
`oc label managedcluster <name> okc-demo=true` (or `okc-demo-` to remove it).

## The demo

1. Show the VM running with 1 vCPU / 2 GiB on both clusters: ACM console > All Clusters >
   Infrastructure > Virtual machines lists both copies side by side.
2. In `vm/okc-demo-vm.yaml` change:
   ```yaml
   sockets: 2       # was 1
   guest: 4Gi       # was 2Gi
   ```
3. Commit and push:
   ```bash
   git commit -am "Scale okc-demo-vm to 2 vCPU / 4 GiB" && git push
   ```
4. Within ~3 minutes both Argo CD applications go OutOfSync then Synced, each VM live-migrates,
   and the guests show the new resources (`nproc`, `free -g` inside the VM).

To show the change instantly instead of waiting for the poll, click **Refresh** on the
applications in the Argo CD UI.

Notes:
- CPU/memory hot-plug needs RWX storage so the VM can live-migrate. On storage without RWX,
  Argo CD still syncs, the VM shows "RestartRequired", and a restart applies the change.
- On a nested cluster the VM runs inside a VM inside a VM, so expect it to boot slowly.

## Reset

```bash
git revert HEAD && git push      # back to 1 vCPU / 2 GiB
```
