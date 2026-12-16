#!/bin/bash
# Rancher 2.x logs collector for supported Linux distributions
# https://rancher.com/support-maintenance-terms#rancher-support-matrix

# Included namespaces
SYSTEM_NAMESPACES=(kube-system kube-public cattle-system cattle-alerting cattle-logging cattle-pipeline cattle-provisioning-capi-system cattle-resources-system ingress-nginx cattle-prometheus cattle-ui-plugin-system istio-system longhorn-system cattle-global-data fleet-system fleet-default rancher-operator-system cattle-monitoring-system cattle-logging-system cattle-fleet-system cattle-fleet-local-system tigera-operator calico-system suse-observability cattle-turtles-system cattle-capi-system rke2-bootstrap-system rke2-control-plane-system cattle-ai-agent-system)

# Included container logs
KUBE_CONTAINERS=(etcd etcd-rolling-snapshots kube-apiserver kube-controller-manager kubelet kube-scheduler kube-proxy nginx-proxy)

# Included journald logs
JOURNALD_LOGS=(docker k3s rke2-agent rke2-server containerd cloud-init systemd-network kubelet kubeproxy rancher-system-agent)

# Included /var/log files
VAR_LOG_FILES=(syslog messages kern docker cloud-init audit/ dmesg)

# Included Kubernetes object types
K8S_OBJECTS=(clusterroles clusterrolebindings crds mutatingwebhookconfigurations namespaces nodes pv validatingwebhookconfigurations volumeattachments globalnetworkpolicies.projectcalico.org)
K8S_OBJECTS_NAMESPACED=(apiservices configmaps cronjobs deployments daemonsets endpoints events helmcharts hpa ingress jobs leases networkpolicies networkpolicies.projectcalico.org pods pvc replicasets roles rolebindings statefulsets)

# Default days log files to include
DEFAULT_LOG_DAYS=7
JOURNAL_START="${DEFAULT_LOG_DAYS} days ago"

# Minimum space needed to run the script (MB)
SPACE=1536

# Set TIMEOUT in seconds for select commands
TIMEOUT=60

# Default nice and ionice priorities
PRIORITY_NICE=19 # lowest
PRIORITY_IONICE="idle" # lowest

# Set the dmesg date to use English, as non-English environments such as Japanese will display non-English characters in it.
LANG=C

setup() {

  MKTEMP_ARGS=(-d)
  [ -n "${MKTEMP_BASEDIR[*]}" ] && MKTEMP_ARGS+=("${MKTEMP_BASEDIR[@]}")

  TMPDIR_BASE=$(mktemp "${MKTEMP_ARGS[@]}") || {
    techo 'Creating temporary directory failed, please check options'
    exit 1
  }

  techo "Created ${TMPDIR_BASE}"
  # Add a suffix to the archive name when only part of the collection is run,
  # so that cluster and node archives can be told apart
  if [[ "${COLLECT_CLUSTER}" && ! "${COLLECT_NODE}" ]]
    then
      LOGNAME_SUFFIX="-cluster"
  elif [[ "${COLLECT_NODE}" && ! "${COLLECT_CLUSTER}" ]]
    then
      LOGNAME_SUFFIX="-node"
  fi
  if [ "$OBFUSCATE" = "true" ]
    then
      # With -o the archive is expected to carry no identifiers, so the node
      # name must not end up in the archive name or in the top level member
      # path. The engine still renames any inner component that embeds one.
      ARCHIVE_BASE="collection${LOGNAME_SUFFIX}-$(date +'%Y-%m-%d_%H_%M_%S')"
    else
      ARCHIVE_BASE="$(hostname)${LOGNAME_SUFFIX}-$(date +'%Y-%m-%d_%H_%M_%S')"
  fi
  mkdir -p "${TMPDIR_BASE}/${ARCHIVE_BASE}"
  TMPDIR="${TMPDIR_BASE}/${ARCHIVE_BASE}"
  export PATH=$PATH:/usr/local/bin:/opt/rke2/bin:/opt/bin

}

disk-space() {

  AVAILABLE=$(df -m "$TMPDIR" | tail -n 1 | awk '{ print $4 }')
  if [ "$AVAILABLE" -lt "$SPACE" ]
    then
      techo "$AVAILABLE MB space free, minimum needed is $SPACE MB."
      DISK_FULL=1
  fi

}

sherlock() {

  if [ -z "${PRIORITY_DEFAULT}" ]
    then
      echo -n "$(timestamp): Detecting available commands... " | tee -a "${TMPDIR}"/collector-output.log
      if command -v renice >/dev/null 2>&1; then
        renice -n "$PRIORITY_NICE" "$$" >/dev/null 2>&1
        echo -n "renice " | tee -a "${TMPDIR}/collector-output.log"
      fi
      if command -v ionice >/dev/null 2>&1; then
        ionice -c "$PRIORITY_IONICE" -p "$$" >/dev/null 2>&1
        echo "ionoice" | tee -a "${TMPDIR}/collector-output.log"
      fi
  fi

  echo -n "$(timestamp): Detecting OS... " | tee -a "${TMPDIR}/collector-output.log"
  if [ -f /etc/os-release ]
    then
      OSRELEASE=$(grep -w ^ID /etc/os-release | cut -d= -f2 | sed 's/"//g')
      OSVERSION=$(grep -w ^VERSION_ID /etc/os-release | cut -d= -f2 | sed 's/"//g')
      echo "${OSRELEASE} ${OSVERSION}" | tee -a "${TMPDIR}/collector-output.log"
    else
      echo -e "\n$(timestamp): couldn't detect OS" | tee -a "${TMPDIR}/collector-output.log"
  fi
  if [ -n "${DISTRO_FLAG}" ]
    then
      techo "Setting k8s distro as ${DISTRO_FLAG}"
      DISTRO="${DISTRO_FLAG}"
      if [ "${DISTRO_FLAG}" = "rke2" ]
        then
          rke2-setup
          techo "Using RKE2 binary... ${RKE2_BIN}"
          techo "Using RKE2 data-dir... ${RKE2_DATA_DIR}"
        elif [ "${DISTRO_FLAG}" = "k3s" ]
          then
            k3s-setup
            techo "Using k3s data-dir... ${K3S_DATA_DIR}"
      fi
    else
      echo -n "$(timestamp): Detecting k8s distribution... " | tee -a "${TMPDIR}/collector-output.log"
      if command -v rke2 >/dev/null 2>&1
        then
          rke2-setup
          if ${RKE2_BIN} >/dev/null 2>&1
            then
              DISTRO=rke2
              echo "rke2" | tee -a "${TMPDIR}/collector-output.log"
            else
              FOUND+="rke2 "
          fi
          techo "Using RKE2 binary... ${RKE2_BIN}"
          techo "Using RKE2 data-dir... ${RKE2_DATA_DIR}"
      elif command -v k3s >/dev/null 2>&1
        then
          k3s-setup
          if k3s >/dev/null 2>&1
            then
              DISTRO=k3s
              echo "k3s" | tee -a "${TMPDIR}/collector-output.log"
              techo "Using k3s data-dir... ${K3S_DATA_DIR}"
            else
              FOUND+="k3s "
          fi
      elif [[ -f "/var/run/secrets/kubernetes.io/serviceaccount/token" && $(command -v kubectl) ]]
        then
          DISTRO=pod
          echo "pod" | tee -a "${TMPDIR}/collector-output.log"
      elif command -v docker >/dev/null 2>&1
        then
          if docker ps -a | grep kubelet >/dev/null 2>&1
            then
              if [ -z "${DISTRO}" ]
                then
                  DISTRO=rke
                  echo "rke" | tee -a "${TMPDIR}/collector-output.log"
                else
                  techo "Found rke, but another distribution (${DISTRO}) was also found, using ${DISTRO}..."
              fi
            else
              FOUND+="rke "
          fi
      fi
      # kubeadm nodes may also have docker installed, so check kubeadm separately
      if [[ -z "${DISTRO}" ]] && command -v kubeadm >/dev/null 2>&1
        then
          if [ -f /etc/kubernetes/kubelet.conf ]
            then
              DISTRO=kubeadm
              echo "kubeadm" | tee -a "${TMPDIR}/collector-output.log"
            else
              FOUND+="kubeadm "
          fi
      fi
      if [ -z "${DISTRO}" ]
        then
          echo -e "\n$(timestamp): Couldn't detect k8s distro" | tee -a "${TMPDIR}/collector-output.log"
          if [ -n "${FOUND}" ]
            then
              techo "Found ${FOUND} but could not execute commands successfully"
          fi
      fi
  fi

  echo -n "$(timestamp): Detecting init type... " | tee -a "${TMPDIR}/collector-output.log"
  if command -v systemctl >/dev/null 2>&1
    then
      INIT="systemd"
      echo "systemd" | tee -a "${TMPDIR}/collector-output.log"
    else
      INIT="other"
      echo "other" | tee -a "${TMPDIR}/collector-output.log"
  fi

}

# Extract a top-level scalar from an RKE2 or K3s config file. Both read flat
# YAML, and Rancher writes drop-ins as pretty-printed JSON (a YAML subset), so
# one line-oriented parser covers both. Only simple `key: value` /
# `"key": "value",` lines are understood; flow maps, anchors and block scalars
# are out of scope.
config_value() {
  local key="${1}" file="${2}"
  [ -f "${file}" ] || return 0
  sed -nE "s/^[[:space:]]*[\"']?${key}[\"']?[[:space:]]*:[[:space:]]*[\"']?([^\"',[:space:]]+).*/\\1/p" "${file}" | tail -1
}

# Resolve a distro's data-dir from its config file and drop-ins. Drop-ins apply
# in lexical order and the last value wins, matching how RKE2 and K3s load them.
config_data_dir() {
  local distro="${1}" base custom dir file
  base="${2:-/etc/rancher/${distro}}"
  custom=$(config_value data-dir "${base}/config.yaml")
  for file in "${base}/config.yaml.d/"*.yaml; do
    [ -f "${file}" ] || continue
    dir=$(config_value data-dir "${file}")
    [ -n "${dir}" ] && custom="${dir}"
  done
  printf '%s' "${custom}"
}

rke2-setup() {

  if command -v rke2 >/dev/null 2>&1
    then
      RKE2_BIN=$(which rke2)
    else
      techo "rke2 commands run, but the binary can't be found"
  fi

  if [ -n "${FLAG_DATA_DIR:-}" ]
    then
      if [ -d "${FLAG_DATA_DIR}" ]
        then
          RKE2_DATA_DIR="${FLAG_DATA_DIR}"
        else
          techo "A custom data-dir was provided, but the directory doesn't exist"
      fi
  fi

  if [ -z "${RKE2_DATA_DIR:-}" ]
    then
      local LC_ALL=C CUSTOM_DATA_DIR
      CUSTOM_DATA_DIR=$(config_data_dir rke2)
      if [[ -n "${CUSTOM_DATA_DIR}" ]]
        then
          RKE2_DATA_DIR="${CUSTOM_DATA_DIR}"
        else
          RKE2_DATA_DIR="/var/lib/rancher/rke2"
      fi
  fi

  export CRI_CONFIG_FILE="${RKE2_DATA_DIR}/agent/etc/crictl.yaml"

}

k3s-setup() {

  if [ -n "${FLAG_DATA_DIR:-}" ]
    then
      if [ -d "${FLAG_DATA_DIR}" ]
        then
          K3S_DATA_DIR="${FLAG_DATA_DIR}"
        else
          techo "A custom data-dir was provided, but the directory doesn't exist"
      fi
  fi

  if [ -z "${K3S_DATA_DIR:-}" ]
    then
      local LC_ALL=C CUSTOM_DATA_DIR
      CUSTOM_DATA_DIR=$(config_data_dir k3s)
      if [[ -n "${CUSTOM_DATA_DIR}" ]]
        then
          K3S_DATA_DIR="${CUSTOM_DATA_DIR}"
        else
          K3S_DATA_DIR="/var/lib/rancher/k3s"
      fi
  fi

}

system-all() {

  techo "Collecting system info"
  mkdir -p "${TMPDIR}/systeminfo"
  hostname > "${TMPDIR}/systeminfo/hostname" 2>&1
  hostname -f > "${TMPDIR}/systeminfo/hostnamefqdn" 2>&1
  cp -p /etc/hosts "${TMPDIR}/systeminfo/etchosts" 2>&1
  cp -p /etc/resolv.conf "${TMPDIR}/systeminfo/etcresolvconf" 2>&1
  if [ -e /run/systemd/resolve/resolv.conf ]
    then
      cp -p /run/systemd/resolve/resolv.conf "${TMPDIR}/systeminfo/systemd-resolved" 2>&1
  fi
  date 2>&1 | tee -a "${TMPDIR}/systeminfo/date" "${TMPDIR}/versions" >/dev/null
  free -h 2>&1 | tee -a "${TMPDIR}/systeminfo/freeh" >/dev/null
  uptime > "${TMPDIR}/systeminfo/uptime" 2>&1
  dmesg -T > "${TMPDIR}/systeminfo/dmesg" 2>&1
  df -Ph > "${TMPDIR}/systeminfo/dfh" 2>&1
  df -Pi > "${TMPDIR}/systeminfo/dfi" 2>&1
  lsmod > "${TMPDIR}/systeminfo/lsmod" 2>&1
  mount > "${TMPDIR}/systeminfo/mount" 2>&1
  ps auxfww > "${TMPDIR}/systeminfo/ps" 2>&1
  vmstat --wide --timestamp 1 5 > "${TMPDIR}/systeminfo/vmstat" 2>&1
  if [ "${OSRELEASE}" = "rancheros" ]
    then
      top -bn 1 > "${TMPDIR}/systeminfo/top" 2>&1
    else
      COLUMNS=512 top -cbn 1 > "${TMPDIR}/systeminfo/top" 2>&1
  fi
  cat /proc/cpuinfo > "${TMPDIR}/systeminfo/cpuinfo" 2>&1
  if command -v lscpu >/dev/null 2>&1; then
    lscpu > "${TMPDIR}/systeminfo/lscpu" 2>&1
  fi
  cat /proc/sys/fs/file-nr > "${TMPDIR}/systeminfo/file-nr" 2>&1
  cat /proc/sys/fs/file-max > "${TMPDIR}/systeminfo/file-max" 2>&1
  ulimit -aH > "${TMPDIR}/systeminfo/ulimit-hard" 2>&1
  uname -a 2>&1 | tee -a "${TMPDIR}/systeminfo/uname" "${TMPDIR}/versions" >/dev/null
  cat /etc/*release > "${TMPDIR}/systeminfo/osrelease" 2>&1
  grep PRETTY_NAME "${TMPDIR}/systeminfo/osrelease" | cut -d'"' -f2 >> "${TMPDIR}/versions" 2>&1
  if command -v lsblk >/dev/null 2>&1; then
    lsblk > "${TMPDIR}/systeminfo/lsblk" 2>&1
  fi
  if command -v iostat >/dev/null 2>&1; then
    iostat -h -x 2 5 > "${TMPDIR}/systeminfo/iostathx" 2>&1
  fi
  if command -v pidstat >/dev/null 2>&1; then
    pidstat -drshut -p ALL 2 5 > "${TMPDIR}/systeminfo/pidstatx" 2>&1
  fi
  lsof -Pn > "${TMPDIR}/systeminfo/lsof" 2>/dev/null & timeout_cmd "lsof"
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -a > "${TMPDIR}/systeminfo/sysctla" 2>/dev/null
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl list-units --all > "${TMPDIR}/systeminfo/systemd-units" 2>&1
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl list-unit-files > "${TMPDIR}/systeminfo/systemd-unit-files" 2>&1
  fi
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt > "${TMPDIR}/systeminfo/systemd-detect-virt" 2>&1
  fi
  if command -v service >/dev/null 2>&1; then
    service --status-all > "${TMPDIR}/systeminfo/service-statusall" 2>&1
  fi
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -S > "${TMPDIR}/systeminfo/conntrack"
  fi
  if [ -d "/etc/NetworkManager/conf.d" ]; then
    ls -la /etc/NetworkManager/conf.d/ > "${TMPDIR}/systeminfo/networkmanager-configs" 2>&1
    find /etc/NetworkManager/conf.d -maxdepth 1 -type f -print -exec cat "{}" \; >> "${TMPDIR}/systeminfo/networkmanager-configs" 2>&1
  fi

}

system-ubuntu() {

  if command -v ufw >/dev/null 2>&1; then
    ufw status > "${TMPDIR}/systeminfo/ubuntu-ufw" 2>&1
  fi
  if command -v apparmor_status >/dev/null 2>&1; then
    apparmor_status > "${TMPDIR}/systeminfo/ubuntu-apparmorstatus" 2>&1
  fi
  if command -v dpkg >/dev/null 2>&1; then
    dpkg -l > "${TMPDIR}/systeminfo/packages-dpkg" 2>&1
  fi

}

system-rhel() {

  systemctl status NetworkManager > "${TMPDIR}/systeminfo/rhel-statusnetworkmanager" 2>&1
  systemctl status firewalld > "${TMPDIR}/systeminfo/rhel-statusfirewalld" 2>&1
  if command -v getenforce >/dev/null 2>&1; then
    getenforce > "${TMPDIR}/systeminfo/rhel-getenforce" 2>&1
  fi
  if command -v sestatus >/dev/null 2>&1; then
    sestatus -v -b > "${TMPDIR}/systeminfo/rhel-sestatus" 2>&1
  fi
  if command -v rpm >/dev/null 2>&1; then
    rpm -qa > "${TMPDIR}/systeminfo/packages-rpm" 2>&1
  fi

}

# Redact credentials embedded in repository or service URIs before writing them out.
redact_uri_credentials() {
  sed -E \
    -e 's#(://)[^/@[:space:]]+@#\1*REDACTED*@#g' \
    -e 's#([?&;](password|passwd|pwd|token|apikey|api_key|access_key|secret|auth|regcode|user|username|credentials)=)[^&;[:space:]]*#\1*REDACTED*#Ig'
}

system-sles() {

  # Keep the collected SUSE output in English regardless of the host locale.
  local -x LC_ALL=C

  if command -v rpm >/dev/null 2>&1; then
    rpm -qa > "${TMPDIR}/systeminfo/packages-rpm" 2>&1
  fi
  if command -v apparmor_status >/dev/null 2>&1; then
    apparmor_status > "${TMPDIR}/systeminfo/sles-apparmorstatus" 2>&1
  fi
  # SLES 16 and SL Micro 6 use SELinux enforcing by default
  if command -v getenforce >/dev/null 2>&1; then
    getenforce > "${TMPDIR}/systeminfo/sles-getenforce" 2>&1
  elif [ -r /sys/fs/selinux/enforce ]; then
    echo "enforce=$(cat /sys/fs/selinux/enforce)" > "${TMPDIR}/systeminfo/sles-getenforce" 2>&1
  fi
  if command -v sestatus >/dev/null 2>&1; then
    sestatus -v -b > "${TMPDIR}/systeminfo/sles-sestatus" 2>&1
  fi
  ps -eZ 2>/dev/null | awk '$NF ~ /^(rke2|k3s|k3s-server|k3s-agent|containerd|kubelet)$/' > "${TMPDIR}/systeminfo/sles-selinux-contexts" 2>&1
  # SUSE lifecycle: registration, pending patches, reboot flag, snapshots, live patching
  if command -v SUSEConnect >/dev/null 2>&1; then
    # the status output includes the registration code and subscription name: redact both
    timeout 30 SUSEConnect --status-text 2>&1 | sed -E 's/^([[:space:]]*(Regcode|Name):).*/\1 *REDACTED*/I' > "${TMPDIR}/systeminfo/sles-suseconnect"
  fi
  if command -v zypper >/dev/null 2>&1; then
    timeout 60 zypper --non-interactive --no-refresh lp > "${TMPDIR}/systeminfo/sles-zypper-lp" 2>&1
    # list configured repos and services, stripping credentials embedded in URIs or query strings
    timeout 30 zypper --non-interactive --no-refresh lr -d 2>&1 | redact_uri_credentials > "${TMPDIR}/systeminfo/sles-zypper-repos"
    timeout 30 zypper --non-interactive --no-refresh ls -d 2>&1 | redact_uri_credentials > "${TMPDIR}/systeminfo/sles-zypper-services"
    timeout 30 zypper needs-rebooting > "${TMPDIR}/systeminfo/sles-needs-rebooting" 2>&1
    echo "rc=$? (102 = reboot needed)" >> "${TMPDIR}/systeminfo/sles-needs-rebooting"
  fi
  if command -v snapper >/dev/null 2>&1; then
    timeout 30 snapper --no-dbus list > "${TMPDIR}/systeminfo/sles-snapper" 2>&1
  fi
  if command -v klp >/dev/null 2>&1; then
    timeout 30 klp -v patches > "${TMPDIR}/systeminfo/sles-klp" 2>&1
  fi
  grep -E '^(VARIANT_ID|VERSION_ID)=' /etc/os-release > "${TMPDIR}/systeminfo/sles-variant" 2>&1

}

