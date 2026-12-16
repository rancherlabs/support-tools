# Collection Details

## Overview
This document provides transparency about the output collected when running the logs collector script. The collection is designed to gather necessary troubleshooting information while respecting privacy and security concerns

Where possible output from the collection is sanitized, however we recommend you check a log collection and remove or edit any sensitive data

### Node-level collection

Output that is collected only from the node where the logs collector script is run

#### Operating System
- General OS configuration, for example: the hostname, resources, process list, service list, packages, limits and tunables
- Networking, iptables, netstat, interfaces, CNI configuration
- Journalctl output for related services if available, a list of services is listed in [the `JOURNALD_LOGS` variable](https://github.com/rancherlabs/support-tools/blob/master/collection/rancher/v2.x/logs-collector/rancher2_logs_collector.sh#L12) 
- OS logs from /var/logs, a list of log files is listed in [the `VAR_LOG_FILES` variable](https://github.com/rancherlabs/support-tools/blob/master/collection/rancher/v2.x/logs-collector/rancher2_logs_collector.sh#L15)

#### Kubernetes
- Distribution logs, for example rke2 and k3s agent/server journalctl logs
- Distribution configuration, rke2 and k3s configuration files, static pod manifests
- Container runtime logs and configuration, containerd or docker

### Cluster-level collection

Output that is collected from the cluster

Note, pod logs from other nodes and additional kubectl output can only be collected when running on a control plane/server node

#### Kubernetes
- Kubernetes control plane and worker component configuration and logs, for example: kubelet etcd, kube-apiserver
- Kubernetes pod logs from related namespaces, a list of namespaces is listed in [the `SYSTEM_NAMESPACE` variable](https://github.com/rancherlabs/support-tools/blob/master/collection/rancher/v2.x/logs-collector/rancher2_logs_collector.sh#L6) located in the script
- Directory listings, for example: rke2 manifests directory, SSL certificates, etcd snapshots

#### Kubectl output
- Kubectl list of nodes, pods, services, RBAC roles, persistent volumes, events, ingress and deployments
- Cluster provisioning CRD objects

### Logs Bundle Directory Structure
The following section provides a high-level overview of the directories and files created by the logs collector. It is intended to help support quickly locate commonly used troubleshooting data within a collected support bundle.

#### Top-level directories

| Directory | Contents |
|-----------|----------|
| `systeminfo/` | Host OS, CPU, memory, mounts, processes, sysctl, services, NetworkManager configs, iostat, pidstat, lsof, etc. |
| `networking/` | iptables/ip6tables, nftables, routes, interfaces, neighbors, ss/netstat, IPVS, CNI configs, ethtool output. |
| `systemlogs/` | `/var/log` files (syslog, messages, audit, cloud-init, dmesg, docker, etc.) and atop/sysstat data. |
| `journald/` | Journal output for RKE2, K3s, kubelet, containerd, Docker, rancher-system-agent, etc. |
| `docker/` | Docker information, images, daemon configuration (RKE only). |
| `rancher/` | Rancher container logs and inspect output (RKE). |
| `etcd/` | etcd health, alarms, metrics, snapshots, members, and database metadata. |
| `kubeadm/` | kubeadm resources, PKI, manifests, and pod logs. |
| `${DISTRO}/` | Primary cluster-specific collection (RKE2, K3s, or RKE). |

#### `${DISTRO}/`

This directory contains the majority of the Kubernetes and Rancher troubleshooting data.

##### `kubectl/`
Includes cluster resources (nodes, pods, services, endpoints, ConfigMaps, namespaces, Deployments, DaemonSets, StatefulSets, ReplicaSets, Jobs, CronJobs, Events, Ingresses, NetworkPolicies, PVs, PVCs, CRDs, ClusterRoles, ClusterRoleBindings, HelmCharts, Leases, HPAs, Roles, RoleBindings, and Rancher provisioning CRDs).

###### `kubectl/poddescribe/`
One `kubectl describe pod` output file for each system namespace.

##### `kubectl/rancher-prov/`
Rancher provisioning CRDs and infrastructure provider resources.

##### `podlogs/`
Pod logs for system namespaces. Helm Job logs are also collected here if the Job pod still exists.

##### `containerlogs/` *(RKE only)*
Static Kubernetes component logs (etcd, kube-apiserver, kube-controller-manager, kube-scheduler, kube-proxy, kubelet, nginx-proxy).

##### `containerinspect/`
Docker inspect output for system containers.

##### `podinspect/`
Docker inspect output for Kubernetes-managed containers.

##### `crictl/`
CRI runtime information (ps, pods, info, stats, images, versions, imagefsinfo).

##### `pod-manifests/`
Static pod manifests for control plane components.

##### `agent-logs/` / `server-logs/`
RKE2 agent and server logs within the requested date range.

##### `directories/`
Filesystem and certificate directory listings.

##### `certs/`
Decoded certificates.

#### Additional files

- `summary.txt`
- `versions`
- `collector-output.log`

#### Obfuscation

When the collector is run with `-o`, the tree above is rewritten before it is
archived. The rules:

**Replaced**

- IPv4 and IPv6 addresses, through a keyed permutation. Subnet structure is
  preserved, so addresses that shared a `/24` still do afterwards; ports and
  CIDR prefix lengths are kept. Loopback and unspecified addresses
  (`127.0.0.1`, `0.0.0.0`, `::1`) are never changed.
- MAC addresses, machine-id/boot-id, non-system usernames and their UIDs, and
  valid email addresses. Usernames are limited to accounts with UID 1000 or
  above; system accounts are left readable.
- Node names and hostnames harvested from the collection itself: the first
  column of `kubectl get nodes`, `systeminfo/hostname` and `hostnamefqdn`,
  `/etc/hosts`, DNS search domains and certificate CN/SAN entries. Replacement
  is label by label, so hosts under the same domain still share a domain.
  There is no "looks like a hostname" heuristic, so CRD names, API groups,
  sysctl keys, PVC names and Calico labels stay readable. A host that is not
  in the harvested list is left alone; hostname obfuscation is best effort.
- Compressed logs (`.gz`, `.bz2`, `.xz`): decompressed, obfuscated and
  recompressed in place with a neutral header (no original file name or
  timestamp), preserving file mode and mtime.

**Kept**

- UUIDs, 32/64-character hex object IDs, certificate serials and version
  strings: programmatic values, not personal data.
- Pod UIDs in `/var/log/pods` and cgroup paths.
- Standard names: `localhost` and the stock `/etc/hosts` aliases, systemd unit
  names, SSH and crypto algorithm names.
- Dotted quads in reference files (`versions`, `packages-*`, `osrelease`,
  `uname`, `lsmod`, `cpuinfo`, `lscpu`, `sysctla`, `systemd-units`,
  `systemd-unit-files`, `service-statusall`). These files hold versions, not
  addresses, so the IPv4 rule is deliberately skipped there.

**Paths and map**

- Path components that embed a harvested node name or hostname are renamed.
  With `-o` the archive is named `collection-<scope>-<date>.tar.gz` rather than
  `<hostname>-<date>.tar.gz`.
- Obfuscation is keyed and deterministic: the same input gives the same output
  for a given key. `--obfuscate-seed <file|hex>` reuses a key across runs so
  separate collections stay correlatable; without it a random key is generated
  per run. The value can be any stable string, a hex key, or a path to a file
  whose contents are used - the same value always derives the same key. Two
  useful examples:
  - `--obfuscate-seed my-cluster-2026`: use the **same** value on every node to
    correlate a whole cluster's collections.
  - `--obfuscate-seed /etc/machine-id`: stable per machine (present on
    systemd-based distributions), so it correlates repeat collections from the
    same node - but each node has a different machine-id, so it does not
    correlate across nodes. If the path does not exist it is hashed as plain
    text.
- The de-obfuscation map is written next to the archive (mode `0600`) and never
  included in it. It reverses the obfuscation and lets an interrupted run
  resume. **Do not upload it.**
- `collector-output.log` is obfuscated along with everything else. Anything
  identifying that the collector needs to tell the operator (verification
  failures, skipped paths, the map location, cleanup commands) is written to
  the console only and never to this log.

  
