# Rancher v2.x profiles-collector

This profiles collector project was created to collect:
- [Golang profiles](https://github.com/pkg/profile) for [Rancher Manager](https://github.com/rancher/rancher/), Rancher Cluster Agent, Fleet Controller and Fleet Agent
- Rancher debug or trace logs when collecting Rancher profiles
- Rancher audit logs when available
- Events from the cattle-system namespace
- metrics with kubectl top from pods and nodes
- Rancher metrics exposed on <RANCHER_URL>/metrics

## Usage

The script needs to be downloaded and run with a kubeconfig file for the Rancher Management (local) cluster, or a downstream cluster where cattle-cluster-agent pods are running

### Download and run the script
- Save the script as: `continuous_profiling.sh`

  Using `wget`:
    ```bash
    wget https://raw.githubusercontent.com/rancherlabs/support-tools/master/collection/rancher/v2.x/profile-collector/continuous_profiling.sh
    ```
  Using `curl`:
    ```bash
    curl -OLs https://raw.githubusercontent.com/rancherlabs/support-tools/master/collection/rancher/v2.x/profile-collector/continuous_profiling.sh
    ```
  `-o` needs `python3` 3.8 or newer. The obfuscator is included in the script, so there is no second file to download.
 
- Run the script:
  ```bash
  bash continuous_profiling.sh
  ```
  The script will run until it receives a SIGKILL (Ctrl-C)
  A tarball will be generated at the same folder where the script is running. Please share that file with Rancher support.

## Flags

```
Rancher 2.x profile-collector
  Usage: profile-collector.sh [-a rancher -p goroutine,heap ]

  All flags are optional

  -a    Application, rancher, cattle-cluster-agent, fleet-controller, fleet-agent
  -p    Profiles to be collected (comma separated): goroutine,heap,threadcreate,block,mutex,profile
  -s    Sleep time between loops in seconds
  -t    Time of CPU profile collections
  -l    Log level of the Rancher pods: debug or trace
  -o    Obfuscate identifiers and redact credentials before packaging.
        Requires python3 3.8 or newer. The obfuscator is included in this script.
        Writes profile-obfuscation-map.json in the current directory.
        Do not upload that file.
  -h    This help
```

## Obfuscation

`-o` rewrites each capture before it is packed. The same cluster object keeps the same token for the whole run, so samples can still be lined up. `python3` 3.8 or newer is required. The obfuscator is embedded in `continuous_profiling.sh`.

The pass replaces IPv4 and IPv6 addresses, node names (including short names such as `ip-10-1-2-3`), namespace, pod, service, and secret names, Rancher cluster, project, and user IDs, user names and groups found in audit records, Kubernetes UIDs (including the `<name>_<uid>` form that kube-system lease holders use), and other DNS names. Bearer tokens, JWTs, private keys, and values next to `password`, `secret`, or `token` are redacted to `***`. Those credential values are not stored in the mapping file.

pprof files are decoded and their string tables are rewritten, then compressed again. `go tool pprof` can still open them. Go function names (`runtime.gopark`, `bytes.growSlice`) and import paths stay, including when a Service or namespace is also named `rancher`. Dotted names are only treated as DNS names when the last label is a real suffix such as `com`, `io`, or `local`.

`profile-obfuscation-map.json` is written in the current directory, mode `0600`. It is the only way to reverse a token. Do not upload it with the tarball. Set `OBFUSCATE_MAP` to store it somewhere else. Every cycle reuses it, so a token means the same object for the whole run; keep it until the run finishes.

Names are read from the cluster with `kubectl`, and only names are read for namespaces, pods, services, and secrets. If a call fails, the pass prints a warning and carries on with a weaker inventory, so read the output before sending the bundle.

If `python3` is missing, obfuscation fails, or a captured profile cannot be parsed, the cycle is discarded instead of being archived unredacted.

A trace line that prints a password as an ordinary word, with no `password=` or `token=` beside it, is not detected. Two name cases are also left alone. A single-word user or namespace name printed as ordinary prose is only masked after a key such as `namespace:` or `user=`, inside quotes, or as a whole table column. A name that is only the start of a longer hyphenated token is not masked either, so a namespace can still show inside a lease name. Pod, namespace, node, and service names are otherwise tokens, so support sees `pod-…` and `ns-…` unless you also share the mapping file.

## Examples
- The default collection is equivalent of:
  ```bash continuous_profiling -a rancher -p goroutine,heap,profile -s 120 -t 30```

- Collecting Upstream Rancher profiles every 30 minutes, and collect trace level logs
  ```bash continuous_profiling -s 1800 -l trace```

- Collecting cattle-cluster-agent heap and profile
  ```bash continuous_profiling -a cattle-cluster-agent -p heap,profile ```

- Collecting fleet-agent profile profile (cpu) over a minute
  ```bash continuous_profiling -a fleet-agent -t 60```

- Collecting Rancher profiles with `-o`
  ```bash continuous_profiling -o```