system-azure() {

  journalctl -u systemd-networkd --no-pager > "${TMPDIR}/systeminfo/azure-journal-networkd" 2>&1
  systemctl status apparmor > "${TMPDIR}/systeminfo/azure-statusapparmor" 2>&1
  if [ -f /sys/kernel/security/apparmor/profiles ]; then
    cp /sys/kernel/security/apparmor/profiles "${TMPDIR}/systeminfo/azure-apparmorprofiles"
  fi
  if command -v rpm >/dev/null 2>&1; then
    rpm -qa > "${TMPDIR}/systeminfo/packages-rpm" 2>&1
  fi

}

networking() {

  techo "Collecting network info"
  mkdir -p "${TMPDIR}/networking"
  iptables -V 2>&1 >> "${TMPDIR}/versions" >/dev/null
  iptables-save > "${TMPDIR}/networking/iptablessave" 2>&1
  ip6tables-save > "${TMPDIR}/networking/ip6tablessave" 2>&1
  iptables --numeric --verbose --list --table mangle > "${TMPDIR}/networking/iptablesmangle" 2>&1
  iptables --numeric --verbose --list --table nat > "${TMPDIR}/networking/iptablesnat" 2>&1
  iptables --numeric --verbose --list > "${TMPDIR}/networking/iptables" 2>&1
  ip6tables --numeric --verbose --list --table mangle > "${TMPDIR}/networking/ip6tablesmangle" 2>&1
  ip6tables --numeric --verbose --list --table nat > "${TMPDIR}/networking/ip6tablesnat" 2>&1
  ip6tables --numeric --verbose --list > "${TMPDIR}/networking/ip6tables" 2>&1
  if command -v nft >/dev/null 2>&1; then
    nft list ruleset  > "${TMPDIR}/networking/nft_ruleset" 2>&1
  fi
  if command -v netstat >/dev/null 2>&1; then
    if [ "${OSRELEASE}" = "rancheros" ]
      then
        netstat -antu > "${TMPDIR}/networking/netstat" 2>&1
      else
        netstat --programs --all --numeric --tcp --udp > "${TMPDIR}/networking/netstat" 2>&1
        netstat --statistics > "${TMPDIR}/networking/netstatistics" 2>&1
    fi
  fi
  if command -v ipvsadm >/dev/null 2>&1; then
    ipvsadm -ln > "${TMPDIR}/networking/ipvsadm" 2>&1
  fi
  if [ -f /proc/net/xfrm_stat ]
    then
      cat /proc/net/xfrm_stat > "${TMPDIR}/networking/procnetxfrmstat" 2>&1
  fi
  if command -v ip >/dev/null 2>&1; then
    ip addr show > "${TMPDIR}/networking/ipaddrshow" 2>&1
    ip route show table all > "${TMPDIR}/networking/iproute" 2>&1
    ip neighbour > "${TMPDIR}/networking/ipneighbour" 2>&1
    ip rule show > "${TMPDIR}/networking/iprule" 2>&1
    ip -s link show > "${TMPDIR}/networking/iplinkshow" 2>&1
    ip -6 neighbour > "${TMPDIR}/networking/ipv6neighbour" 2>&1
    ip -6 rule show > "${TMPDIR}/networking/ipv6rule" 2>&1
    ip -6 route show > "${TMPDIR}/networking/ipv6route" 2>&1
    ip -6 addr show > "${TMPDIR}/networking/ipv6addrshow" 2>&1
  fi
  if command -v ifconfig >/dev/null 2>&1; then
    ifconfig -a > "${TMPDIR}/networking/ifconfiga"
  fi
  if command -v ss >/dev/null 2>&1; then
    ss -anp > "${TMPDIR}/networking/ssanp" 2>&1
    ss -itan > "${TMPDIR}/networking/ssitan" 2>&1
    ss -uapn > "${TMPDIR}/networking/ssuapn" 2>&1
    ss -wapn > "${TMPDIR}/networking/sswapn" 2>&1
    ss -xapn > "${TMPDIR}/networking/ssxapn" 2>&1
    ss -4apn > "${TMPDIR}/networking/ss4apn" 2>&1
    ss -6apn > "${TMPDIR}/networking/ss6apn" 2>&1
    ss -tunlp6 > "${TMPDIR}/networking/sstunlp6" 2>&1
    ss -tunlp4 > "${TMPDIR}/networking/sstunlp4" 2>&1
  fi
  if [ -d /etc/cni/net.d/ ]; then
    mkdir -p "${TMPDIR}/networking/cni"
    find /etc/cni/net.d -type f -not -name '*kubeconfig' -exec cp {} "${TMPDIR}/networking/cni" ';'
  fi
  if command -v ethtool >/dev/null 2>&1; then
    for _interface in flannel.1 vxlan.calico cilium_vxlan
      do
        echo "--- $_interface" >> "${TMPDIR}/networking/ethtool" 2>&1
        ethtool -k $_interface >> "${TMPDIR}/networking/ethtool" 2>&1
    done
  fi

}

provisioning-crds() {

  if [[ "${DISTRO}" = "rke" && -f /etc/kubernetes/ssl/kubecfg-kube-controller-manager.yaml ]]
    then
      KUBECONFIG=/etc/kubernetes/ssl/kubecfg-kube-controller-manager.yaml
      ctlcmd="docker exec kubelet kubectl --kubeconfig=$KUBECONFIG"
      CONTROL_PLANE=1
  elif [[ "${DISTRO}" = "k3s" && -d "${K3S_DATA_DIR}/server" ]]
    then
      KUBECONFIG=/etc/rancher/${DISTRO}/k3s.yaml
      ctlcmd="k3s kubectl --kubeconfig=$KUBECONFIG"
      CONTROL_PLANE=1
  elif [[ "${DISTRO}" = "rke2" && -f /etc/rancher/${DISTRO}/rke2.yaml ]]
    then
      KUBECONFIG=/etc/rancher/${DISTRO}/rke2.yaml
      ctlcmd="${RKE2_DATA_DIR}/bin/kubectl --kubeconfig=$KUBECONFIG"
      CONTROL_PLANE=1
  elif [[ "${DISTRO}" = "pod" && $(command -v kubectl) ]]
    then
      ctlcmd="kubectl"
      CONTROL_PLANE=1
  fi

  if [ -n "$CONTROL_PLANE" ]
    then
      RANCHER_PODS=$(${ctlcmd} get pod -l app=rancher -n cattle-system --ignore-not-found | wc -l)
      if [ "$RANCHER_PODS" -ne 0 ]
        then
          techo "Collecting provisioning info"
          mkdir -p "${TMPDIR}/${DISTRO}/kubectl/rancher-prov"
          CRDS=("clusters.management.cattle.io" "clusters.fleet.cattle.io" "nodes.management.cattle.io" "custommachines.rke.cattle.io" "etcdsnapshots.rke.cattle.io" "rkebootstraps.rke.cattle.io" "rkebootstraptemplates.rke.cattle.io" "rkeclusters.rke.cattle.io" "rkecontrolplanes.rke.cattle.io" "clusters.provisioning.cattle.io" "amazonec2machines.rke-machine.cattle.io" "amazonec2machinetemplates.rke-machine.cattle.io" "azuremachines.rke-machine.cattle.io" "azuremachinetemplates.rke-machine.cattle.io" "digitaloceanmachines.rke-machine.cattle.io" "digitaloceanmachinetemplates.rke-machine.cattle.io" "harvestermachines.rke-machine.cattle.io" "harvestermachinetemplates.rke-machine.cattle.io" "linodemachines.rke-machine.cattle.io" "linodemachinetemplates.rke-machine.cattle.io" "vmwarevspheremachines.rke-machine.cattle.io" "vmwarevspheremachinetemplates.rke-machine.cattle.io" "amazonec2configs.rke-machine-config.cattle.io" "azureconfigs.rke-machine-config.cattle.io" "digitaloceanconfigs.rke-machine-config.cattle.io" "harvesterconfigs.rke-machine-config.cattle.io" "linodeconfigs.rke-machine-config.cattle.io" "vmwarevsphereconfigs.rke-machine-config.cattle.io")

          for item in "${CRDS[@]}"; do
            ${ctlcmd} get "$item" -o yaml -A > "${TMPDIR}/${DISTRO}/kubectl/rancher-prov/${item}" 2>&1
          done

          $ctlcmd get configmap cattle-controllers -n kube-system -o yaml > "${TMPDIR}/${DISTRO}/kubectl/rancher-prov/cattle-controller-cfgmap" 2>&1
      fi
  fi

}

rke-logs() {

  techo "Collecting docker info"
  mkdir -p "${TMPDIR}/docker"

  docker -v > "${TMPDIR}/versions" 2>&1
  docker info > "${TMPDIR}/docker/dockerinfo" 2>&1 & timeout_cmd "docker_info"
  docker ps -a > "${TMPDIR}/docker/dockerpsa" 2>&1
  docker stats -a --no-stream > "${TMPDIR}/docker/dockerstats" 2>&1 & timeout_cmd "docker_stats"
  docker images > "${TMPDIR}/docker/dockerimages" 2>&1 & timeout_cmd "docker_images"

  if [ -f /etc/docker/daemon.json ]; then
    cp -p /etc/docker/daemon.json "${TMPDIR}/docker/etcdockerdaemon.json"
  fi

}

k3s-logs() {

  techo "Collecting k3s info"
  mkdir -p "${TMPDIR}/${DISTRO}/crictl"
  k3s check-config > "${TMPDIR}/${DISTRO}/check-config" 2>&1
  k3s --version 2>&1 | tee -a "${TMPDIR}/${DISTRO}/version" "${TMPDIR}/versions" >/dev/null

  if ! k3s crictl ps > /dev/null 2>&1; then
      techo "[!] Containerd is offline, skipping crictl collection"
    else
      k3s crictl ps -a > "${TMPDIR}/${DISTRO}/crictl/psa" 2>&1
      k3s crictl pods > "${TMPDIR}/${DISTRO}/crictl/pods" 2>&1
      k3s crictl info > "${TMPDIR}/${DISTRO}/crictl/info" 2>&1
      k3s crictl stats -a > "${TMPDIR}/${DISTRO}/crictl/statsa" 2>&1
      k3s crictl version > "${TMPDIR}/${DISTRO}/crictl/version" 2>&1
      k3s crictl images > "${TMPDIR}/${DISTRO}/crictl/images" 2>&1
      k3s crictl imagefsinfo > "${TMPDIR}/${DISTRO}/crictl/imagefsinfo" 2>&1
      k3s crictl stats -a > "${TMPDIR}/${DISTRO}/crictl/statsa" 2>&1
  fi
  if [ -f "/etc/systemd/system/${DISTRO}.service" ]
    then
      sed -e '/--token/{n;s/.*/\t<token redacted>/}' \
          -e '/--etcd-s3-access-key/{n;s/.*/\t<access-key redacted>/}' \
          -e '/--etcd-s3-secret-key/{n;s/.*/\t<secret-key redacted>/}' \
          /etc/systemd/system/"${DISTRO}"*.service >& "${TMPDIR}/${DISTRO}/${DISTRO}.service"
  fi
  if [ -f "/etc/rancher/${DISTRO}/config.yaml" ]
    then
      grep -Ev "token|access-key|secret-key" "/etc/rancher/${DISTRO}/config.yaml" >& "${TMPDIR}/${DISTRO}/config.yaml"
  fi
  if [ -d "/etc/rancher/${DISTRO}/config.yaml.d" ]
    then
      for _FILE in "/etc/rancher/${DISTRO}/config.yaml.d/"*
        do
          grep -Ev "token|access-key|secret-key" "$_FILE" >& "${TMPDIR}/${DISTRO}/$(basename "$_FILE")"
      done
  fi

}

rke2-logs() {

  techo "Collecting rke2 info"
  mkdir -p "${TMPDIR}/${DISTRO}/crictl"
  "${RKE2_BIN}" --version 2>&1 | tee -a "${TMPDIR}/${DISTRO}/version" "${TMPDIR}/versions" >/dev/null
  "${RKE2_DATA_DIR}"/bin/crictl --version > "${TMPDIR}/${DISTRO}/crictl/crictl-version" 2>&1
  "${RKE2_DATA_DIR}"/bin/containerd --version > "${TMPDIR}/${DISTRO}/crictl/containerd-version" 2>&1
  "${RKE2_DATA_DIR}"/bin/runc --version > "${TMPDIR}/${DISTRO}/crictl/runc-version" 2>&1

  if ! "${RKE2_DATA_DIR}"/bin/crictl ps > /dev/null 2>&1; then
      techo "[!] Containerd is offline, skipping crictl collection"
      export CONTAINERD_OFFLINE=true
    else
      "${RKE2_DATA_DIR}"/bin/crictl ps -a > "${TMPDIR}/${DISTRO}/crictl/psa" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl pods > "${TMPDIR}/${DISTRO}/crictl/pods" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl info > "${TMPDIR}/${DISTRO}/crictl/info" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl stats -a > "${TMPDIR}/${DISTRO}/crictl/statsa" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl version > "${TMPDIR}/${DISTRO}/crictl/version" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl images > "${TMPDIR}/${DISTRO}/crictl/images" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl imagefsinfo > "${TMPDIR}/${DISTRO}/crictl/imagefsinfo" 2>&1
      "${RKE2_DATA_DIR}"/bin/crictl stats -a > "${TMPDIR}/${DISTRO}/crictl/statsa" 2>&1
  fi
  if [ -f /usr/local/lib/systemd/system/rke2-agent.service ]
    then
      cp -p /usr/local/lib/systemd/system/"${DISTRO}"*.service "${TMPDIR}/${DISTRO}/"
  fi
  if [ -f "${RKE2_DATA_DIR}/agent/containerd/containerd.log" ]
    then
      sed -E -e 's#("pod-impersonation\.cattle\.io/token":")[^"]+(")#\1[REDACTED]\2#g' \
             -e 's#(pod-impersonation\.cattle\.io/token:)([^ ]+)([ ]|$)#\1[REDACTED]\3#g' \
             "${RKE2_DATA_DIR}/agent/containerd/containerd.log" > "${TMPDIR}/${DISTRO}/containerd.log"
  fi
  if [ -f "$TMPDIR"/"${DISTRO}"/crictl/info ]
    then
      sed -i -E -e 's/("username":\s*")[^"]*/\1[REDACTED]/; s/("password":\s*")[^"]*/\1[REDACTED]/' \
                -e 's/"([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+)"/"[REDACTED]"/g; s/"([a-zA-Z0-9.-]+:[0-9]+)"/"[REDACTED]"/g' \
                "$TMPDIR"/"${DISTRO}"/crictl/info

  fi
  if [ -f "/etc/rancher/${DISTRO}/config.yaml" ]
    then
      grep -Ev "token|access-key|secret-key" "/etc/rancher/${DISTRO}/config.yaml" >& "${TMPDIR}/${DISTRO}/config.yaml"
  fi
  if [ -d "/etc/rancher/${DISTRO}/config.yaml.d" ]
    then
      for _FILE in "/etc/rancher/${DISTRO}/config.yaml.d/"*
        do
          grep -Ev "token|access-key|secret-key" "$_FILE" >& "${TMPDIR}/${DISTRO}/$(basename "$_FILE")"
      done
  fi

}

copy-local-pod-logs() {

  # Copy the pod log files of system namespaces stored on this node.
  # Only the newest *.log is copied from each container directory (usually
  # the active 0.log), which keeps rotated pod logs out of the archive.
  # $1: destination directory
  local DEST="$1"
  if [ ! -d /var/log/pods ]
    then
      techo "[!] /var/log/pods not found, skipping local pod logs"
      return
  fi
  mkdir -p "${DEST}"
  (
    cd /var/log/pods || exit
    shopt -s nullglob
    for ns in "${SYSTEM_NAMESPACES[@]}"; do
      find "${ns}"_* -mindepth 1 -maxdepth 1 -type d -exec bash -c '
        for d; do
          newest=""
          for f in "$d"/*.log; do
            [ -f "$f" ] || continue
            [ -z "$newest" ] || [ "$f" -nt "$newest" ] && newest="$f"
          done
          [ -n "$newest" ] && printf "%s\n" "$newest"
        done
      ' bash {} + 2>/dev/null
    done | while IFS= read -r newest; do
      cp --parents -p "$newest" "${DEST}/"
    done
  )

}

rke-k8s-node() {

  DOCKER_LOGS_CMD=(docker logs)
  [ -n "${SINCE_FLAG[*]}" ] && DOCKER_LOGS_CMD+=("${SINCE_FLAG[@]}")
  [ -n "${UNTIL_FLAG[*]}" ] && DOCKER_LOGS_CMD+=("${UNTIL_FLAG[@]}")
  
  techo "Collecting rancher logs"
  mkdir -p "${TMPDIR}"/rancher/{containerlogs,containerinspect}
  RANCHERSERVERS=$(docker ps -a | grep -E "k8s_rancher_rancher|rancher/rancher:|rancher/rancher " | awk '{ print $1 }')
  RANCHERAGENTS=$(docker ps -a | grep -E "k8s_agent_cattle|rancher/rancher-agent:|rancher/rancher-agent " | awk '{ print $1 }')

  for RANCHERSERVER in $RANCHERSERVERS; do
    docker inspect "$RANCHERSERVER" > "${TMPDIR}/rancher/containerinspect/server-$RANCHERSERVER" 2>&1
    "${DOCKER_LOGS_CMD[@]}" -t "$RANCHERSERVER" > "${TMPDIR}/rancher/containerlogs/server-$RANCHERSERVER" 2>&1
  done

  for RANCHERAGENT in $RANCHERAGENTS; do
    docker inspect "$RANCHERAGENT" > "${TMPDIR}/rancher/containerinspect/agent-$RANCHERAGENT" 2>&1
    "${DOCKER_LOGS_CMD[@]}" -t "$RANCHERAGENT" 2>&1 | sed 's/with token.*/with token REDACTED/g' > "${TMPDIR}/rancher/containerlogs/agent-$RANCHERAGENT" 2>&1
  done

  techo "Collecting k8s component logs"
  mkdir -p "${TMPDIR}/${DISTRO}"/{containerlogs,containerinspect}
  for KUBE_CONTAINER in "${KUBE_CONTAINERS[@]}"; do
    if [ "$(docker ps -a -q -f name="$KUBE_CONTAINER")" ]; then
      docker inspect "$KUBE_CONTAINER" > "${TMPDIR}/${DISTRO}/containerinspect/$KUBE_CONTAINER" 2>&1
      "${DOCKER_LOGS_CMD[@]}" -t "$KUBE_CONTAINER" > "${TMPDIR}/${DISTRO}/containerlogs/$KUBE_CONTAINER" 2>&1
    fi
  done

  techo "Collecting system pod logs"
  mkdir -p "${TMPDIR}/${DISTRO}"/{podlogs,podinspect}
  for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
    CONTAINERS=$(docker ps -a --filter name="$SYSTEM_NAMESPACE" --format "{{.Names}}")
    for CONTAINER in $CONTAINERS; do
      docker inspect "$CONTAINER" > "${TMPDIR}/${DISTRO}/podinspect/$CONTAINER" 2>&1
      "${DOCKER_LOGS_CMD[@]}" -t "$CONTAINER" > "${TMPDIR}/${DISTRO}/podlogs/$CONTAINER" 2>&1
    done
  done

  techo "Collecting nginx-proxy info"
  if docker inspect nginx-proxy >/dev/null 2>&1; then
    mkdir -p "${TMPDIR}/${DISTRO}/nginx-proxy"
    docker exec nginx-proxy cat /etc/nginx/nginx.conf > "${TMPDIR}/${DISTRO}/nginx-proxy/nginx.conf" 2>&1
  fi

}

rke-k8s-cluster() {

  techo "Collecting rke cluster logs"
  mkdir -p "${TMPDIR}/${DISTRO}/kubectl/poddescribe"
  KUBECONFIG=/etc/kubernetes/ssl/kubecfg-kube-node.yaml
  docker exec kubelet kubectl get nodes -o wide --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/nodes" 2>&1
  docker exec kubelet kubectl describe nodes --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/nodesdescribe" 2>&1
  docker exec kubelet kubectl get pods -o wide --all-namespaces --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/pods" 2>&1
  docker exec kubelet kubectl get svc -o wide --all-namespaces --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/services" 2>&1
  docker exec kubelet kubectl get endpoints -o wide --all-namespaces --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/endpoints" 2>&1
  docker exec kubelet kubectl get configmaps --all-namespaces --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/configmaps" 2>&1
  docker exec kubelet kubectl get namespaces --kubeconfig=$KUBECONFIG > "${TMPDIR}/${DISTRO}/kubectl/namespaces" 2>&1
  for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
    docker exec kubelet kubectl describe pod -n "$SYSTEM_NAMESPACE" --kubeconfig="$KUBECONFIG" > "${TMPDIR}/${DISTRO}/kubectl/poddescribe/$SYSTEM_NAMESPACE" 2>&1
  done

}

k3s-k8s-check() {

  # Detect the node role, and check the kube-apiserver when cluster info is collected
  if [ -d "${K3S_DATA_DIR}/agent" ]; then
    K3S_AGENT=true
  fi
  if [ -d "${K3S_DATA_DIR}/server" ]; then
    K3S_SERVER=true
  fi

  if [ ! "${COLLECT_CLUSTER}" ]; then
    return
  fi

  if [ "${K3S_AGENT}" ]; then
    KUBECONFIG="${K3S_DATA_DIR}/agent/kubelet.kubeconfig"
    if ! k3s kubectl --kubeconfig="$KUBECONFIG" get --raw='/healthz' --request-timeout=5s > /dev/null 2>&1; then
      API_SERVER_OFFLINE=true
      techo "[!] Kube-apiserver is offline, collecting local pod logs only"
    fi
  fi
  if [ "${K3S_SERVER}" ]; then
    if k3s kubectl get --raw='/healthz' --request-timeout=5s > /dev/null 2>&1; then
      API_SERVER_OFFLINE=
    elif [[ ! "${API_SERVER_OFFLINE}" ]]; then
      API_SERVER_OFFLINE=true
      techo "[!] Kube-apiserver is offline, collecting local pod logs only"
    fi
  fi

}

k3s-k8s-node() {

  # Pod logs are collected from the kube-apiserver by k3s-k8s-cluster when running on
  # a server node with the cluster collection enabled, otherwise from local files
  if [[ ( "${K3S_AGENT}" || "${K3S_SERVER}" ) && ( ! "${COLLECT_CLUSTER}" || ! "${K3S_SERVER}" || "${API_SERVER_OFFLINE}" ) ]]; then
    techo "Collecting local pod logs"
    copy-local-pod-logs "${TMPDIR}/${DISTRO}/podlogs"
  fi

}

k3s-k8s-cluster() {

  if [ "${API_SERVER_OFFLINE}" ]; then
    techo "[!] Kube-apiserver is offline, skipping k3s cluster logs"
    return
  fi

  if [ "${K3S_AGENT}" ]; then
    techo "Collecting k3s cluster logs"
    mkdir -p "${TMPDIR}/${DISTRO}/kubectl/poddescribe"
    KUBECONFIG="${K3S_DATA_DIR}/agent/k3scontroller.kubeconfig"
    k3s kubectl --kubeconfig="$KUBECONFIG" get nodes -o wide > "${TMPDIR}/${DISTRO}/kubectl/nodes" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" describe nodes > "${TMPDIR}/${DISTRO}/kubectl/nodesdescribe" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" get nodes -o json > "${TMPDIR}/${DISTRO}/kubectl/nodes.json" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" get pods -o wide --all-namespaces > "${TMPDIR}/${DISTRO}/kubectl/pods" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" get pods --namespace kube-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" get pods --namespace cattle-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" api-resources > "${TMPDIR}/${DISTRO}/kubectl/api-resources" 2>&1
    k3s kubectl --kubeconfig="$KUBECONFIG" version > "${TMPDIR}/${DISTRO}/kubectl/version" 2>&1
    for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
      k3s kubectl --kubeconfig="$KUBECONFIG" describe pod -n "$SYSTEM_NAMESPACE" > "${TMPDIR}/${DISTRO}/kubectl/poddescribe/$SYSTEM_NAMESPACE" 2>&1
    done
    KUBECONFIG="${K3S_DATA_DIR}/agent/kubeproxy.kubeconfig"
    k3s kubectl --kubeconfig="$KUBECONFIG" get svc -o wide --all-namespaces > "${TMPDIR}/${DISTRO}/kubectl/services" 2>&1
  fi

  if [ "${K3S_SERVER}" ]; then
    mkdir -p "${TMPDIR}/${DISTRO}/kubectl"
    unset KUBECONFIG

    for OBJECT in "${K8S_OBJECTS[@]}"; do
      k3s kubectl get "$OBJECT" -o wide > "${TMPDIR}/${DISTRO}/kubectl/${OBJECT}" 2>&1
    done
    for OBJECT in "${K8S_OBJECTS_NAMESPACED[@]}"; do
      k3s kubectl get "$OBJECT" --all-namespaces -o wide > "${TMPDIR}/${DISTRO}/kubectl/${OBJECT}" 2>&1
    done
    for APP_NS in "${SYSTEM_NAMESPACES[@]}"; do
      k3s kubectl get apps.catalog.cattle.io --ignore-not-found=true --namespace "$APP_NS" 2>&1 | tee -a "${TMPDIR}/${DISTRO}/kubectl/apps" "${TMPDIR}/versions" >/dev/null
    done
    k3s kubectl get settings.management.cattle.io --field-selector metadata.name!=cacerts,metadata.name!=internal-cacerts --ignore-not-found=true -o json > "${TMPDIR}/${DISTRO}/kubectl/settings.json" 2>&1
    k3s kubectl get features.management.cattle.io --ignore-not-found=true -o json > "${TMPDIR}/${DISTRO}/kubectl/features.json" 2>&1

    techo "Collecting system pod logs"
    mkdir -p "${TMPDIR}/${DISTRO}/podlogs"
    for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
      for SYSTEM_POD in $(k3s kubectl -n "$SYSTEM_NAMESPACE" get pods --no-headers -o custom-columns=NAME:.metadata.name); do
        TIMESTAMP_FLAG=()
        # coredns log lines have no timestamps, prefix them for correlation
        if [[ ${SYSTEM_POD} == *coredns* ]]; then
          TIMESTAMP_FLAG+=(--timestamps)
        fi
        k3s kubectl -n "$SYSTEM_NAMESPACE" "${KUBECTL_SINCE_FLAG[@]}" logs "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/${DISTRO}/podlogs/$SYSTEM_NAMESPACE-$SYSTEM_POD" 2>&1
        k3s kubectl -n "$SYSTEM_NAMESPACE" logs --previous "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/${DISTRO}/podlogs/$SYSTEM_NAMESPACE-$SYSTEM_POD-previous" 2>&1
      done
    done
  fi

}

rke2-k8s-check() {

  # Detect the node role, and check the kube-apiserver when cluster info is collected
  if [ -f "${RKE2_DATA_DIR}/agent/kubelet.kubeconfig" ]; then
    RKE2_AGENT=true
  fi
  if [ -f "/etc/rancher/${DISTRO}/rke2.yaml" ]; then
    RKE2_SERVER=true
  fi

  if [ ! "${COLLECT_CLUSTER}" ]; then
    return
  fi

  if [ "${RKE2_AGENT}" ]; then
    KUBECONFIG="${RKE2_DATA_DIR}/agent/kubelet.kubeconfig"
    if ! "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get --raw='/healthz' --request-timeout=5s > /dev/null 2>&1; then
        API_SERVER_OFFLINE=true
        techo "[!] Kube-apiserver is offline, collecting local pod logs only"
    fi
  fi
  if [ "${RKE2_SERVER}" ]; then
    KUBECONFIG="/etc/rancher/${DISTRO}/rke2.yaml"
    if "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get --raw='/healthz' --request-timeout=5s > /dev/null 2>&1; then
      API_SERVER_OFFLINE=
    elif [[ ! "${API_SERVER_OFFLINE}" ]]; then
      API_SERVER_OFFLINE=true
      techo "[!] Kube-apiserver is offline, collecting local pod logs only"
    fi
  fi

}

rke2-k8s-node() {

  # Pod logs are collected from the kube-apiserver by rke2-k8s-cluster when running on
  # a server node with the cluster collection enabled, otherwise from local files
  if [[ ( "${RKE2_AGENT}" || "${RKE2_SERVER}" ) && ( ! "${COLLECT_CLUSTER}" || ! "${RKE2_SERVER}" || "${API_SERVER_OFFLINE}" ) ]]; then
    techo "Collecting local pod logs"
    copy-local-pod-logs "${TMPDIR}/${DISTRO}/podlogs"
  fi

  if find "${RKE2_DATA_DIR}/agent/pod-manifests" -mindepth 1 -print -quit | grep -q .; then
      techo "Collecting rke2 static pod manifests"
      mkdir -p "${TMPDIR}/${DISTRO}/pod-manifests"
      cp -p "${RKE2_DATA_DIR}/agent/pod-manifests/"* "${TMPDIR}/${DISTRO}/pod-manifests"
    else
      techo "[!] Static pod manifest directory is empty, skipping"
  fi

  techo "Collecting rke2 agent/server logs"
  for RKE2_LOG_DIR in agent server
    do
      if [ -d "${RKE2_DATA_DIR}/${RKE2_LOG_DIR}/logs/" ]; then
        mkdir -p "${TMPDIR}/${DISTRO}/${RKE2_LOG_DIR}-logs"
        # Copy only the current (non-rotated) *.log files
        find "${RKE2_DATA_DIR}/${RKE2_LOG_DIR}/logs" -maxdepth 1 -type f -name '*.log' -exec cp -p {} "${TMPDIR}/${DISTRO}/${RKE2_LOG_DIR}-logs/" \;
      fi
  done

}

rke2-k8s-cluster() {

  if [ "${API_SERVER_OFFLINE}" ]; then
    techo "[!] Kube-apiserver is offline, skipping rke2 cluster logs"
    return
  fi

  if [ "${RKE2_AGENT}" ]; then
    techo "Collecting rke2 cluster logs"
    mkdir -p "${TMPDIR}/${DISTRO}/kubectl/poddescribe"
    KUBECONFIG="${RKE2_DATA_DIR}/agent/kubeproxy.kubeconfig"
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get nodes -o wide > "${TMPDIR}/${DISTRO}/kubectl/nodes" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" describe nodes > "${TMPDIR}/${DISTRO}/kubectl/nodesdescribe" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get nodes -o json > "${TMPDIR}/${DISTRO}/kubectl/nodes.json" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" version > "${TMPDIR}/${DISTRO}/kubectl/version" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get svc -o wide --all-namespaces > "${TMPDIR}/${DISTRO}/kubectl/services" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" api-resources > "${TMPDIR}/${DISTRO}/kubectl/api-resources" 2>&1
    KUBECONFIG="${RKE2_DATA_DIR}/agent/rke2controller.kubeconfig"
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get pods -o wide --all-namespaces > "${TMPDIR}/${DISTRO}/kubectl/pods" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get pods --namespace kube-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get pods --namespace cattle-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
    for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" describe pod -n "$SYSTEM_NAMESPACE" > "${TMPDIR}/${DISTRO}/kubectl/poddescribe/$SYSTEM_NAMESPACE" 2>&1
    done
  fi

  if [ "${RKE2_SERVER}" ]; then
    mkdir -p "${TMPDIR}/${DISTRO}/kubectl"
    KUBECONFIG="/etc/rancher/${DISTRO}/rke2.yaml"
    if [ -f /etc/cni/net.d/05-cilium.conflist ]; then
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get CiliumNetworkPolicy -A > "${TMPDIR}/${DISTRO}/kubectl/ciliumnetworkpolicy" 2>&1
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get CiliumClusterwideNetworkPolicy > "${TMPDIR}/${DISTRO}/kubectl/ciliumclusterwidenetworkpolicy" 2>&1
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" -n kube-system exec ds/cilium -c cilium-agent -- cilium status -o json > "${TMPDIR}/${DISTRO}/kubectl/ciliumstatus.json" 2>&1
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list -o json > "${TMPDIR}/${DISTRO}/kubectl/ciliumdbgservicelist.json" 2>&1
    fi

    for OBJECT in "${K8S_OBJECTS[@]}"; do
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get "$OBJECT" -o wide > "${TMPDIR}/${DISTRO}/kubectl/${OBJECT}" 2>&1
    done
    for OBJECT in "${K8S_OBJECTS_NAMESPACED[@]}"; do
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get "$OBJECT" --all-namespaces -o wide > "${TMPDIR}/${DISTRO}/kubectl/${OBJECT}" 2>&1
    done
    for APP_NS in "${SYSTEM_NAMESPACES[@]}"; do
      "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get apps.catalog.cattle.io --ignore-not-found=true --namespace "$APP_NS" 2>&1 | tee -a "${TMPDIR}/${DISTRO}/kubectl/apps" "${TMPDIR}/versions" >/dev/null
    done
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get settings.management.cattle.io --field-selector metadata.name!=cacerts,metadata.name!=internal-cacerts --ignore-not-found=true -o json > "${TMPDIR}/${DISTRO}/kubectl/settings.json" 2>&1
    "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" get features.management.cattle.io --ignore-not-found=true -o json > "${TMPDIR}/${DISTRO}/kubectl/features.json" 2>&1

    techo "Collecting rke2 system pod logs"
    mkdir -p "${TMPDIR}/${DISTRO}/podlogs"
    KUBECONFIG="/etc/rancher/${DISTRO}/rke2.yaml"
    for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
      for SYSTEM_POD in $("${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" -n "$SYSTEM_NAMESPACE" get pods --no-headers -o custom-columns=NAME:.metadata.name); do
        TIMESTAMP_FLAG=()
        # coredns log lines have no timestamps, prefix them for correlation
        if [[ ${SYSTEM_POD} == *coredns* ]]; then
          TIMESTAMP_FLAG+=(--timestamps)
        fi
        "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" -n "$SYSTEM_NAMESPACE" "${KUBECTL_SINCE_FLAG[@]}" logs "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/${DISTRO}/podlogs/${SYSTEM_NAMESPACE}-${SYSTEM_POD}" 2>&1
        "${RKE2_DATA_DIR}"/bin/kubectl --kubeconfig="$KUBECONFIG" -n "$SYSTEM_NAMESPACE" logs --previous "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/${DISTRO}/podlogs/${SYSTEM_NAMESPACE}-${SYSTEM_POD}-previous" 2>&1
      done
    done
  fi

}

pod-k8s-check() {

  if [ ! "${COLLECT_CLUSTER}" ]; then
    return
  fi

  TOKEN=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token)
  CA_CERT=/var/run/secrets/kubernetes.io/serviceaccount/ca.crt
  if ! kubectl get --raw='/healthz' --request-timeout=5s --server="https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT" --certificate-authority=$CA_CERT --token="$TOKEN" > /dev/null 2>&1; then
    API_SERVER_OFFLINE=true
    techo "[!] Kube-apiserver is offline, may not be able to collect any output"
  fi

}

pod-k8s-cluster() {

  if [[ ! "${API_SERVER_OFFLINE}" ]]; then
    techo "Collecting cluster logs"
    mkdir -p "${TMPDIR}/${DISTRO}/kubectl/poddescribe"
    kubectl get nodes -o wide > "${TMPDIR}/${DISTRO}/kubectl/nodes" 2>&1
    kubectl describe nodes > "${TMPDIR}/${DISTRO}/kubectl/nodesdescribe" 2>&1
    kubectl get nodes -o json > "${TMPDIR}/${DISTRO}/kubectl/nodes.json" 2>&1
    kubectl version > "${TMPDIR}/${DISTRO}/kubectl/version" 2>&1
    kubectl get svc -o wide --all-namespaces > "${TMPDIR}/${DISTRO}/kubectl/services" 2>&1
    kubectl api-resources > "${TMPDIR}/${DISTRO}/kubectl/api-resources" 2>&1
    kubectl get pods -o wide --all-namespaces > "${TMPDIR}/${DISTRO}/kubectl/pods" 2>&1
    kubectl get pods --namespace kube-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
    kubectl get pods --namespace cattle-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1

    for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
      kubectl describe pod -n "$SYSTEM_NAMESPACE" > "${TMPDIR}/${DISTRO}/kubectl/poddescribe/$SYSTEM_NAMESPACE" 2>&1
    done

    kubectl get CiliumNetworkPolicy -A > "${TMPDIR}/${DISTRO}/kubectl/ciliumnetworkpolicy" 2>&1
    kubectl get CiliumClusterwideNetworkPolicy > "${TMPDIR}/${DISTRO}/kubectl/ciliumclusterwidenetworkpolicy" 2>&1
    kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium status -o json > "${TMPDIR}/${DISTRO}/kubectl/ciliumstatus.json" 2>&1
    kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list -o json > "${TMPDIR}/${DISTRO}/kubectl/ciliumdbgservicelist.json" 2>&1

    for OBJECT in "${K8S_OBJECTS[@]}"; do
      kubectl get "$OBJECT" -o wide > "${TMPDIR}/${DISTRO}/kubectl/${OBJECT}" 2>&1
    done
    for OBJECT in "${K8S_OBJECTS_NAMESPACED[@]}"; do
      kubectl get "$OBJECT" --all-namespaces -o wide > "${TMPDIR}/${DISTRO}/kubectl/${OBJECT}" 2>&1
    done
    for APP_NS in "${SYSTEM_NAMESPACES[@]}"; do
      kubectl get apps.catalog.cattle.io --ignore-not-found=true --namespace "$APP_NS" 2>&1 | tee -a "${TMPDIR}/${DISTRO}/kubectl/apps" "${TMPDIR}/versions" >/dev/null
    done

    techo "Collecting system pod logs"
    mkdir -p "${TMPDIR}/${DISTRO}/podlogs"
    for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
      for SYSTEM_POD in $(kubectl -n "$SYSTEM_NAMESPACE" get pods --no-headers -o custom-columns=NAME:.metadata.name); do
        TIMESTAMP_FLAG=()
        # coredns log lines have no timestamps, prefix them for correlation
        if [[ ${SYSTEM_POD} == *coredns* ]]; then
          TIMESTAMP_FLAG+=(--timestamps)
        fi
        kubectl -n "$SYSTEM_NAMESPACE" "${KUBECTL_SINCE_FLAG[@]}" logs "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/${DISTRO}/podlogs/${SYSTEM_NAMESPACE}-${SYSTEM_POD}" 2>&1
        kubectl -n "$SYSTEM_NAMESPACE" logs --previous "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/${DISTRO}/podlogs/${SYSTEM_NAMESPACE}-${SYSTEM_POD}-previous" 2>&1
      done
    done
  fi

}

kubeadm-k8s-node() {

  KUBEADM_STATIC_DIR="/etc/kubernetes/manifests/"

  techo "Collecting k8s kubeadm local pod logs"
  copy-local-pod-logs "${TMPDIR}/kubeadm/podlogs"

  techo "Collecting k8s kubeadm static pods info and containers logs"
  mkdir -p "${TMPDIR}/kubeadm"
  if [ -d /var/log/containers/ ]; then
     cp -rp /var/log/containers "${TMPDIR}/kubeadm/containers-varlogs"
  fi
  if [ -d $KUBEADM_STATIC_DIR ]; then
     ls -lah $KUBEADM_STATIC_DIR > "${TMPDIR}/kubeadm/staticpodlist" 2>&1
  fi

}

kubeadm-k8s-cluster() {

  if ! command -v kubeadm >/dev/null 2>&1; then
    techo "error: kubeadm command not found"
    exit 1
  fi

  if ! command -v kubectl >/dev/null 2>&1; then
    techo "error: kubectl command not found"
    exit 1
  fi

  # Use $KUBECONFIG if set, otherwise ~/.kube/config, falling back to the kubeadm admin kubeconfig
  if [ -z "${KUBECONFIG}" ]
    then
      if [ -f "${HOME}/.kube/config" ]
        then
          KUBECONFIG="${HOME}/.kube/config"
        else
          KUBECONFIG=/etc/kubernetes/admin.conf
      fi
  fi
  if [ ! -f "${KUBECONFIG}" ]
    then
      techo "[!] kubeconfig ${KUBECONFIG} not found, kubectl commands may fail. Run with -C on a control plane node, or set KUBECONFIG"
  fi
  techo "Using kubeconfig ${KUBECONFIG}"
  techo "Collecting k8s kubeadm cluster logs"
  mkdir -p "${TMPDIR}/kubeadm/kubectl"
  kubectl --kubeconfig="$KUBECONFIG" get nodes -o wide > "${TMPDIR}/kubeadm/kubectl/nodes" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" describe nodes > "${TMPDIR}/kubeadm/kubectl/nodesdescribe" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" get nodes -o json > "${TMPDIR}/kubeadm/kubectl/nodes.json" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" version > "${TMPDIR}/kubeadm/kubectl/version" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" get pods -o wide --all-namespaces > "${TMPDIR}/kubeadm/kubectl/pods" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" get pods --namespace kube-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" get pods --namespace cattle-system -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[*].image >> "${TMPDIR}/versions" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" get svc -o wide --all-namespaces > "${TMPDIR}/kubeadm/kubectl/services" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" cluster-info dump > "${TMPDIR}/kubeadm/kubectl/cluster-info_dump" 2>&1

  kubectl --kubeconfig="$KUBECONFIG" api-resources > "${TMPDIR}/kubeadm/kubectl/api-resources" 2>&1
  KUBEADM_OBJECTS=(clusterroles clusterrolebindings crds mutatingwebhookconfigurations namespaces nodes pv validatingwebhookconfigurations)
  KUBEADM_OBJECTS_NAMESPACED=(apiservices configmaps cronjobs deployments daemonsets endpoints events helmcharts hpa ingress jobs leases pods pvc replicasets roles rolebindings statefulsets)
  for OBJECT in "${KUBEADM_OBJECTS[@]}"; do
    kubectl --kubeconfig="$KUBECONFIG" get "$OBJECT" -o wide > "${TMPDIR}/kubeadm/kubectl/${OBJECT}" 2>&1
  done
  for OBJECT in "${KUBEADM_OBJECTS_NAMESPACED[@]}"; do
    kubectl --kubeconfig="$KUBECONFIG" get "$OBJECT" --all-namespaces -o wide > "${TMPDIR}/kubeadm/kubectl/${OBJECT}" 2>&1
  done

  mkdir -p "${TMPDIR}/kubeadm/podlogs"
  techo "Collecting k8s kubeadm system pod logs"
  for SYSTEM_NAMESPACE in "${SYSTEM_NAMESPACES[@]}"; do
    for SYSTEM_POD in $(kubectl --kubeconfig="$KUBECONFIG" -n "$SYSTEM_NAMESPACE" get pods --no-headers -o custom-columns=NAME:.metadata.name); do
      TIMESTAMP_FLAG=()
      # coredns log lines have no timestamps, prefix them for correlation
      if [[ ${SYSTEM_POD} == *coredns* ]]; then
        TIMESTAMP_FLAG+=(--timestamps)
      fi
      kubectl --kubeconfig="$KUBECONFIG" -n "$SYSTEM_NAMESPACE" logs "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/kubeadm/podlogs/${SYSTEM_NAMESPACE}-${SYSTEM_POD}" 2>&1
      kubectl --kubeconfig="$KUBECONFIG" -n "$SYSTEM_NAMESPACE" logs --previous "${TIMESTAMP_FLAG[@]}" --all-containers "$SYSTEM_POD" > "${TMPDIR}/kubeadm/podlogs/${SYSTEM_NAMESPACE}-${SYSTEM_POD}-previous" 2>&1
    done
  done

  techo "Collecting k8s kubeadm metrics"
  kubectl --kubeconfig="$KUBECONFIG" top node > "${TMPDIR}/kubeadm/metrics_pod" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" top pod > "${TMPDIR}/kubeadm/metrics_nodes" 2>&1
  kubectl --kubeconfig="$KUBECONFIG" top pod --containers=true > "${TMPDIR}/kubeadm/metrics_containers" 2>&1

}

var-log() {

  if [ "${OBFUSCATE}" ]
    then
      EXCLUDE_FILES=( ! \( -name "*.gz" -o -name "*.bz2" -o -name "*.xz" \) )
  fi

  if [ -n "${START_DAY}" ]
    then
      DEFAULT_LOG_DAYS="$START_DAY"
  fi

  techo "Collecting system logs from /var/log"
  mkdir -p "${TMPDIR}/systemlogs"

  for LOG_FILE in "${VAR_LOG_FILES[@]}"
    do
      if ls "/var/log/${LOG_FILE}"* >/dev/null 2>&1
        then
          find "/var/log/${LOG_FILE}"* -mtime -"${DEFAULT_LOG_DAYS}" -type f "${EXCLUDE_FILES[@]}" -exec cp -p {} "${TMPDIR}/systemlogs/" \;
      fi
  done

  for STAT_PACKAGE in atop sa sysstat
    do
      if [ -d "/var/log/${STAT_PACKAGE}" ]
        then
          mkdir -p "${TMPDIR}/systemlogs/${STAT_PACKAGE}-data"
          find "/var/log/${STAT_PACKAGE}" -mtime -"${DEFAULT_LOG_DAYS}" -type f "${EXCLUDE_FILES[@]}" -exec cp -p {} "${TMPDIR}/systemlogs/${STAT_PACKAGE}-data" \;
      fi
  done

}

journald-log() {

  local -a JOURNALCTL_CMD=(journalctl --since "$JOURNAL_START")
  [ -n "${UNTIL_FLAG[*]}" ] && JOURNALCTL_CMD+=("${UNTIL_FLAG[@]}")

  techo "Collecting system logs from journald"
  mkdir -p "${TMPDIR}/journald"
  for JOURNALD_LOG in "${JOURNALD_LOGS[@]}"; do
    if grep "$JOURNALD_LOG.service" "${TMPDIR}/systeminfo/systemd-unit-files" > /dev/null 2>&1; then
      "${JOURNALCTL_CMD[@]}" --unit="$JOURNALD_LOG" > "${TMPDIR}/journald/$JOURNALD_LOG"
    fi
  done

}

summary() {
  SUMMARY="${TMPDIR}/summary.txt"

  {
    echo "Rancher 2.x Logs Collector Summary"
    echo "=================================="
    echo
    echo "Generated: $(date)"
    echo "Hostname:  $(hostname 2>/dev/null)"
    echo "Kernel:    $(uname -r 2>/dev/null)"
    echo "Distro:    ${DISTRO:-unknown}"
    echo "Init:      ${INIT:-unknown}"
    echo "Scope:    ${COLLECTION_SCOPE}"
    echo "Obfuscate: ${OBFUSCATE:+enabled}"
    [ -z "${OBFUSCATE}" ] && echo "Obfuscate: disabled"
    echo

    echo "OS"
    echo "--"
    [ -f /etc/os-release ] && grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
    echo

    echo "System"
    echo "------"
    [ -f "${TMPDIR}/systeminfo/uptime" ] && cat "${TMPDIR}/systeminfo/uptime"
    [ -f "${TMPDIR}/systeminfo/freeh" ] && cat "${TMPDIR}/systeminfo/freeh"
    echo
    echo "Disk usage >= 80%:"
    [ -f "${TMPDIR}/systeminfo/dfh" ] && awk 'NR==1 || int($5) >= 80 {print}' "${TMPDIR}/systeminfo/dfh"
    echo
    echo "Inode usage >= 80%:"
    [ -f "${TMPDIR}/systeminfo/dfi" ] && awk 'NR==1 || int($5) >= 80 {print}' "${TMPDIR}/systeminfo/dfi"
    echo

    echo "Versions"
    echo "--------"
    [ -f "${TMPDIR}/versions" ] && cat "${TMPDIR}/versions"
    echo

    echo "Kubernetes Nodes"
    echo "----------------"
    find "${TMPDIR}" -path "*/kubectl/nodes" -type f -exec sh -c 'echo "--- $1"; cat "$1"' _ {} \;
    echo

    echo "Kubernetes Version"
    echo "------------------"
    find "${TMPDIR}" -path "*/kubectl/version" -type f -exec sh -c 'echo "--- $1"; cat "$1"' _ {} \;
    echo

    echo "Rancher Pods"
    echo "------------"
    find "${TMPDIR}" -path "*/kubectl/pods" -type f -exec sh -c 'echo "--- $1"; grep -E "cattle-system|rancher" "$1" || true' _ {} \;
    echo

    echo "Fleet Pods"
    echo "----------"
    find "${TMPDIR}" -path "*/kubectl/pods" -type f -exec sh -c 'echo "--- $1"; grep -E "cattle-fleet-system|cattle-fleet-local-system|fleet-system|fleet-default" "$1" || true' _ {} \;
    echo

    echo "Pods Not Running"
    echo "--------------------"
    find "${TMPDIR}" -path "*/kubectl/pods" -type f -exec sh -c 'echo "--- $1"; awk "NR==1 || (\$4 != \"Running\" && \$4 != \"Completed\" && \$4 != \"Succeeded\")" "$1"' _ {} \;
    echo

    echo "Recent Warning Events"
    echo "---------------------"
    find "${TMPDIR}" -path "*/kubectl/events" -type f -exec sh -c 'echo "--- $1"; grep -i "Warning" "$1" | tail -25 || true' _ {} \;
    echo

    echo "Collector Contents"
    echo "------------------"
    find "${TMPDIR}" -maxdepth 2 -type f 2>/dev/null | sed "s#${TMPDIR}/##" | sort

  } > "${SUMMARY}" 2>&1
}

rke-certs() {

  techo "Collecting k8s directory state"
  mkdir -p "${TMPDIR}/${DISTRO}/directories"
  if [ -d /opt/rke/etc/kubernetes/ssl ]; then
    find /opt/rke/etc/kubernetes/ssl -type f -exec ls -la {} \; > "${TMPDIR}/${DISTRO}/directories/findoptrkeetckubernetesssl" 2>&1
  elif [ -d /etc/kubernetes/ssl ]; then
    find /etc/kubernetes/ssl -type f -exec ls -la {} \; > "${TMPDIR}/${DISTRO}/directories/findetckubernetesssl" 2>&1
  fi

  techo "Collecting k8s certificates"
  mkdir -p "${TMPDIR}/${DISTRO}/certs"
  if [ -d /opt/rke/etc/kubernetes/ssl ]; then
    CERTS=$(find /opt/rke/etc/kubernetes/ssl -type f -name '*.pem' ! -name '*-key.pem')
    for CERT in $CERTS; do
      openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/${DISTRO}/certs/$(basename "$CERT")" 2>&1
    done
    if [ -d /opt/rke/etc/kubernetes/.tmp ]; then
      mkdir -p "${TMPDIR}/${DISTRO}/tmpcerts"
      TMPCERTS=$(find /opt/rke/etc/kubernetes/.tmp -type f -name "*.pem" ! -name "*-key.pem")
      for TMPCERT in $TMPCERTS; do
        openssl x509 -in "$TMPCERT" -text -noout > "${TMPDIR}/${DISTRO}/tmpcerts/$(basename "$TMPCERT")" 2>&1
      done
    fi
  elif [ -d /etc/kubernetes/ssl ]; then
    CERTS=$(find /etc/kubernetes/ssl -type f -name '*.pem' ! -name '*-key.pem')
    for CERT in $CERTS; do
      openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/${DISTRO}/certs/$(basename "$CERT")" 2>&1
    done
    if [ -d /etc/kubernetes/.tmp ]; then
      mkdir -p "${TMPDIR}/${DISTRO}/tmpcerts"
      TMPCERTS=$(find /etc/kubernetes/.tmp -type f -name '*.pem' ! -name '*-key.pem')
      for TMPCERT in $TMPCERTS; do
        openssl x509 -in "$TMPCERT" -text -noout > "${TMPDIR}/${DISTRO}/tmpcerts/$(basename "$TMPCERT")" 2>&1
      done
    fi
  fi

}

k3s-certs() {

  if [ -d "${K3S_DATA_DIR}" ]
    then
      techo "Collecting k3s directory state"
      mkdir -p "${TMPDIR}/${DISTRO}/directories"
      ls -lah "${K3S_DATA_DIR}/agent" > "${TMPDIR}/${DISTRO}/directories/k3sagent" 2>&1
      ls -lahR "${K3S_DATA_DIR}/server/manifests" > "${TMPDIR}/${DISTRO}/directories/k3sservermanifests" 2>&1
      ls -lahR "${K3S_DATA_DIR}/server/tls" > "${TMPDIR}/${DISTRO}/directories/k3sservertls" 2>&1
      techo "Collecting k3s certificates"
      mkdir -p "${TMPDIR}/${DISTRO}/certs/"{agent,server}
      AGENT_CERTS=$(find "${K3S_DATA_DIR}/agent" -maxdepth 1 -type f -name "*.crt" ! -name "*-ca.crt")
      for CERT in $AGENT_CERTS
        do
          openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/${DISTRO}/certs/agent/$(basename "$CERT")" 2>&1
      done
      if [ -d "${K3S_DATA_DIR}/server/tls" ]; then
        techo "Collecting k3s server certificates"
        SERVER_CERTS=$(find "${K3S_DATA_DIR}/server/tls" -maxdepth 1 -type f -name "*.crt" ! -name "*-ca.crt")
        for CERT in $SERVER_CERTS
          do
            openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/${DISTRO}/certs/server/$(basename "$CERT")" 2>&1
        done
      fi
  fi

}

kubeadm-certs() {

  if ! command -v openssl >/dev/null 2>&1; then
    techo "error: openssl command not found"
    exit 1
  fi

  if [ -d /etc/kubernetes/pki/ ]
    then
      techo "Collecting k8s kubeadm directory state"
      mkdir -p "${TMPDIR}/kubeadm/directories"
      ls -lah /etc/kubernetes/ > "${TMPDIR}/kubeadm/directories/kubeadm" 2>&1
      techo "Collecting k8s kubeadm certificates"
      mkdir -p "${TMPDIR}/kubeadm/pki/"{server,kubelet}
      SERVER_CERTS=$(find /etc/kubernetes/pki/ -maxdepth 2 -type f -name "*.crt" ! -name "*-ca.crt")
      for CERT in $SERVER_CERTS
        do
          openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/kubeadm/pki/server/$(basename "$CERT")" 2>&1
      done
      if [ -d /var/lib/kubelet/pki/ ]; then
        techo "Collecting kubelet certificates"
        AGENT_CERTS=$(find /var/lib/kubelet/pki/ -maxdepth 2 -type f -name "*.crt" ! -name "*-ca.crt")
        for CERT in $AGENT_CERTS
          do
            openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/kubeadm/pki/kubelet/$(basename "$CERT")" 2>&1
        done
      fi
  fi

}

rke2-certs() {

  if [ -d "${RKE2_DATA_DIR}" ]
    then
      techo "Collecting rke2 directory state"
      mkdir -p "${TMPDIR}/${DISTRO}/directories"
      ls -lah "${RKE2_DATA_DIR}/agent" > "${TMPDIR}/${DISTRO}/directories/rke2agent" 2>&1
      ls -lahR "${RKE2_DATA_DIR}/server/manifests" > "${TMPDIR}/${DISTRO}/directories/rke2servermanifests" 2>&1
      ls -lahR "${RKE2_DATA_DIR}/server/tls" > "${TMPDIR}/${DISTRO}/directories/rke2servertls" 2>&1
      techo "Collecting rke2 certificates"
      mkdir -p "${TMPDIR}/${DISTRO}/certs/"{agent,server}
      AGENT_CERTS=$(find "${RKE2_DATA_DIR}/agent" -maxdepth 1 -type f -name "*.crt" ! -name "*-ca.crt")
      for CERT in $AGENT_CERTS
        do
          openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/${DISTRO}/certs/agent/$(basename "$CERT")" 2>&1
      done
      if [ -d "${RKE2_DATA_DIR}/server/tls" ]; then
        techo "Collecting rke2 server certificates"
        SERVER_CERTS=$(find "${RKE2_DATA_DIR}/server/tls" -maxdepth 1 -type f -name "*.crt" ! -name "*-ca.crt")
        for CERT in $SERVER_CERTS
          do
            openssl x509 -in "$CERT" -text -noout > "${TMPDIR}/${DISTRO}/certs/server/$(basename "$CERT")" 2>&1
        done
      fi
  fi

}

rke-etcd() {

  techo "Collecting rke etcd info"
  mkdir -p "${TMPDIR}/etcd"
  if [ -d /var/lib/etcd ]; then
    find /var/lib/etcd -type f -exec ls -la {} \; > "${TMPDIR}/etcd/findvarlibetcd" 2>&1
  elif [ -d /opt/rke/var/lib/etcd ]; then
    find /opt/rke/var/lib/etcd -type f -exec ls -la {} \; > "${TMPDIR}/etcd/findoptrkevarlibetcd" 2>&1
  fi

  if [ -d /opt/rke/etcd-snapshots ]; then
    find /opt/rke/etcd-snapshots -type f -exec ls -la {} \; > "${TMPDIR}/etcd/findoptrkeetcdsnapshots" 2>&1
  fi

  if docker ps --format='{{.Names}}' | grep -q ^etcd$ >/dev/null 2>&1; then
    techo "Collecting etcdctl info"
    docker exec etcd etcdctl member list > "${TMPDIR}/etcd/memberlist" 2>&1
    ETCDCTL_ENDPOINTS=$(cut -d, -f5 "${TMPDIR}/etcd/memberlist" | sed -e 's/ //g' | paste -sd ',')
    docker exec -e ETCDCTL_ENDPOINTS="$ETCDCTL_ENDPOINTS" etcd etcdctl endpoint status --write-out table > "${TMPDIR}/etcd/endpointstatus" 2>&1
    docker exec -e ETCDCTL_ENDPOINTS="$ETCDCTL_ENDPOINTS" etcd etcdctl endpoint health > "${TMPDIR}/etcd/endpointhealth" 2>&1
    docker exec -e ETCDCTL_ENDPOINTS="$ETCDCTL_ENDPOINTS" etcd etcdctl alarm list > "${TMPDIR}/etcd/alarmlist" 2>&1

    techo "Collecting rke etcd metrics"
    KEY=$(find /etc/kubernetes/ssl/ -name "kube-etcd-*-key.pem" | head -n1)
    CERT="${KEY//-key/}"
    ETCD_ENDPOINTS=$(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}:2379\b' "${TMPDIR}/etcd/memberlist" | uniq)
    for ENDPOINT in ${ETCD_ENDPOINTS}
      do
        curl -sL --connect-timeout 5 --cacert /etc/kubernetes/ssl/kube-ca.pem --key "$KEY" --cert "$CERT" "https://$ENDPOINT/metrics" > "${TMPDIR}/etcd/etcd-metrics-${ENDPOINT}.txt"
    done
  fi

}

rke2-etcd() {

  if [ ! "${CONTAINERD_OFFLINE}" ]
    then
      RKE2_ETCD="$("${RKE2_DATA_DIR}"/bin/crictl ps --quiet --label io.kubernetes.container.name=etcd --state running)"
      if [ -n "${RKE2_ETCD}" ]; then
        techo "Collecting rke2 etcd info"
        mkdir -p "${TMPDIR}/etcd"
        ETCD_CERT="${RKE2_DATA_DIR}/server/tls/etcd/server-client.crt"
        ETCD_KEY="${RKE2_DATA_DIR}/server/tls/etcd/server-client.key"
        ETCD_CACERT="${RKE2_DATA_DIR}/server/tls/etcd/server-ca.crt"
        "${RKE2_DATA_DIR}"/bin/crictl exec "$RKE2_ETCD" etcdctl --cert "$ETCD_CERT" --key "$ETCD_KEY" --cacert "$ETCD_CACERT" member list > "${TMPDIR}/etcd/memberlist" 2>&1
        ETCDCTL_ENDPOINTS="$(cut -d, -f5 "${TMPDIR}/etcd/memberlist" | sed -e 's/ //g' | paste -sd ',')"
        "${RKE2_DATA_DIR}"/bin/crictl exec "$RKE2_ETCD" etcdctl --cert "$ETCD_CERT" --key "$ETCD_KEY" --cacert "$ETCD_CACERT" --endpoints="$ETCDCTL_ENDPOINTS" --write-out table endpoint status > "${TMPDIR}/etcd/endpointstatus" 2>&1
        "${RKE2_DATA_DIR}"/bin/crictl exec "$RKE2_ETCD" etcdctl --cert "$ETCD_CERT" --key "$ETCD_KEY" --cacert "$ETCD_CACERT" --endpoints="$ETCDCTL_ENDPOINTS" endpoint health > "${TMPDIR}/etcd/endpointhealth" 2>&1
        "${RKE2_DATA_DIR}"/bin/crictl exec "$RKE2_ETCD" etcdctl --cert "$ETCD_CERT" --key "$ETCD_KEY" --cacert "$ETCD_CACERT" --endpoints="$ETCDCTL_ENDPOINTS" alarm list > "${TMPDIR}/etcd/alarmlist" 2>&1

        techo "Collecting rke2 etcd metrics"
        ETCD_ENDPOINTS=$(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}:2381\b' "${RKE2_DATA_DIR}/server/db/etcd/config" | uniq)
        for ENDPOINT in ${ETCD_ENDPOINTS}
          do
            curl -s --connect-timeout 5 "http://$ENDPOINT/metrics" > "${TMPDIR}/etcd/etcd-metrics-${ENDPOINT}.txt"
        done
      fi
    else
      techo "[!] Containerd is offline, skipping etcd collection"
  fi

  if [ -d "${RKE2_DATA_DIR}/server/db/etcd" ]; then
    mkdir -p "${TMPDIR}/etcd"
    find "${RKE2_DATA_DIR}/server/db/etcd" -type f -exec ls -la {} \; > "${TMPDIR}/etcd/findserverdbetcd" 2>&1
  fi
  if [ -d "${RKE2_DATA_DIR}/server/db/snapshots" ]; then
    find "${RKE2_DATA_DIR}/server/db/snapshots" -type f -exec ls -la {} \; > "${TMPDIR}/etcd/findserverdbsnapshots" 2>&1
  fi

}

k3s-etcd() {

  if (echo > /dev/tcp/127.0.0.1/2379) >/dev/null 2>&1; then
    techo "Collecting k3s etcd info"
    mkdir -p "${TMPDIR}/etcd"
    K3S_DIR="${K3S_DATA_DIR}"
    ETCD_CERT="${K3S_DIR}/server/tls/etcd/server-client.crt"
    ETCD_KEY="${K3S_DIR}/server/tls/etcd/server-client.key"
    ETCD_CACERT="${K3S_DIR}/server/tls/etcd/server-ca.crt"
    curl -sL --cacert "$ETCD_CACERT" --key "$ETCD_KEY" --cert "$ETCD_CERT" https://localhost:2379/v3/cluster/member/list -X POST > "${TMPDIR}/etcd/memberlist.json" 2>&1

    techo "Collecting k3s etcd metrics"
    ETCD_ENDPOINTS=$(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}:2379\b' "${TMPDIR}/etcd/memberlist.json" | uniq)
    for ENDPOINT in ${ETCD_ENDPOINTS}
      do
        curl -sL --connect-timeout 5 --cacert "$ETCD_CACERT" --key "$ETCD_KEY" --cert "$ETCD_CERT" "https://$ENDPOINT/metrics" > "${TMPDIR}/etcd/etcd-metrics-$ENDPOINT.txt"
    done
  fi

}

kubeadm-etcd() {

  KUBEADM_ETCD_DIR="/var/lib/etcd/"
  KUBEADM_ETCD_CERTS="/etc/kubernetes/pki/etcd/"

  if ! command -v etcdctl >/dev/null 2>&1; then
    techo "[!] etcdctl command not found, skipping kubeadm etcd collection"
    return
  fi

  if [ -d "$KUBEADM_ETCD_DIR" ]; then
    techo "Collecting kubeadm etcd info"
    mkdir -p "${TMPDIR}/etcd"
    ETCDCTL_ENDPOINTS=$(etcdctl --cert "${KUBEADM_ETCD_CERTS}/server.crt" --key "${KUBEADM_ETCD_CERTS}/server.key" --cacert "${KUBEADM_ETCD_CERTS}/ca.crt" --write-out="simple" endpoint status | cut -d "," -f 1)
    etcdctl --endpoints="$ETCDCTL_ENDPOINTS" --cert "${KUBEADM_ETCD_CERTS}/server.crt" --key "${KUBEADM_ETCD_CERTS}/server.key" --cacert "${KUBEADM_ETCD_CERTS}/ca.crt" --write-out table endpoint status > "${TMPDIR}/etcd/endpointstatus" 2>&1
    etcdctl --endpoints="$ETCDCTL_ENDPOINTS" --cert "${KUBEADM_ETCD_CERTS}/server.crt" --key "${KUBEADM_ETCD_CERTS}/server.key" --cacert "${KUBEADM_ETCD_CERTS}/ca.crt" endpoint health > "${TMPDIR}/etcd/endpointhealth" 2>&1
    etcdctl --endpoints="$ETCDCTL_ENDPOINTS" --cert "${KUBEADM_ETCD_CERTS}/server.crt" --key "${KUBEADM_ETCD_CERTS}/server.key" --cacert "${KUBEADM_ETCD_CERTS}/ca.crt" alarm list > "${TMPDIR}/etcd/alarmlist" 2>&1
  fi

  if [ -d "$KUBEADM_ETCD_DIR" ]; then
    find "$KUBEADM_ETCD_DIR" -type f -exec ls -la {} \; > "${TMPDIR}/etcd/findserverdbetcd" 2>&1
  fi

}

collect-node() {

  # Collect the information specific to this node (OS, container runtime, local logs, certificates, etcd data)
  if [ "$DISTRO" = "pod" ]
    then
      techo "[!] Running in a pod, skipping node collection. To collect node-level output, run the logs collector directly on a node"
      return
  fi

  system-all
  networking
  var-log
  if [ "$INIT" = "systemd" ]; then
      journald-log
  fi

  case "$OSRELEASE" in
    rhel|centos|ol)
      system-rhel
      ;;
    ubuntu)
      system-ubuntu
      ;;
    sles|opensuse-leap)
      system-sles
      ;;
    sle-micro|sl-micro|opensuse-leap-micro)
      system-sles
      ;;
    mariner|azurelinux)
      system-azure
      ;;
    *)
      echo "[!] Unsupported OS: $OSRELEASE"
      ;;
  esac

  case "$DISTRO" in
    rke2|k3s|rke) node_actions="logs k8s-node certs etcd" ;;
    kubeadm)      node_actions="k8s-node certs etcd" ;;
  esac

  for action in $node_actions; do
    "${DISTRO}-${action}"
  done

}

collect-cluster() {

  # Collect the information shared by the whole cluster (Kubernetes objects, pod logs via the kube-apiserver, Rancher CRDs)
  "${DISTRO}-k8s-cluster"

  if [ ! "$API_SERVER_OFFLINE" ]; then
      provisioning-crds
    else
      techo "[!] Kube-apiserver is offline, skipping provisioning CRDs"
  fi

}

timeout_cmd() {

  # Watch the most recently started background job and kill it if it runs
  # longer than $TIMEOUT seconds. $1 is a label used in timeout messages.
  local WPID=$!
  local label="${1:-command}"
  local WATCHDOG rc
  if [ -z "$WPID" ]
    then
      techo "timeout_cmd: no background command to watch"
      return 1
  fi

  # Run the watchdog in the background so this function returns as soon as the
  # command exits, instead of always waiting for the full timeout.
  (
    elapsed=0
    while [ "$elapsed" -lt "$TIMEOUT" ]
      do
        sleep 1
        kill -0 "$WPID" > /dev/null 2>&1 || exit 0
        elapsed=$((elapsed + 1))
    done
    techo "$label command timed out, killing process to prevent hanging."
    kill "$WPID" > /dev/null 2>&1
    # If the command ignores SIGTERM, force it to exit
    sleep 5
    kill -0 "$WPID" > /dev/null 2>&1 && kill -9 "$WPID" > /dev/null 2>&1
  ) &
  WATCHDOG=$!

  wait "$WPID"
  rc=$?

  # Stop the watchdog so it cannot act after the command has been reaped
  kill "$WATCHDOG" > /dev/null 2>&1
  wait "$WATCHDOG" > /dev/null 2>&1

  return "$rc"
}

archive() {

  DIR_NAME=$(dirname "$TMPDIR_BASE")
  local archive_path="${DIR_NAME}/${ARCHIVE_BASE}.tar.gz"
  local tar_err status

  tar_err=$(tar -czf "$archive_path" -C "$TMPDIR_BASE" . 2>&1 >/dev/null)
  status=$?
  if [ "$status" -ne 0 ]
    then
      # A partial archive still looks like a valid .tar.gz, so quarantine it
      # instead of leaving it where it could be uploaded as a complete
      # collection.
      if [ -f "$archive_path" ]
        then
          mv -f "$archive_path" "${archive_path}.incomplete" 2>/dev/null
      fi
      techo "Creating the tar archive did not complete successfully (tar exit ${status})"
      printf '%s\n' "$tar_err" >&2
      return 1
  fi

  # Cheap integrity check: the listing has to decompress cleanly.
  if ! tar -tzf "$archive_path" >/dev/null 2>&1
    then
      mv -f "$archive_path" "${archive_path}.incomplete" 2>/dev/null
      techo "The archive failed its integrity check and was quarantined"
      return 1
  fi

  techo "Created ${archive_path}"
  return 0

}

obfuscate() {

  if ! command -v python3 >/dev/null 2>&1
    then
      console "[!] python3 not found: obfuscation cannot run"
      return 2
  fi

  techo "Obfuscating ${TMPDIR_BASE}"

  # Default the map next to the archive, named after it, so two collections
  # in the same output directory cannot share or contaminate each other's
  # mapping. It is never inside the tree being obfuscated.
  local map_path
  if [ -n "${ARCHIVE_BASE:-}" ]; then
    map_path="$(dirname "$TMPDIR_BASE")/${ARCHIVE_BASE}.obfuscation-map.json"
  else
    # Standalone mode: setup() never ran, so there is no archive name.
    map_path="$(dirname "$TMPDIR_BASE")/$(basename "$TMPDIR_BASE").obfuscation-map.json"
  fi

  local -a obf_args=(--root "$TMPDIR_BASE")
  [ -n "${OBFUSCATE_SEED}" ] && obf_args+=(--seed "$OBFUSCATE_SEED")
  obf_args+=(--map "$map_path")
  [ "${OBFUSCATE_ALLOW_SKIPPED}" = "true" ] && obf_args+=(--allow-skipped)
  [ "${OBFUSCATE_NO_RENAME}" = "true" ] && obf_args+=(--no-rename)

  local item
  for item in ${OBFUSCATE_HOSTS[@]+"${OBFUSCATE_HOSTS[@]}"}; do
    obf_args+=(--known-host "$item")
  done
  for item in ${OBFUSCATE_USERS[@]+"${OBFUSCATE_USERS[@]}"}; do
    obf_args+=(--known-user "$item")
  done

  local summary status
  summary=$(python3 - "${obf_args[@]}" << 'PYEOF'
#!/usr/bin/env python3
"""Obfuscation engine for rancher2_logs_collector.sh.

Design notes (the "why" lives in the plan):

  * Keyed, deterministic mapping (HMAC-SHA256). No word lists, so there is
    nothing to exhaust and no malformed tokens.
  * IPv4/IPv6 stay syntactically valid addresses. A keyed per-octet
    permutation hides the real ranges while preserving subnet structure, so
    "these two hosts are in the same /24" still holds after obfuscation.
  * Hostnames are dictionary driven. The engine harvests node names and
    hostnames from the collection itself (the first column of
    `kubectl get nodes`, `hostname`/`hostname -f`, `/etc/hosts`, DNS search
    domains and certificate CN/SAN entries) and only replaces those. There is
    no "looks like a hostname" heuristic, so CRD names, API groups, PVC names,
    sysctl keys and Calico labels are left readable. A hostname that is not in
    the harvested set is left alone; host obfuscation is best effort.
  * Users are the non-system accounts. Locally those are harvested from
    `/etc/passwd` (UID >= 1000) and from the accounts the collection actually
    shows in `ps` and the system logs.
  * UUIDs, 32/64 character hex IDs, certificate serials and version strings
    are programmatic values, not identifiers, and are left alone.
  * One regex pass per file with a callback, so overlapping tokens cannot
    corrupt each other and the output does not depend on iteration order.
  * Streaming and byte oriented: no whole-file reads, no decode failures,
    arbitrary bytes round-trip unchanged.
  * Atomic rewrite preserving mode, ownership and mtime. Symlinks and
    non-regular files are skipped and reported, never followed.
  * Verification runs inline while writing, so the tree is walked once.
  * A map file makes a re-run over a leftover tree idempotent and resumable.
    It is never written inside the tree being obfuscated.

stdout carries a summary with counts only. Anything identifying - leak
reports, skipped paths, the map location - goes to stderr, because the caller
appends stdout to a log file that ends up inside the archive.
"""

import argparse
import binascii
import bz2
import glob
import gzip
import hashlib
import hmac
import ipaddress
import json
import os
import re
import stat
import sys
import tempfile
import time
import zlib

try:
    import lzma
except ImportError:      # pragma: no cover - some builds omit liblzma
    lzma = None

VERSION = 3
CHUNK = 1 << 20
OVERLAP = 4096        # must exceed the longest token any pattern can match

# Decompression failures surface as a mix of these depending on the codec.
READ_ERRORS = (OSError, EOFError, ValueError, zlib.error)
if lzma is not None:
    READ_ERRORS += (lzma.LZMAError,)

CATS = ("ipv4", "ipv6", "mac", "machineid", "hostlabel", "host",
        "user", "uid", "email", "token")

# Literals that say nothing about the environment.
IPV4_KEEP = frozenset({
    "0.0.0.0", "255.255.255.255",
    "127.0.0.1", "127.0.0.0", "127.0.1.1", "127.1.1.1",
})
IPV6_KEEP = frozenset({"::", "::1"})

# Hostnames that are never environment identifying.
NEVER_MAP = frozenset({
    "localhost", "localhost.localdomain", "localdomain",
    "ip6-localhost", "ip6-loopback",
    # Standard aliases from the stock /etc/hosts file.
    "ip6-allnodes", "ip6-allrouters", "ip6-allhosts",
    "ipv6-localhost", "ipv6-loopback", "ipv6-localnet",
    "ipv6-mcastprefix", "ipv6-allnodes", "ipv6-allrouters",
    "ipv6-allhosts",
})

# Generic Kubernetes/system component names. A certificate CN or a hosts file
# can mention them, but replacing them only wrecks readability.
SYSTEM_HOSTS = frozenset("""
kube-apiserver kube-controller-manager kube-scheduler kube-proxy kubelet etcd
kube-ca front-proxy-client front-proxy-ca kube-etcd kube-etcd-client-ca
kube-apiserver-client-ca kube-apiserver-kubelet-client kubernetes
kubernetes.default kubernetes.default.svc cluster-admin admin
""".split())

# Accounts that are not identifying; obfuscating them only destroys context.
# The collector also filters local accounts by UID, this is the backstop for
# accounts harvested from logs.
SYSTEM_USERS = frozenset("""
root daemon bin sys sync games man lp mail news uucp proxy www-data backup
list irc gnats nobody nfsnobody systemd systemd-network systemd-resolve
systemd-timesync messagebus syslog _apt dbus sshd ntp polkitd utmp kmem tty
disk floppy dialout audio video cdrom sudo shadow utempter at kube etcd docker
containerd rancher rke2 k3s kubernetes kubelet node admin administrator user
test guest
nscd chrony chronyd dhcpcd sssd rpc rpcuser rpcbind ntpsec gdm colord rtkit
geoclue avahi saslauth tss uuidd systemd-coredump systemd-journal-remote
systemd-oom systemd-networkd dnsmasq haproxy nginx wwwrun tomcat postgres
mysql mariadb redis mongodb elasticsearch logstash kibana filebeat metricbeat
packetbeat heartbeat auditbeat ossec
""".split())

UID_FLOOR = 1000
UID_CEIL = 65535

# Systemd unit types: never a hostname suffix and never an email TLD.
UNIT_TYPES = frozenset("""
service socket target mount timer slice scope device path automount swap
""".split())

# Last labels accepted for an email address. Best effort: an address under an
# unusual TLD is left alone rather than guessed at.
EMAIL_TLDS = frozenset("""
com net org edu gov mil int io co ai app dev ops cloud tech info biz name
pro mobi asia tel travel jobs cat coop museum aero
uk de fr jp cn au ca us ru in br it nl se ch es pl no fi dk be at cz nz za
kr tw hk sg ie pt gr tr mx ar cl
local internal corp lan home intra private
""".split())

# Cipher/algorithm locals such as "aes128-gcm@openssh.com" are not people,
# and neither are SSH key types, KEX names or mailing lists.
CIPHER_RE = re.compile(
    r"(?i)^(?:3des|aes|aria|camellia|chacha|curve|des|diffie|ecdh|ecdsa"
    r"|ed25519|hmac|md5|rsa|sntrup|sha|sk-ssh|ssh|umac|webauthn)"
    r"[0-9_-]")
LIST_LOCAL_RE = re.compile(r"(?i)^(?:.*-(?:devel|owner|request|bounces)|"
                           r"mailer-daemon|no-?reply|postmaster)$")
# Public mailing list / package archive domains are not personal addresses.
ALGO_DOMAINS = frozenset({
    "openssh.com", "openssh.org", "libssh.org", "libssh2.org", "ssh.com",
    "lists.linux.dev", "lists.linux-foundation.org", "vger.kernel.org",
})
USER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.-]{2,31}$")
LABEL_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$")

_OCTET = r"(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])"
_H = r"[0-9A-Fa-f]"

# Full IPv6, alternatives ordered longest-first. Requires either eight groups
# or a "::", so timestamps like 12:34:56 and MAC addresses do not match.
IPV6_BODY = "|".join((
    r"(?:%s{1,4}:){7}%s{1,4}" % (_H, _H),
    r"(?:%s{1,4}:){1,7}:" % _H,
    r"(?:%s{1,4}:){1,6}:%s{1,4}" % (_H, _H),
    r"(?:%s{1,4}:){1,5}(?::%s{1,4}){1,2}" % (_H, _H),
    r"(?:%s{1,4}:){1,4}(?::%s{1,4}){1,3}" % (_H, _H),
    r"(?:%s{1,4}:){1,3}(?::%s{1,4}){1,4}" % (_H, _H),
    r"(?:%s{1,4}:){1,2}(?::%s{1,4}){1,5}" % (_H, _H),
    r"%s{1,4}:(?::%s{1,4}){1,6}" % (_H, _H),
    r":(?:(?::%s{1,4}){1,7}|:)" % _H,
))

_MID = r"(?:_MACHINE_ID|MACHINE_ID|machine-id|machine_id|BOOT_ID|boot-id|boot_id)"

PATTERNS = (
    # MAC before IPv6: a six group colon hex run is ambiguous otherwise.
    ("mac",
     r"(?<![0-9A-Fa-f:])(?:%s{2}:){5}%s{2}(?![0-9A-Fa-f:])" % (_H, _H)
     + r"|(?<![0-9A-Fa-f-])(?:%s{2}-){5}%s{2}(?![0-9A-Fa-f-])" % (_H, _H)
     + r"|(?<![0-9A-Fa-f.])%s{4}(?:\.%s{4}){2}(?![0-9A-Fa-f.])" % (_H, _H)),
    # Brackets are deliberately not in the boundary classes: "[fd00::1]:6443"
    # is the common URL form and the address inside must still be replaced,
    # leaving the brackets and the port in place.
    ("ipv6",
     r"(?<![0-9A-Fa-f:.])(?:" + IPV6_BODY + r")(?![0-9A-Fa-f:.])"),
    ("ipv4",
     r"(?<![0-9A-Za-z.])" + _OCTET + r"(?:\." + _OCTET + r"){3}"
     r"(?![0-9A-Za-z.])"),
    ("machineid", _MID + r"\s*[=:]\s*[0-9a-f]{32}"),
    # Candidates; Engine.email_accepts() rejects unit names, cipher locals and
    # dotted version strings before anything is replaced.
    ("email",
     r"(?<![0-9A-Za-z._%+-])[0-9A-Za-z._%+-]+@[0-9A-Za-z-]+"
     r"(?:\.[0-9A-Za-z-]+)+(?![0-9A-Za-z._-])"),
)

UID_CTX = re.compile(
    r"(?P<ctx>\b(?:uid|auid|euid|_UID|_AUDIT_ID|_SYSTEMD_UID)\s*[=:]\s*)"
    r"(?P<val>[0-9]{1,5})\b")
MID_CTX = re.compile(
    r"(?P<ctx>" + _MID + r"\s*[=:]\s*)"
    r"(?P<val>[0-9a-f]{32})")

# Group-name-free version for embedding in the combined alternation.
UID_CTX_EMBED = (r"\b(?:uid|auid|euid|_UID|_AUDIT_ID|_SYSTEMD_UID)\s*[=:]\s*"
                 r"[0-9]{1,5}\b")

AUDIT_ACCT_RE = re.compile(r'acct="([^"]+)"')
JOURNAL_USER_RE = re.compile(r"\bUSER=([A-Za-z_][A-Za-z0-9_.-]*)")
PASSWD_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_.-]*):[^:]*:(\d+):", re.M)
NAME_FIELD_RE = re.compile(r"^Name:\s+(\S+)")
CERT_CN_RE = re.compile(r"\bCN\s*=\s*([^,\n]+)")
CERT_DNS_RE = re.compile(r"DNS:([A-Za-z0-9*._-]+)")

# Bounded set of paths to harvest the known set from. Deliberately not a full
# walk: harvesting must not cost a second pass over the tree. Both the normal
# layout (root/<archive>/systeminfo) and standalone --obfuscate-dir, where the
# root is the collection itself, are covered.
HARVEST_GLOBS = (
    "kubectl/nodes", "*/kubectl/nodes",
    "kubectl/nodes.json", "*/kubectl/nodes.json",
    "kubectl/nodesdescribe", "*/kubectl/nodesdescribe",
    "systeminfo/hostname", "*/systeminfo/hostname",
    "systeminfo/hostnamefqdn", "*/systeminfo/hostnamefqdn",
    "systeminfo/etchosts", "*/systeminfo/etchosts",
    "systeminfo/etcresolvconf", "*/systeminfo/etcresolvconf",
    "systeminfo/systemd-resolved", "*/systeminfo/systemd-resolved",
    "systeminfo/ps", "*/systeminfo/ps",
    "systemlogs/audit*", "*/systemlogs/audit*",
    "systemlogs/messages", "*/systemlogs/messages",
    "systemlogs/syslog", "*/systemlogs/syslog",
    "systemlogs/secure", "*/systemlogs/secure",
    "systemlogs/auth.log", "*/systemlogs/auth.log",
    "certs/*", "*/certs/*", "*/certs/*/*",
    "tmpcerts/*", "*/tmpcerts/*",
    "kubeadm/pki/*/*", "*/kubeadm/pki/*/*",
)
HARVEST_READ_LIMIT = 8 << 20
HARVEST_CERT_LIMIT = 256 << 10
HARVEST_NODE_LIMIT = 5000

# Files whose contents are version/package/system metadata. They contain
# dotted version strings that look like IPv4 addresses, so the IPv4 rule is
# skipped there. No identifying address lives in these files.
REFERENCE_BASES = frozenset("""
osrelease uname lsmod cpuinfo lscpu sysctla systemd-units
systemd-unit-files service-statusall
""".split())


class Engine:
    def __init__(self, key):
        self.key = key
        self.maps = {c: {} for c in CATS}
        self.fakes = {c: set() for c in CATS}
        self.all_fakes = set()
        self.all_origs = set()
        self.known_tokens = []
        self.known_suffixes = set()
        self.users = set()
        self._perm_cache = {}
        self._uid_perm = None
        self._rx = None
        self._name_rx = None
        self._rxs = {}
        self._handlers = {}
        # Per-match memoisation: logs repeat the same few hundred tokens
        # millions of times, so a (kind, raw) -> output cache removes almost
        # all of the per-match Python overhead.
        self._memo = {}
        self._memo_max = 250000
        # Bytes view of every fake we have produced, so the common case in
        # both the transform and the verify pass is a single set lookup with
        # no decode.
        self._fake_bytes = set()
        self._vmemo = {}
        self.stats = {"files": 0, "bytes": 0, "skipped": [], "renamed": 0,
                      "tokens": 0, "leaks": [], "leak_count": 0,
                      "resumed": 0}

    # -- key derivation ----------------------------------------------------
    def _h(self, domain, n=0):
        msg = ("%s\x00%d" % (domain, n)).encode()
        return hmac.new(self.key, msg, hashlib.sha256).digest()

    def _hex(self, domain, length, n=0):
        return binascii.hexlify(self._h(domain, n)).decode()[:length]

    def _perm(self, pos, n=0):
        cache_key = (pos, n)
        if cache_key not in self._perm_cache:
            vals = list(range(256))
            order = sorted(vals, key=lambda v: self._h("ipv4:%d:%d:%d"
                                                       % (pos, v, n)))
            self._perm_cache[cache_key] = {v: order[i] for i, v in enumerate(vals)}
        return self._perm_cache[cache_key]

    def _uid_map(self):
        if self._uid_perm is None:
            vals = list(range(UID_FLOOR, UID_CEIL + 1))
            order = sorted(vals, key=lambda v: self._h("uid:%d" % v))
            self._uid_perm = {v: order[i] for i, v in enumerate(vals)}
        return self._uid_perm

    # -- known set ---------------------------------------------------------
    def add_known_host(self, host):
        host = (host or "").strip().strip("\"'").strip().strip(".")
        if not host or any(ch.isspace() for ch in host):
            return
        low = host.lower()
        if low.startswith("*."):
            low = low[2:].lstrip(".")
        if not low or low in NEVER_MAP or low in SYSTEM_HOSTS:
            return
        if "." not in low:
            if LABEL_RE.match(low):
                self.add_known_token(low)
            return
        labels = low.split(".")
        if len(labels) < 2 or labels[-1] in UNIT_TYPES:
            return
        if any(not LABEL_RE.match(p) for p in labels):
            return
        # The full name and every parent suffix down to two labels. The bare
        # TLD is deliberately not added: matching every *.com would be worse
        # than the heuristic this replaces.
        for i in range(len(labels) - 1):
            suffix = ".".join(labels[i:])
            if suffix in SYSTEM_HOSTS or suffix in NEVER_MAP:
                continue
            self.known_suffixes.add(suffix)

    def add_node(self, name):
        """A node name: also learn its short label when it is an FQDN."""
        name = (name or "").strip().strip(".")
        if not name:
            return
        self.add_known_host(name)
        if "." in name:
            first = name.split(".")[0].lower()
            if LABEL_RE.match(first) and first not in SYSTEM_HOSTS \
                    and first not in NEVER_MAP:
                self.add_known_token(first)

    def add_known_token(self, token):
        token = (token or "").strip()
        if not token or any(ch.isspace() for ch in token):
            return
        low = token.lower()
        if len(low) < 3 or low in self.all_fakes:
            return
        if low in NEVER_MAP or low in SYSTEM_HOSTS:
            return
        if low not in self.known_tokens:
            self.known_tokens.append(low)

    def add_user(self, name):
        name = (name or "").strip().strip("\"'")
        if not name or name in self.all_fakes:
            return
        low = name.lower()
        if low in SYSTEM_USERS or low in NEVER_MAP:
            return
        if not USER_RE.match(name):
            return
        if CIPHER_RE.match(name):
            return
        self.users.add(name)

    # -- regex -------------------------------------------------------------
    def build_rx(self):
        """Content regexes for the two profiles plus a looser rename variant.

        In file content a hyphen or dot is part of an identifier, so
        "node1" must not match inside "node1-2026" or "node1.prod". In a path
        component those are separators, so the rename pass uses boundaries
        that only exclude alphanumerics.
        """
        self._handlers = {name: getattr(self, "_h_" + name)
                          for name, _pat in PATTERNS}
        self._handlers["host"] = self._h_host
        self._handlers["token"] = self._h_token
        self._handlers["user"] = self._h_user
        self._handlers["uidctx"] = self._h_uidctx
        self._rxs = {
            "full": self._compile("full", name_mode=False),
            "reference": self._compile("reference", name_mode=False),
        }
        self._rx = self._rxs["full"]
        self._name_rx = self._compile("full", name_mode=True)
        return self._rx

    @staticmethod
    def _loosen(pat):
        return (pat.replace(r"(?<![0-9A-Za-z.])", r"(?<![0-9A-Za-z])")
                   .replace(r"(?![0-9A-Za-z.])", r"(?![0-9A-Za-z])")
                   .replace(r"(?<![0-9A-Za-z-])", r"(?<![0-9A-Za-z])")
                   .replace(r"(?![0-9A-Za-z-])", r"(?![0-9A-Za-z])")
                   .replace(r"(?<![0-9A-Fa-f])", r"(?<![0-9A-Fa-z])")
                   .replace(r"(?![0-9A-Fa-f])", r"(?![0-9A-Fa-z])"))

    def _host_pattern(self, name_mode=False):
        suffixes = [s for s in self.known_suffixes if s not in NEVER_MAP]
        if not suffixes:
            return None
        alt = "|".join(re.escape(s) for s in
                       sorted(suffixes, key=len, reverse=True))
        label = r"[0-9A-Za-z](?:[0-9A-Za-z-]*[0-9A-Za-z])?"
        if name_mode:
            lead = r"(?<![0-9A-Za-z])"
            tail = r"(?![0-9A-Za-z])"
        else:
            lead = r"(?<![0-9A-Za-z.])"
            # Reject a partial host such as "example.com" in
            # "example.com.evil", while still allowing a trailing DNS dot.
            tail = r"(?![0-9A-Za-z-])(?!\.[0-9A-Za-z])"
        return lead + r"(?:" + label + r"\.)*(?:" + alt + r")" + tail

    def _compile(self, profile, name_mode=False):
        pats = []
        for name, pat in PATTERNS:
            if profile == "reference" and name == "ipv4":
                continue
            pats.append((name, self._loosen(pat) if name_mode else pat))
        host = self._host_pattern(name_mode)
        if host:
            pats.append(("host", host))
        if self.known_tokens:
            escaped = "|".join(re.escape(t) for t in
                               sorted(self.known_tokens, key=len, reverse=True))
            # Alphanumeric-only boundaries: a node name is nearly always the
            # suffix of a longer hyphenated or underscored token in logs and
            # in /var/log/pods paths. URL-encoded separators such as the
            # "%3D" in fieldSelector=hostname%3Dnode1 put an alphanumeric
            # character directly before the token, so accept them explicitly.
            pats.append(("token",
                         r"(?:(?<=%[0-9A-Fa-f]{2})|(?<![0-9A-Za-z]))"
                         r"(?:" + escaped + r")(?![0-9A-Za-z])"))
        if self.users:
            escaped = "|".join(re.escape(u) for u in
                               sorted(self.users, key=len, reverse=True))
            # Strict boundaries for usernames, and "/" is excluded on the left
            # except after "/home/". Without that, an account named "dev"
            # would rewrite every /dev/... path in the collection. A dot is
            # allowed on the right because usernames commonly end a sentence
            # ("New session 23 of user ec2-user.").
            pats.append(("user",
                         r"(?<![0-9A-Za-z._/-])(?:%s)(?![0-9A-Za-z_-])" % escaped
                         + r"|(?<=/home/)(?:%s)(?![0-9A-Za-z_-])" % escaped))
        pats.append(("uidctx", UID_CTX_EMBED))
        return re.compile(b"|".join(
            b"(?P<%s>%s)" % (name.encode(), pat.encode()) for name, pat in pats))

    def profile_for(self, rel):
        """Reference files contain versions, not addresses."""
        norm = rel.replace(os.sep, "/")
        parts = norm.split("/")
        base = parts[-1]
        if base == "versions":
            return "reference"
        if len(parts) >= 2 and parts[-2] == "systeminfo":
            if base in REFERENCE_BASES or base.startswith("packages-"):
                return "reference"
        return "full"

    # -- classification ----------------------------------------------------
    def host_ok(self, text):
        low = text.lower()
        if low in NEVER_MAP or low in SYSTEM_HOSTS:
            return False
        return all(LABEL_RE.match(p) for p in low.split("."))

    def email_accepts(self, text):
        local, sep, domain = text.partition("@")
        if not sep or not local:
            return False
        labels = domain.lower().strip(".").split(".")
        if len(labels) < 2:
            return False
        if labels[-1] in UNIT_TYPES or labels[-1] not in EMAIL_TLDS:
            return False
        if any(not LABEL_RE.match(p) for p in labels):
            return False
        if CIPHER_RE.match(local) or LIST_LOCAL_RE.match(local):
            return False
        if labels[0] in ("lists", "list", "mailman", "groups"):
            return False
        if domain.lower().strip(".") in ALGO_DOMAINS:
            return False
        if local.lower() in SYSTEM_USERS:
            return False
        return local.lower() not in ("unknown", "unknown-user")

    # -- mapping -----------------------------------------------------------
    def _note_fake(self, value):
        self.all_fakes.add(value)
        self._fake_bytes.add(value.encode("latin-1", "replace"))

    def _record(self, cat, orig, fake):
        self.maps[cat][orig] = fake
        self.fakes[cat].add(fake)
        self.all_origs.add(orig)
        self._note_fake(fake)
        self.stats["tokens"] += 1
        return fake

    def _fresh(self, cat, orig, make):
        """Derive a fake that differs from orig and is not already in use."""
        for n in range(256):
            cand = make(n)
            if cand != orig and cand not in self.all_fakes \
                    and cand not in self.all_origs:
                return cand
        raise RuntimeError("could not derive a unique token for %s" % cat)

    def map_ipv4(self, raw):
        if raw in IPV4_KEEP:
            return raw
        if raw in self.maps["ipv4"]:
            return self.maps["ipv4"][raw]
        octets = [int(x) for x in raw.split(".")]

        def make(n):
            return ".".join(str(self._perm(i, n)[octets[i]]) for i in range(4))

        return self._record("ipv4", raw, self._fresh("ipv4", raw, make))

    def map_ipv6(self, raw):
        if raw in IPV6_KEEP:
            return raw
        if raw in self.maps["ipv6"]:
            return self.maps["ipv6"][raw]
        try:
            packed = ipaddress.IPv6Address(raw).packed
        except ValueError:
            return raw
        prefix, iid = packed[:8], packed[8:]

        def make(n):
            fp = b"\xfd" + self._h("v6p:%s" % prefix.hex(), n)[:7]
            fi = self._h("v6i:%s" % iid.hex(), n)[:8]
            return str(ipaddress.IPv6Address(fp + fi))

        return self._record("ipv6", raw, self._fresh("ipv6", raw, make))

    def map_mac(self, raw):
        hexonly = re.sub(r"[^0-9A-Fa-f]", "", raw)
        if len(hexonly) != 12:
            return raw
        low = hexonly.lower()
        if low not in self.maps["mac"]:
            def make(n):
                return self._h("mac:%s" % low, n).hex()[:12]
            self._record("mac", low, self._fresh("mac", low, make))
        fake_hex = self.maps["mac"][low]
        # Re-render in the input's own style so the log keeps its shape, and
        # register every rendering so a re-run recognises it as ours.
        sep = ":" if ":" in raw else ("-" if "-" in raw else ".")
        group = 2 if sep in ":-" else 4
        digits = fake_hex.upper() if raw.upper() == raw and raw != raw.lower() \
            else fake_hex
        out = sep.join(digits[i:i + group] for i in range(0, 12, group))
        self._note_fake(out)
        return out

    def map_machineid(self, raw):
        if raw in self.maps["machineid"]:
            return self.maps["machineid"][raw]

        def make(n):
            return self._hex("machineid:%s" % raw, 32, n)

        return self._record("machineid", raw,
                            self._fresh("machineid", raw, make))

    def map_label(self, label):
        low = label.lower()
        if low in self.maps["hostlabel"]:
            return self.maps["hostlabel"][low]

        def make(n):
            return "h" + self._hex("label:%s" % low, 8, n)

        return self._record("hostlabel", low,
                            self._fresh("hostlabel", low, make))

    def map_host(self, raw):
        low = raw.lower()
        if low in self.maps["host"]:
            return self.maps["host"][low]
        fake = ".".join(self.map_label(p) for p in low.split("."))
        self.maps["host"][low] = fake
        self._note_fake(fake)
        self.stats["tokens"] += 1
        return fake

    def map_user(self, name):
        if name in self.maps["user"]:
            return self.maps["user"][name]

        def make(n):
            return "u" + self._hex("user:%s" % name, 6, n)

        return self._record("user", name, self._fresh("user", name, make))

    def map_uid(self, value):
        if value in self.maps["uid"]:
            return self.maps["uid"][value]
        num = int(value)
        if num < UID_FLOOR or num > UID_CEIL:
            return value

        def make(n):
            if n == 0:
                return str(self._uid_map()[num])
            span = UID_CEIL - UID_FLOOR
            return str(UID_FLOOR + int(self._hex("uid:%d" % num, 8, n), 16)
                       % span)

        return self._record("uid", value, self._fresh("uid", value, make))

    def map_email(self, raw):
        if raw in self.maps["email"]:
            return self.maps["email"][raw]
        local, _, domain = raw.partition("@")
        fake = "%s@%s" % (self.map_user(local),
                          ".".join(self.map_label(p)
                                   for p in domain.lower().strip(".").split(".")))
        self.maps["email"][raw] = fake
        self._note_fake(fake)
        self.stats["tokens"] += 1
        return fake

    def map_token(self, raw):
        low = raw.lower()
        if low in self.maps["token"]:
            return self.maps["token"][low]

        def make(n):
            return "t" + self._hex("token:%s" % low, 8, n)

        return self._record("token", low, self._fresh("token", low, make))

    # -- per kind handlers -------------------------------------------------
    def _h_mac(self, t):
        return self.map_mac(t)

    def _h_ipv6(self, t):
        return self.map_ipv6(t)

    def _h_ipv4(self, t):
        return self.map_ipv4(t)

    def _h_machineid(self, t):
        m = MID_CTX.match(t)
        if not m or m.group("val") in self.all_fakes:
            return t
        return m.group("ctx") + self.map_machineid(m.group("val"))

    def _h_email(self, t):
        if not self.email_accepts(t):
            return t
        return self.map_email(t)

    def _h_host(self, t):
        if not self.host_ok(t):
            return t
        return self.map_host(t)

    def _h_token(self, t):
        return self.map_token(t)

    def _h_user(self, t):
        return self.map_user(t)

    def _h_uidctx(self, t):
        m = UID_CTX.match(t)
        if not m or int(m.group("val")) < UID_FLOOR \
                or m.group("val") in self.all_fakes:
            return t
        return m.group("ctx") + self.map_uid(m.group("val"))

    # -- transform ---------------------------------------------------------
    def sub_bytes(self, buf, cut, rx=None):
        """Replace matches that start before `cut`.

        Returns (output, consumed, n_matches). Everything from `consumed`
        onwards is carried into the next iteration, so a token spanning a
        chunk boundary is handled exactly once and never truncated.
        """
        rx = rx or self._rx
        parts = []
        pos = 0
        consumed = cut
        n_matches = 0
        memo = self._memo
        memo_max = self._memo_max
        fake_bytes = self._fake_bytes
        for m in rx.finditer(buf):
            if m.start() >= cut:
                break
            kind = m.lastgroup
            if kind is None:
                continue
            raw = m.group(0)
            n_matches += 1
            key = (kind, raw)
            out = memo.get(key)
            if out is None:
                if raw in fake_bytes:
                    # Already one of our outputs: keeps a re-run idempotent
                    # even when the state file is missing.
                    out = raw
                else:
                    try:
                        text = raw.decode("ascii")
                    except UnicodeDecodeError:
                        continue
                    out = self._handlers[kind](text).encode("latin-1")
                if len(memo) < memo_max:
                    memo[key] = out
            if m.start() > pos:
                parts.append(buf[pos:m.start()])
            parts.append(out)
            pos = m.end()
            if pos > consumed:
                consumed = pos
        if pos < consumed:
            parts.append(buf[pos:consumed])
        return b"".join(parts), consumed, n_matches

    # -- verification ------------------------------------------------------
    def verify_prefix(self, buf, cut, rx=None):
        """Verify matches that start before `cut`.

        Mirrors sub_bytes' carry semantics: a match is consumed whole and
        anything starting at or after `cut` is left for the next call.
        """
        rx = rx or self._rx
        leaks = []
        consumed = cut
        fake_bytes = self._fake_bytes
        vmemo = self._vmemo
        for m in rx.finditer(buf):
            if m.start() >= cut:
                break
            kind = m.lastgroup
            if kind is None:
                continue
            raw = m.group(0)
            if m.end() > consumed:
                consumed = m.end()
            # Fast path: almost everything in the output is one of our own
            # fakes, and that is a single bytes set lookup with no decode.
            if raw in fake_bytes:
                continue
            key = (kind, raw)
            if vmemo.get(key):
                continue
            try:
                text = raw.decode("ascii")
            except UnicodeDecodeError:
                continue
            if text in self.all_fakes:
                vmemo[key] = True
                continue
            if kind == "ipv4" and text in IPV4_KEEP:
                vmemo[key] = True
                continue
            if kind == "ipv6" and text in IPV6_KEEP:
                vmemo[key] = True
                continue
            if kind == "host" and not self.host_ok(text):
                vmemo[key] = True
                continue
            if kind == "email" and not self.email_accepts(text):
                vmemo[key] = True
                continue
            # Context-anchored kinds match "ctx+value", so the fake-set check
            # has to be made against the extracted value, not the whole match.
            if kind == "machineid":
                mm = MID_CTX.match(text)
                if not mm or mm.group("val") in self.all_fakes:
                    vmemo[key] = True
                    continue
            if kind == "uidctx":
                mm = UID_CTX.match(text)
                if not mm or int(mm.group("val")) < UID_FLOOR \
                        or mm.group("val") in self.all_fakes:
                    vmemo[key] = True
                    continue
            leaks.append((kind, text))
        return leaks, consumed

    def verify_bytes(self, buf, rx=None):
        return self.verify_prefix(buf, len(buf), rx)[0]

    def _record_leaks(self, leaks, where):
        for kind, text in leaks:
            self.stats["leak_count"] += 1
            if len(self.stats["leaks"]) < 40:
                self.stats["leaks"].append((where, kind, text))

    def _note_leaks(self, data, where, rx=None):
        self._record_leaks(self.verify_bytes(data, rx), where)

    # -- file processing ---------------------------------------------------
    @staticmethod
    def _compressed_kind(head):
        """Recognise gzip/bzip2/xz by magic, not by file name."""
        if head.startswith(b"\x1f\x8b"):
            return "gzip"
        if head.startswith(b"BZh") and len(head) > 3 \
                and head[3:4].isdigit():
            return "bz2"
        if head.startswith(b"\xfd7zXZ\x00"):
            return "xz"
        return None

    @staticmethod
    def _open_decompressor(kind, fh):
        if kind == "gzip":
            return gzip.GzipFile(fileobj=fh, mode="rb")
        if kind == "bz2":
            return bz2.BZ2File(fh, "rb")
        if lzma is None:
            raise OSError("lzma module unavailable")
        return lzma.LZMAFile(fh, "rb")

    @staticmethod
    def _open_compressor(kind, fh):
        """Recompress with no file name or timestamp in the header.

        The original header must not be copied: gzip stores the source file
        name and mtime, either of which can carry a hostname.
        """
        if kind == "gzip":
            return gzip.GzipFile(fileobj=fh, mode="wb", mtime=0)
        if kind == "bz2":
            return bz2.BZ2File(fh, "wb")
        return lzma.LZMAFile(fh, "wb")

    def _obfuscate_stream(self, reader, out, first, rx, rel):
        buf = first
        vbuf = b""
        while True:
            chunk = reader.read(CHUNK)
            if not chunk:
                break
            buf += chunk
            if len(buf) <= OVERLAP:
                continue
            cut = len(buf) - OVERLAP
            data, consumed, _n = self.sub_bytes(buf, cut, rx)
            out.write(data)
            vbuf += data
            if len(vbuf) > OVERLAP:
                vcut = len(vbuf) - OVERLAP
                leaks, vconsumed = self.verify_prefix(vbuf, vcut, rx)
                self._record_leaks(leaks, rel)
                vbuf = vbuf[vconsumed:]
            self.stats["bytes"] += len(data)
            buf = buf[consumed:]
        data, _, _n = self.sub_bytes(buf, len(buf), rx)
        out.write(data)
        vbuf += data
        leaks, _ = self.verify_prefix(vbuf, len(vbuf), rx)
        self._record_leaks(leaks, rel)
        self.stats["bytes"] += len(data)

    def process_file(self, path, rel, processed, max_size=0):
        try:
            st = os.lstat(path)
        except OSError as exc:
            self.stats["skipped"].append((rel, "stat failed: %s" % exc))
            return
        if stat.S_ISLNK(st.st_mode):
            self.stats["skipped"].append((rel, "symlink"))
            return
        if not stat.S_ISREG(st.st_mode):
            self.stats["skipped"].append((rel, "not a regular file"))
            return
        if max_size and st.st_size > max_size:
            self.stats["skipped"].append(
                (rel, "larger than %d bytes" % max_size))
            return

        rx = self._rxs[self.profile_for(rel)]
        try:
            src = open(path, "rb")
        except OSError as exc:
            self.stats["skipped"].append((rel, "open failed: %s" % exc))
            return

        reader = src
        kind = None
        try:
            head = src.read(CHUNK)
            kind = self._compressed_kind(head)
            if kind:
                # Compressed logs were skipped in the past, which silently
                # shipped their contents un-obfuscated. Stream through the
                # codec instead and verify the decompressed bytes.
                src.seek(0)
                reader = self._open_decompressor(kind, src)
                head = reader.read(CHUNK)
            elif b"\x00" in head:
                self.stats["skipped"].append((rel, "binary"))
                return
        except READ_ERRORS as exc:
            self.stats["skipped"].append(
                (rel, "corrupt %s: %s" % (kind or "input", exc)))
            return
        finally:
            if reader is not src:
                try:
                    reader.close()
                except (OSError, ValueError):
                    pass
            src.close()

        # The handle above was only used to sniff the format. Reopen and
        # stream so the full body is processed exactly once.
        try:
            src = open(path, "rb")
        except OSError as exc:
            self.stats["skipped"].append((rel, "open failed: %s" % exc))
            return
        reader = src
        try:
            if kind:
                reader = self._open_decompressor(kind, src)
                first = reader.read(CHUNK)
            else:
                first = src.read(CHUNK)
        except READ_ERRORS as exc:
            if reader is not src:
                reader.close()
            src.close()
            self.stats["skipped"].append(
                (rel, "corrupt %s: %s" % (kind or "input", exc)))
            return

        tmp_fd, tmp_path = tempfile.mkstemp(
            dir=os.path.dirname(path) or ".", prefix=".obf-")
        try:
            with os.fdopen(tmp_fd, "wb") as raw_out:
                out = self._open_compressor(kind, raw_out) if kind else raw_out
                try:
                    self._obfuscate_stream(reader, out, first, rx, rel)
                finally:
                    if out is not raw_out:
                        out.close()
            os.chmod(tmp_path, stat.S_IMODE(st.st_mode))
            try:
                os.chown(tmp_path, st.st_uid, st.st_gid)
            except OSError:
                pass
            os.utime(tmp_path, ns=(st.st_atime_ns, st.st_mtime_ns))
            os.replace(tmp_path, path)
        except READ_ERRORS as exc:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            self.stats["skipped"].append(
                (rel, "read failed: %s" % exc))
            return
        except OSError as exc:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            self.stats["skipped"].append((rel, "write failed: %s" % exc))
            return
        finally:
            if reader is not src:
                try:
                    reader.close()
                except (OSError, ValueError):
                    pass
            src.close()
        self.stats["files"] += 1
        # Record the *output* stat: size changes after obfuscation, so
        # recording the input stat would mean nothing ever resumes.
        try:
            out_st = os.stat(path)
            processed[rel] = [out_st.st_size, out_st.st_mtime_ns]
        except OSError:
            pass

    # -- path renaming -----------------------------------------------------
    def rename_tree(self, root):
        """Rename path components that embed identifiers.

        Returns {(original_parent, old_name): new_name} so the caller can
        translate its resume state: the recorded paths predate the renames.
        """
        renames = {}
        entries = []
        for dirpath, dirnames, filenames in os.walk(root, topdown=False):
            for name in filenames + dirnames:
                entries.append(os.path.join(dirpath, name))
        for path in entries:
            parent, name = os.path.split(path)
            data = name.encode("utf-8", "surrogateescape")
            new_data, _, _n = self.sub_bytes(data, len(data), self._name_rx)
            if new_data == data:
                continue
            self._note_leaks(new_data, "name:" + name, self._name_rx)
            try:
                new_name = new_data.decode("utf-8", "surrogateescape")
            except UnicodeDecodeError:
                continue
            target = os.path.join(parent, new_name)
            n = 1
            base, ext = os.path.splitext(new_name)
            while os.path.lexists(target):
                target = os.path.join(parent, "%s-%d%s" % (base, n, ext))
                n += 1
            try:
                os.rename(path, target)
            except OSError as exc:
                self.stats["skipped"].append(
                    (name, "rename failed: %s" % exc))
                continue
            self.stats["renamed"] += 1
            renames[(parent, name)] = os.path.basename(target)
        return renames

    @staticmethod
    def translate_paths(processed, renames, root):
        """Re-key resume state after renames, using pre-rename parents."""
        if not renames:
            return processed
        out = {}
        for rel, value in processed.items():
            parts = rel.split(os.sep)
            parent = root
            new_parts = []
            for comp in parts:
                new_parts.append(renames.get((parent, comp), comp))
                parent = os.path.join(parent, comp)
            out[os.sep.join(new_parts)] = value
        return out

    # -- persistence -------------------------------------------------------
    def to_map(self, processed):
        return {
            "version": VERSION,
            "key": binascii.hexlify(self.key).decode(),
            "created": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "maps": {c: self.maps[c] for c in CATS if self.maps[c]},
            "processed": processed,
        }

    def load_map(self, data):
        if data.get("version") != VERSION:
            raise ValueError("map version %r is not %d"
                             % (data.get("version"), VERSION))
        for cat, mapping in (data.get("maps") or {}).items():
            if cat not in self.maps:
                continue
            for orig, fake in mapping.items():
                self.maps[cat][orig] = fake
                self.fakes[cat].add(fake)
                self._note_fake(fake)
                self.all_origs.add(orig)
        return data.get("processed") or {}


# ---------------------------------------------------------------------------
# Harvesting
# ---------------------------------------------------------------------------
def _read_lines(path, limit=HARVEST_READ_LIMIT):
    total = 0
    with open(path, "r", errors="replace") as fh:
        for line in fh:
            total += len(line)
            if total > limit:
                break
            yield line


def harvest(engine, root):
    """Populate the known set from a bounded set of already collected files."""
    for pattern in HARVEST_GLOBS:
        for path in glob.glob(os.path.join(root, pattern)):
            if not os.path.isfile(path):
                continue
            base = os.path.basename(path)
            try:
                if base in ("nodes", "nodes.json", "nodesdescribe"):
                    _harvest_nodes(engine, path, base)
                elif base in ("hostname", "hostnamefqdn"):
                    for line in _read_lines(path):
                        engine.add_node(line.strip())
                elif base == "etchosts":
                    _harvest_hosts_file(engine, path)
                elif base in ("etcresolvconf", "systemd-resolved"):
                    _harvest_resolv(engine, path)
                elif base == "ps":
                    _harvest_ps(engine, path)
                elif base.startswith(("audit", "messages", "syslog",
                                      "secure", "auth.log")):
                    _harvest_logs(engine, path)
                elif "/certs/" in path or "/pki/" in path \
                        or "/tmpcerts/" in path:
                    _harvest_cert(engine, path)
            except (OSError, ValueError):
                continue


def _harvest_nodes(engine, path, base):
    if base.endswith(".json"):
        try:
            with open(path, "r", errors="replace") as fh:
                doc = json.load(fh)
        except (OSError, ValueError):
            return
        for item in (doc.get("items") or []) if isinstance(doc, dict) else []:
            name = ((item or {}).get("metadata") or {}).get("name")
            if name:
                engine.add_node(name)
        return
    if base == "nodesdescribe":
        for line in _read_lines(path):
            m = NAME_FIELD_RE.match(line)
            if m:
                engine.add_node(m.group(1))
        return
    for i, line in enumerate(_read_lines(path)):
        if i > HARVEST_NODE_LIMIT:
            break
        s = line.strip()
        if not s:
            continue
        if s.upper().startswith("NAME") or s.startswith(("W", "E", "error:",
                                                         "Error")):
            continue
        engine.add_node(s.split()[0])


def _harvest_hosts_file(engine, path):
    for line in _read_lines(path):
        s = line.split("#", 1)[0].strip()
        if not s:
            continue
        for name in s.split()[1:]:
            engine.add_known_host(name)


def _harvest_resolv(engine, path):
    for line in _read_lines(path):
        parts = line.split()
        if len(parts) >= 2 and parts[0].lower() in ("search", "domain"):
            for name in parts[1:]:
                engine.add_known_host(name)


def _harvest_ps(engine, path):
    for line in _read_lines(path):
        parts = line.split()
        if parts and parts[0].upper() not in ("USER", "UID"):
            engine.add_user(parts[0])


def _harvest_logs(engine, path):
    for line in _read_lines(path):
        uid = None
        m = re.search(r"\buid=(\d+)", line)
        if m:
            uid = int(m.group(1))
        if uid is not None and uid < UID_FLOOR:
            continue
        for m in AUDIT_ACCT_RE.finditer(line):
            engine.add_user(m.group(1))
        for m in JOURNAL_USER_RE.finditer(line):
            engine.add_user(m.group(1))


def _harvest_cert(engine, path):
    try:
        with open(path, "r", errors="replace") as fh:
            text = fh.read(HARVEST_CERT_LIMIT)
    except OSError:
        return
    for m in CERT_CN_RE.finditer(text):
        value = m.group(1).strip().strip("\"'")
        if value.lower().startswith("system:node:"):
            value = value.split(":", 2)[2]
        engine.add_known_host(value)
    for m in CERT_DNS_RE.finditer(text):
        engine.add_known_host(m.group(1))


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
def derive_key(seed):
    if seed is None:
        return os.urandom(32)
    if os.path.isfile(seed):
        with open(seed, "rb") as fh:
            raw = fh.read().strip()
    else:
        raw = seed.encode()
    try:
        raw = binascii.unhexlify(raw)
    except (binascii.Error, ValueError):
        pass
    return hashlib.sha256(raw).digest()


def main(argv=None):
    ap = argparse.ArgumentParser(description="Obfuscate a collected log tree.")
    ap.add_argument("--root", required=True)
    ap.add_argument("--map")
    ap.add_argument("--seed")
    ap.add_argument("--known-host", action="append", default=[])
    ap.add_argument("--known-token", action="append", default=[])
    ap.add_argument("--known-user", action="append", default=[])
    ap.add_argument("--allow-skipped", action="store_true")
    ap.add_argument("--no-rename", action="store_true")
    ap.add_argument("--max-file-size", type=int, default=0)
    args = ap.parse_args(argv)

    root = os.path.abspath(args.root)
    if not os.path.isdir(root):
        print("obfuscation: root %s is not a directory" % root, file=sys.stderr)
        return 3

    map_path = os.path.abspath(args.map) if args.map else \
        os.path.join(os.path.dirname(root), "obfuscation-map.json")
    if map_path == root or map_path.startswith(root + os.sep):
        print("obfuscation: refusing to write the map inside the tree "
              "being obfuscated (%s)" % map_path, file=sys.stderr)
        return 3

    engine = None
    processed = {}
    if map_path and os.path.isfile(map_path):
        try:
            with open(map_path, "r") as fh:
                data = json.load(fh)
            engine = Engine(binascii.unhexlify(data["key"]))
            processed = engine.load_map(data)
            if args.seed:
                print("obfuscation: existing map found, ignoring --seed so "
                      "the re-run stays consistent", file=sys.stderr)
        except (OSError, ValueError, KeyError) as exc:
            print("obfuscation: cannot reuse map %s (%s); starting fresh"
                  % (map_path, exc), file=sys.stderr)
            engine = None
            processed = {}
    if engine is None:
        engine = Engine(derive_key(args.seed))

    for host in args.known_host:
        engine.add_known_host(host)
    for token in args.known_token:
        engine.add_known_token(token)
    for user in args.known_user:
        engine.add_user(user)

    harvest(engine, root)
    engine.build_rx()

    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root)
            if rel in processed:
                try:
                    st = os.stat(full)
                except OSError:
                    continue
                if processed[rel] == [st.st_size, st.st_mtime_ns]:
                    engine.stats["resumed"] += 1
                    continue
            engine.process_file(full, rel, processed, args.max_file_size)

    if not args.no_rename:
        renames = engine.rename_tree(root)
        processed = engine.translate_paths(processed, renames, root)

    if map_path:
        tmp_fd, tmp_path = tempfile.mkstemp(
            dir=os.path.dirname(map_path) or ".", prefix=".map-")
        try:
            with os.fdopen(tmp_fd, "w") as fh:
                json.dump(engine.to_map(processed), fh, indent=1, sort_keys=True)
            os.chmod(tmp_path, 0o600)
            os.replace(tmp_path, map_path)
        except OSError as exc:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            print("obfuscation: could not write map: %s" % exc, file=sys.stderr)
            return 3

    st = engine.stats
    print("obfuscation: files=%d resumed=%d renamed=%d tokens=%d "
          "skipped=%d leaks=%d bytes=%d"
          % (st["files"], st["resumed"], st["renamed"], st["tokens"],
             len(st["skipped"]), st["leak_count"], st["bytes"]))

    for where, kind, text in st["leaks"]:
        print("obfuscation: LEAK %s in %s: %s" % (kind, where, text),
              file=sys.stderr)
    for rel, reason in st["skipped"]:
        print("obfuscation: skipped %s (%s)" % (rel, reason), file=sys.stderr)
    if map_path:
        print("obfuscation: map written to %s" % map_path, file=sys.stderr)

    if st["leak_count"]:
        print("obfuscation: verification FAILED (%d residual identifiers)"
              % st["leak_count"], file=sys.stderr)
        return 2
    if st["skipped"] and not args.allow_skipped:
        print("obfuscation: %d file(s) were not processed; re-run with "
              "--allow-skipped to accept that" % len(st["skipped"]),
              file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
  )
  status=$?

  # The engine's stdout is a counts-only summary, so it is safe to append to
  # the log that ends up inside the archive. Its stderr carries identifiers
  # (leak reports, skipped paths, the map location) and stays on the console.
  [ -n "$summary" ] && techo "$summary"
  return "$status"
}


cleanup() {

  rm -r -f "$TMPDIR_BASE" > /dev/null 2>&1
  if [ "$CHROOTED_DEBUG_POD" = "true" ]; then
    rm "/tmp/$(basename "$0")"
  fi

}

help() {

  echo "Rancher 2.x logs-collector
  Usage: rancher2_logs_collector.sh [ -d <directory> -s <days> -r <k8s distribution> -p -f -D -C -N ]

  All flags are optional

  -C    Collect cluster information only (k8s objects, pod logs via the kube-apiserver, Rancher CRDs).
        Run once on a single server/control plane node
  -N    Collect node information only (OS, container runtime, local logs, certificates, etcd).
        Run on every node. When neither -C nor -N is supplied, both are collected
  -c    Custom data-dir for RKE2 or K3s (ex: -c /opt/rke2)
  -d    Output directory for temporary storage and .tar.gz archive (ex: -d /var/tmp)
  -s    Start day of journald and docker log collection. Specify the number of days before the current time (ex: -s 7)
  -e    End day of journald and docker log collection. Specify the number of days before the current time (ex: -e 5)
  -S    Start date of journald and docker log collection. (ex: -S 2022-12-05)
  -E    End date of journald and docker log collection. (ex: -E 2022-12-07)
  -r    Override k8s distribution if not automatically detected (rke|k3s|rke2|kubeadm)
  -p    When supplied runs with the default nice/ionice priorities, otherwise use the lowest priorities
  -f    Force log collection if the minimum space isn't available
  -o    Obfuscate node names, hostnames, IP addresses, non-system usernames
        and other identifiers before the archive is created. Verification runs
        afterwards and no archive is produced if identifiers are still present
  -D    Run script via chroot /host (for use with kubectl debug node)

  Obfuscation options (require -o, or --obfuscate-dir):
  --obfuscate-seed <file|hex>  Reuse the same key so separate collections stay
                               correlatable (e.g. one per node of a cluster,
                               or a follow-up run compared with an earlier one).
                               Any stable string works, e.g.
                               --obfuscate-seed my-cluster-2026, or
                               --obfuscate-seed /etc/machine-id; a hex key is
                               also accepted
  --allow-skipped              Accept files that could not be processed
                               (binary, symlinks) instead of failing
  --obfuscate-dir <path>       Obfuscate an existing collection directory and
                               exit. Does not collect, archive or delete"

}

timestamp() {

  date "+%Y-%m-%d %H:%M:%S"

}

techo() {

  # collector-output.log lives inside the tree and therefore inside the
  # archive, so this must only ever receive text that is safe to ship.
  if [ -n "${TMPDIR:-}" ] && [ -d "${TMPDIR}" ]
    then
      echo "$(timestamp): $*" | tee -a "${TMPDIR}/collector-output.log"
    else
      echo "$(timestamp): $*"
  fi

}

# Console only. Never use this for anything that ends up in the archive:
# leak reports, skipped paths, the de-obfuscation map location and cleanup
# commands all contain identifiers and must stay off the archived log.
console() {

  echo "$(timestamp): $*" >&2

}

# Report a tree that was kept because we could not produce a safe archive.
report_retained() {

  local quoted
  quoted=$(printf '%q' "$TMPDIR_BASE")
  console ""
  console "[!] $1"
  console "[!] The collected data was NOT removed: ${TMPDIR_BASE}"
  console "[!] To remove it:  rm -rf -- ${quoted}"

}

# Report a tree that is not fully obfuscated. This is the one case where
# un-obfuscated data is deliberately left on disk, so it has to be loud and
# has to hand the operator a ready made cleanup command.
report_unobfuscated() {

  local quoted
  quoted=$(printf '%q' "$TMPDIR_BASE")
  console ""
  console "[!] OBFUSCATION DID NOT COMPLETE: $1"
  console "[!] The data at ${TMPDIR_BASE} is NOT fully obfuscated. Do not upload it."
  console "[!] To remove it:  rm -rf -- ${quoted}"
  console "[!] Secure variant:  find ${quoted} -type f -exec shred -u {} + ; rm -rf -- ${quoted}"

}

stop_background() {

  local -a pids
  mapfile -t pids < <(jobs -p 2>/dev/null)
  if [ "${#pids[@]}" -gt 0 ]
    then
      kill "${pids[@]}" 2>/dev/null
      wait 2>/dev/null
  fi

}

# Obfuscation state. Kept here so the exit trap can tell a clean finish from
# an interrupted or failed run.
FLOW_COMPLETE=false
ARCHIVE_DONE=false
OBFUSCATION_DONE=false
IN_TRAP=false
TRAP_REASON=""
OBFUSCATE_SEED=""
OBFUSCATE_ALLOW_SKIPPED=false
OBFUSCATE_NO_RENAME=false
OBFUSCATE_DIR=""
OBFUSCATE_HOSTS=()
OBFUSCATE_USERS=()

# Long options are consumed here and removed from the argument list so the
# existing getopts loop keeps working unchanged.
ORIG_ARGS=("$@")
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --obfuscate-dir) OBFUSCATE_DIR="$2"; shift 2 ;;
    --obfuscate-dir=*) OBFUSCATE_DIR="${1#*=}"; shift ;;
    --obfuscate-seed) OBFUSCATE_SEED="$2"; shift 2 ;;
    --obfuscate-seed=*) OBFUSCATE_SEED="${1#*=}"; shift ;;
    --allow-skipped) OBFUSCATE_ALLOW_SKIPPED=true; shift ;;
    --allow-unverified) OBFUSCATE_ALLOW_SKIPPED=true; shift ;;
    --no-rename) OBFUSCATE_NO_RENAME=true; shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}

# Check if we're running as root.
if [[ $EUID -ne 0 ]] && [[ "$DEV" == "" ]]
  then
    help
    console "This script must be run as root"
    exit 1
fi

while getopts "c:d:s:e:S:E:r:fpohDCN" opt; do
  case $opt in
    C)
      COLLECT_CLUSTER=true
      ;;
    N)
      COLLECT_NODE=true
      ;;
    c)
      FLAG_DATA_DIR="$OPTARG"
      ;;
    d)
      MKTEMP_BASEDIR=(-p "$OPTARG")
      ;;
    s)
      START_DAY="$OPTARG"
      START=$(date -d "-$OPTARG days" '+%Y-%m-%d')
      SINCE_FLAG=(--since "$START")
      JOURNAL_START="$OPTARG days ago"
      techo "Logging since $START"
      ;;
    e)
      END_DAY="$OPTARG"
      END_LOGGING=$(date -d "-$OPTARG days" '+%Y-%m-%d')
      UNTIL_FLAG=(--until "$END_LOGGING")
      techo "Logging until $END_LOGGING"
      ;;
    S)
      SINCE_FLAG=(--since "$OPTARG")
      JOURNAL_START="$OPTARG"
      techo "Collecting logs starting $OPTARG"
      ;;
    E)
      UNTIL_FLAG=(--until "$OPTARG")
      techo "Collecting logs until $OPTARG"
      ;;
    r)
      DISTRO_FLAG="$OPTARG"
      ;;
    f)
      FORCE=1
      ;;
    p)
      PRIORITY_DEFAULT=1
      ;;
    o)
      OBFUSCATE=true
      ;;
    D)
      DEBUG_POD=true
      ;;
    h)
      help && exit 0
      ;;
    :)
      techo "Option -$OPTARG requires an argument."
      exit 1
      ;;
    *)
      help && exit 0
  esac
done

# Identifiers the obfuscator must always treat as real, taken from the node
# itself. The engine also harvests these from the collected tree; passing them
# explicitly covers --obfuscate-dir on a tree with no hostname files.
#
# In standalone mode the tree may have been collected on another node. Only
# inject this host's identity when the tree is ours (or has no hostname file),
# otherwise the workstation's users and hostname would be treated as the
# collection's.
_identity_local=true
if [ -n "$OBFUSCATE_DIR" ]; then
  _tree_host=""
  if [ -f "${OBFUSCATE_DIR}/systeminfo/hostname" ]; then
    _tree_host=$(head -n 1 "${OBFUSCATE_DIR}/systeminfo/hostname" 2>/dev/null | tr -d '[:space:]')
  fi
  if [ -n "$_tree_host" ] && [ "$_tree_host" != "$(hostname 2>/dev/null)" ]; then
    _identity_local=false
  fi
fi
if { [ "$OBFUSCATE" = "true" ] || [ -n "$OBFUSCATE_DIR" ]; } && [ "$_identity_local" = "true" ]; then
  OBFUSCATE_HOSTS+=("$(hostname 2>/dev/null)")
  _fqdn=$(hostname -f 2>/dev/null) && [ -n "$_fqdn" ] && OBFUSCATE_HOSTS+=("$_fqdn")
  _dom=$(hostname -d 2>/dev/null) && [ -n "$_dom" ] && OBFUSCATE_HOSTS+=("$_dom")
  unset _fqdn _dom
  # Local accounts. Only non-system accounts (UID >= 1000) are identifying;
  # usernames appear throughout ps, top, lsof, sshd and sudo output.
  # Read /etc/passwd directly rather than getent: on an AD/SSSD-joined host
  # getent can enumerate the whole directory, which is slow and would make the
  # replacement list enormous.
  if [ -r /etc/passwd ]; then
    while IFS=: read -r _uname _ _uid _; do
      case "$_uid" in ''|*[!0-9]*) continue ;; esac
      _uid=$((10#$_uid))
      [ "$_uid" -ge 1000 ] || continue
      case "$_uname" in ''|nobody|nfsnobody) continue ;; esac
      OBFUSCATE_USERS+=("$_uname")
    done < /etc/passwd
  fi
fi
unset _identity_local _tree_host _uname _uid

# Standalone mode: obfuscate a directory left behind by an earlier run.
# Deliberately neither archives nor deletes anything.
if [ -n "$OBFUSCATE_DIR" ]; then
  if [ ! -d "$OBFUSCATE_DIR" ]; then
    console "not a directory: ${OBFUSCATE_DIR}"
    exit 1
  fi
  TMPDIR_BASE="$OBFUSCATE_DIR"
  OBFUSCATE=true
  console "Obfuscating existing collection at ${TMPDIR_BASE} (no archive will be created)"
  if obfuscate; then
    console "Obfuscation complete and verified"
    exit 0
  fi
  report_unobfuscated "obfuscation did not complete"
  exit 1
fi

if [ "$DEBUG_POD" = "true" ]; then
  if [ ! -d "/host" ]; then
    techo "Error: /host directory not found. This flag is intended for use with 'kubectl debug node'."
    exit 1
  fi
  cp -u "$0" "/host/tmp/$(basename "$0")"
  # Rebuild from the original arguments: the long options were already
  # consumed above and have to survive the re-exec.
  ARGS=()
  for arg in "${ORIG_ARGS[@]}"; do
    if [ "$arg" != "-D" ]; then
      ARGS+=("$arg")
    fi
  done
  techo "Re-executing script via chroot /host..."
  export CHROOTED_DEBUG_POD=true
  exec chroot /host bash "/tmp/$(basename "$0")" "${ARGS[@]}" || {
    techo "[!] Failed to enter chroot at /host. Check mounts." >&2
    exit 1
  }
fi

if [ -n "$START_DAY" ] && [ -n "$END_DAY" ] && [ "$END_DAY" -ge "$START_DAY" ]
  then
    techo "Start day should be greater than end day"
    exit 1
fi

KUBECTL_SINCE_FLAG=(--since="$(( ${START_DAY:=$DEFAULT_LOG_DAYS} * 24 ))h")

# Collect both the cluster and node information when neither -C nor -N is supplied
if [[ ! "$COLLECT_CLUSTER" && ! "$COLLECT_NODE" ]]
  then
    COLLECT_CLUSTER=true
    COLLECT_NODE=true
fi

COLLECTION_SCOPE=""
[[ "${COLLECT_CLUSTER}" ]] && COLLECTION_SCOPE="cluster"
[[ "${COLLECT_NODE}" ]] && COLLECTION_SCOPE="${COLLECTION_SCOPE:+${COLLECTION_SCOPE}, }node"

setup
disk-space
if [ -n "$DISK_FULL" ]
  then
    if [ -z "$FORCE" ]
      then
        techo "Cleaning up and exiting"
        cleanup
        exit 1
      else
        techo "-f (force) used, continuing"
    fi
fi

# --- exit handling ----------------------------------------------------------
# Anything that leaves this script without a completed flow (a failing
# collection step, Ctrl-C, SIGTERM) still has to be obfuscated and archived,
# otherwise un-obfuscated data is left on the node or shipped.
rescue() {

  local status=$?
  [ "$IN_TRAP" = "true" ] && return 0
  IN_TRAP=true
  [ "$FLOW_COMPLETE" = "true" ] && return 0
  [ "$ARCHIVE_DONE" = "true" ] && return 0
  [ -n "${TMPDIR_BASE:-}" ] || return 0
  [ -d "$TMPDIR_BASE" ] || return 0

  console "[!] ${TRAP_REASON:-collection did not complete (exit ${status})}"
  console "[!] Obfuscating and archiving what was collected before exiting"

  if [ "$OBFUSCATE" = "true" ] && [ "$OBFUSCATION_DONE" != "true" ]; then
    if obfuscate; then
      OBFUSCATION_DONE=true
    else
      report_unobfuscated "obfuscation did not complete on the partial collection"
      return 0
    fi
  fi

  if archive; then
    ARCHIVE_DONE=true
    console "[!] Partial collection archived; removing the temporary directory"
    cleanup
  else
    report_retained "the archive of the partial collection could not be created"
  fi
  return 0

}

trap rescue EXIT
trap 'TRAP_REASON="interrupted by SIGINT"; stop_background; exit 130' INT
trap 'TRAP_REASON="interrupted by SIGTERM"; stop_background; exit 143' TERM
trap 'TRAP_REASON="interrupted by SIGHUP"; stop_background; exit 129' HUP

sherlock

case "$DISTRO" in
  rke2|k3s|rke|kubeadm|pod) ;;
  *) echo "[!] Unknown distro: may not be able to collect any Kubernetes output"; exit 1 ;;
esac

techo "Collection scope: ${COLLECTION_SCOPE}"

# Detect the node role and the kube-apiserver status, used by both the node and cluster collections
if declare -F "${DISTRO}-k8s-check" >/dev/null; then
  "${DISTRO}-k8s-check"
fi

if [ "$COLLECT_NODE" ]; then
  collect-node
fi

if [ "$COLLECT_CLUSTER" ]; then
  collect-cluster
fi

summary

if [ "$OBFUSCATE" = "true" ]; then
  if obfuscate; then
    OBFUSCATION_DONE=true
    console "[!] The de-obfuscation map was written next to the archive. Do not upload it."
  else
    # Never archive data we could not obfuscate.
    report_unobfuscated "obfuscation did not complete"
    FLOW_COMPLETE=true
    exit 1
  fi
fi

if archive; then
  ARCHIVE_DONE=true
  cleanup
else
  report_retained "the archive could not be created"
  FLOW_COMPLETE=true
  exit 1
fi

FLOW_COMPLETE=true
echo "$(timestamp): Finished"
if [ "$DISTRO" = "pod" ]; then
  if [ -f "/var/run/secrets/kubernetes.io/serviceaccount/namespace" ]; then
    NS=$(cat "/var/run/secrets/kubernetes.io/serviceaccount/namespace")
    NS_FLAG="-n $NS"
  fi
  echo "
    To copy the collection from the pod:

      kubectl cp ${NS_FLAG} $(hostname):${DIR_NAME}/${ARCHIVE_BASE}.tar.gz ${ARCHIVE_BASE}.tar.gz"
fi
if [ "$CHROOTED_DEBUG_POD" = "true" ]; then
  echo "
    To copy the collection from the debug pod:

      kubectl cp \$POD_NAME:/host${DIR_NAME}/${ARCHIVE_BASE}.tar.gz ${ARCHIVE_BASE}.tar.gz"
  # Sleep for 1 day to allow log collection from the pod
  sleep 86400
fi
