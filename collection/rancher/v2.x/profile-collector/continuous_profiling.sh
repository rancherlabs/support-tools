#!/bin/bash
# Which app to profile? Supported choices: rancher, cattle-cluster-agent, fleet-controller, fleet-agent
APP=rancher

# Which profiles to collect? Supported choices: goroutine, heap, threadcreate, block, mutex, profile
# Default profiles
DEFAULT_PROFILES=("goroutine" "heap" "profile")

# Assign default values to PROFILES if not provided by user
PROFILES=("${DEFAULT_PROFILES[@]}")

# How many seconds to wait between captures?
SLEEP=120

# Prefix for profile tarball name
PREFIX="rancher"

# Log level, default debug
LOGLEVEL="debug"

# Profile collection time (only required for CPU profiles)
DURATION=30

# Support tarball file (profiles will be added here)
MAIN_FILENAME="profiles-$(date +'%Y-%m-%d_%H_%M').tar"

# Optional Azure storage container SAS URL and token for uploading. Only creation permission is necessary.
BLOB_URL=
BLOB_TOKEN=

# Replace identifiers and redact credentials before the tarball is built.
OBFUSCATE=false
OBFUSCATE_MAP="${OBFUSCATE_MAP:-$PWD/profile-obfuscation-map.json}"
OBFUSCATE_FAILED=0

techo() {
  echo "$(date "+%Y-%m-%d %H:%M:%S"): $*"
}

set_rancher_log_level() {
  local level="$1"

  kubectl --namespace cattle-system get pods -l app=rancher --no-headers -o custom-columns=name:.metadata.name | while read -r rancherpod; do
    techo Setting "$rancherpod" "$level" logging
    kubectl --namespace cattle-system exec "$rancherpod" -c rancher -- loglevel --set "$level"
  done
}

cleanup_app() {
  case "$APP" in
  rancher)
    # timing out to avoid cleanup to hang the whole terminal
    if command -v timeout >/dev/null; then
      timeout 5s set_rancher_log_level info || techo "Warning: Failed to set log level to info"
    else
      set_rancher_log_level info
    fi
    ;;
  fleet-controller | fleet-agent)
    if [[ -n "${PORT_FORWARD_PID:-}" ]]; then
      kill "$PORT_FORWARD_PID" 2>/dev/null || true
    fi
    ;;
  esac
}

cleanup_files() {
  techo "Removing $TMPDIR"
  [[ -n "$TMPDIR" ]] && rm -rf "$TMPDIR"
  techo "Removing $FILENAME"
  [[ -n "$FILENAME" ]] && rm -f "/tmp/$FILENAME"
}

shutdown() {
  # disable trap to prevent infinite loops if a command fails
  trap - EXIT SIGINT SIGTERM

  techo "Shutting down safely..."
  cleanup_app

  # this ensures no process keeps running from collect_rancher_pod
  jobs -p | xargs -r kill 2>/dev/null || true

  cleanup_files

  if [ "$OBFUSCATE_FAILED" = 1 ]; then
    exit 1
  fi
  exit 0
}

export TZ=UTC

help() {
  echo "Rancher 2.x profile-collector
  Usage: profile-collector.sh [-a rancher -p goroutine,heap ]

  All flags are optional

  -a    Application: rancher, cattle-cluster-agent, fleet-controller, or fleet-agent
  -p    Profiles to be collected (comma separated): goroutine,heap,threadcreate,block,mutex,profile
  -s    Sleep time between loops in seconds
  -t    Time of CPU profile collections
  -l    Log level of the Rancher pods: debug or trace
  -o    Obfuscate identifiers and redact credentials before packaging.
        Requires python3 3.8 or newer. The obfuscator is included in this script.
        Writes profile-obfuscation-map.json in the current directory.
        Do not upload that file.
  -h    This help"

}

collect_pod() {
  local pod="$1"
  local namespace="$2"
  local container="$3"
  local tmpdir="$4"

  techo Getting logs for pod:"$pod"
  kubectl logs --since 5m -n "$namespace" "$pod" -c "$container" >"$tmpdir"/"$pod".log
  echo

  techo Getting previous logs for pod:"$pod"
  kubectl logs -n "$namespace" "$pod" -c "$container" --previous=true >"$tmpdir"/"$pod"-previous.log
  echo

  techo Getting events for pod:"$pod"
  kubectl get event --namespace "$namespace" --field-selector involvedObject.name="$pod" >"$tmpdir"/"$pod"-events.txt
  echo

  techo Getting describe for pod:"$pod"
  kubectl describe pod "$pod" -n "$namespace" >"$tmpdir"/"$pod"-describe.txt
  echo
}

collect_rancher_pod() {

  local pod="$1"

  for profile in "${PROFILES[@]}"; do
    techo Getting "$profile" profile for "$pod"
    if [ "$profile" == "profile" ]; then
      kubectl exec -n "$NAMESPACE" "$pod" -c "$CONTAINER" -- curl -s "http://localhost:6060/debug/pprof/${profile}?seconds=${DURATION}" >"${TMPDIR}/${pod}-${profile}-$(date +'%Y-%m-%dT%H_%M_%S')"
    else
      kubectl exec -n "$NAMESPACE" "$pod" -c "$CONTAINER" -- curl -s "http://localhost:6060/debug/pprof/${profile}" >"${TMPDIR}/${pod}-${profile}-$(date +'%Y-%m-%dT%H_%M_%S')"
    fi
  done

  collect_pod "$pod" "$NAMESPACE" "$CONTAINER" "$TMPDIR"

  if [ "$APP" == "rancher" ]; then
    techo Getting rancher-audit-logs for "$pod"
    kubectl logs --since 5m -n "$NAMESPACE" "$pod" -c rancher-audit-log >"${TMPDIR}/${pod}-audit.log"
    echo

    techo Getting metrics for Rancher
    # shellcheck disable=SC2016  # $(cat ...) must expand inside the pod, not on the collector
    kubectl exec -n "$NAMESPACE" "$pod" -c "$CONTAINER" -- bash -c 'curl -s -H "Authorization: Bearer $(cat /var/run/secrets/kubernetes.io/serviceaccount/token)" -k https://127.0.0.1/metrics' >"${TMPDIR}/$pod-metrics.txt"
    echo
  fi
}

collect_rancher() {

  for pod in $(kubectl -n "$NAMESPACE" get pods -l "app=${APP}" --no-headers -o custom-columns=name:.metadata.name); do
    collect_rancher_pod "$pod" &
  done

  wait
}

collect_fleet() {

  pod=$(kubectl -n "$NAMESPACE" get pods -l "app=${APP}" --no-headers -o custom-columns=name:.metadata.name)

  for profile in "${PROFILES[@]}"; do
    techo Getting "$profile" profile for "$pod"
    if [ "$profile" == "profile" ]; then
      curl -s "http://localhost:60601/debug/pprof/${profile}?seconds=${DURATION}" >"${TMPDIR}/${pod}-${profile}-$(date +'%Y-%m-%dT%H_%M_%S')"
    else
      curl -s "http://localhost:60601/debug/pprof/${profile}" >"${TMPDIR}/${pod}-${profile}-$(date +'%Y-%m-%dT%H_%M_%S')"
    fi
  done

  collect_pod "$pod" "$NAMESPACE" "$CONTAINER" "$TMPDIR"
}

init_app_env() {
  case "$APP" in
  rancher)
    CONTAINER=rancher
    NAMESPACE=cattle-system
    set_rancher_log_level "$LOGLEVEL"
    ;;
  cattle-cluster-agent)
    CONTAINER=cluster-register
    NAMESPACE=cattle-system
    ;;
  fleet-controller)
    CONTAINER=fleet-controller
    NAMESPACE=cattle-fleet-system
    pod=$(kubectl -n "$NAMESPACE" get pods -l app="$APP" --no-headers -o custom-columns=name:.metadata.name)
    kubectl port-forward -n "$NAMESPACE" "$pod" 60601:6060 &
    PORT_FORWARD_PID="$!"
    ;;
  fleet-agent)
    CONTAINER=fleet-agent
    if kubectl get namespace cattle-fleet-local-system >/dev/null; then
      NAMESPACE=cattle-fleet-local-system
      pod=$(kubectl -n "$NAMESPACE" get pods -l app="$APP" --no-headers -o custom-columns=name:.metadata.name)
      kubectl port-forward -n "$NAMESPACE" "$pod" 60601:6060 &
      PORT_FORWARD_PID="$!"
    else
      NAMESPACE=cattle-fleet-system
      pod=$(kubectl -n "$NAMESPACE" get pods -l app="$APP" --no-headers -o custom-columns=name:.metadata.name)
      kubectl port-forward -n "$NAMESPACE" "$pod" 60601:6060 &
      PORT_FORWARD_PID="$!"
    fi
    ;;
  esac
}

obfuscate_collection() {
  local dir="$1"
  # Embedded so -o works from this one file. Keep it identical to obfuscate_profiles.py.
  python3 - "$dir" "$OBFUSCATE_MAP" << 'END_OBFUSCATE_PROFILES'
#!/usr/bin/env python3
"""Obfuscate a directory produced by continuous_profiling.sh.

Identifiers are replaced with stable tokens recorded in a mapping file that
stays on the machine running the collector. Credential values are redacted
and are not written to the mapping file. pprof samples are decoded, their
string tables are rewritten, and the profiles are compressed again so
``go tool pprof`` can still open them.
"""

from __future__ import annotations

import gzip
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import subprocess
import sys
import zlib

RANCHER_ID_RE = re.compile(r"\b(?:c-m-|c-|p-|u-)[a-z0-9]{5,12}\b")
TOKEN_RESOURCE_RE = re.compile(r"\b(?:kubeconfig-u-|token-)[a-z0-9]{5,12}\b")
# Lookarounds rather than \b: kube-system lease holders are recorded as
# "<pod>_<uid>", and "_" is a word character, so \b never matched there.
UUID_RE = re.compile(
    r"(?<![0-9a-fA-F-])[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}"
    r"-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?![0-9a-fA-F-])"
)
OCTET = r"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)"
IPV4_RE = re.compile(rf"\b(?:{OCTET}\.){{3}}{OCTET}\b")
IPV6_RE = re.compile(r"(?i)(?<![A-Za-z0-9:])[0-9a-f:]{2,}(?![A-Za-z0-9:])")
FQDN_RE = re.compile(
    r"\b(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}\b"
)
JWT_RE = re.compile(r"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}")
BEARER_RE = re.compile(r"(?i)(bearer\s+)([A-Za-z0-9._~+/-]+=*)")
BASIC_RE = re.compile(r"(?i)(basic\s+)([A-Za-z0-9+/=]{8,})")
ASSIGN_RE = re.compile(
    r"(?i)((?:password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)"
    r"(?:[\"']?\s*[:=]\s*[\"']?))([^\s\"',}&\\]{4,})"
)
TOKEN_SECRET_RE = re.compile(
    r"\b((?:token|kubeconfig)-[A-Za-z0-9-]+):([A-Za-z0-9+/=_-]{8,})\b",
    re.IGNORECASE,
)
PRIVATE_KEY_RE = re.compile(
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----",
    re.DOTALL,
)
AWS_KEY_RE = re.compile(r"\bAKIA[0-9A-Z]{16}\b")
STRUCTURAL_KEY = (
    "((?:\\b(?:namespace|username|user|group|node|nodename|pod|hostname|displayName"
    "|cluster(?:Id|ID)?|project(?:Id|ID)?)\\b)[\"']?\\s*[:=]\\s*[\"']?)"
)
USER_OBJECT_RE = re.compile(r'(?i)"user"\s*:\s*\{([^{}]*)\}')
USER_FIELD_RE = re.compile(
    r'(?i)"(?:username|displayName)"\s*:\s*"([^"\\]+)"'
)
OBJECT_NAME_RE = re.compile(r'(?i)"name"\s*:\s*"([^"\\]+)"')
QUOTED_UID_RE = re.compile(r'(?i)"uid"\s*:\s*"([^"\\]+)"')
GROUP_ARRAY_RE = re.compile(
    r'(?i)"(?:groups|group|principalIDs|principalIds)"\s*:\s*\[([^]]*)\]'
)
QUOTED_ITEM_RE = re.compile(r'"([^"\\]+)"')
KV_USER_RE = re.compile(
    r"(?i)\b(?:username|user)\s*[:=]\s*\"?([A-Za-z0-9@._+:/-]{2,})"
)

SKIP_HOSTS = {
    "github.com",
    "golang.org",
    "k8s.io",
    "kubernetes.io",
    "cattle.io",
    "rancher.io",
    "gopkg.in",
    "googleapis.com",
    "google.com",
    "helm.sh",
    "uber.org",
    "localhost",
    "localhost.localdomain",
    "cluster.local",
}
# Last labels that are real DNS suffixes. Go identifiers such as
# runtime.gopark or bytes.growSlice are not in this set, so they stay
# readable in profiles. Two-letter suffixes only count when the name has
# three or more labels, or the left label already looks like a host
# (a digit or a hyphen). That keeps runtime.gc intact.
FQDN_TLDS = {
    "app",
    "biz",
    "cloud",
    "club",
    "com",
    "corp",
    "dev",
    "example",
    "home",
    "info",
    "internal",
    "invalid",
    "io",
    "lab",
    "lan",
    "local",
    "net",
    "org",
    "prod",
    "sh",
    "site",
    "stage",
    "staging",
    "svc",
    "systems",
    "tech",
    "test",
    "xyz",
    "co",
    "me",
    "cc",
    "tv",
    "eu",
    "uk",
    "de",
    "fr",
    "nl",
    "se",
    "ch",
    "at",
    "au",
    "ca",
    "us",
    "jp",
    "cn",
    "br",
    "in",
}
SKIP_SUFFIXES = (
    ".cattle.io",
    ".k8s.io",
    ".kubernetes.io",
    ".rancher.io",
    ".svc.cluster.local",
    ".cluster.local",
    ".svc",
    ".github.com",
    ".golang.org",
    ".googleapis.com",
    ".gopkg.in",
    ".google.com",
    ".helm.sh",
    ".uber.org",
)
FILE_EXTS = {
    "txt",
    "log",
    "gz",
    "xz",
    "tar",
    "json",
    "yaml",
    "yml",
    "crt",
    "pem",
    "key",
    "sh",
    "py",
    "go",
    "md",
    "so",
    "service",
    "conf",
    "cfg",
    "ini",
    "xml",
    "html",
    "css",
    "js",
    "ts",
    "mod",
    "sum",
    "lock",
    "toml",
    "bak",
}
CODE_HINTS = (
    "github.com/",
    "golang.org/",
    "k8s.io/",
    "sigs.k8s.io/",
    "gopkg.in/",
    "google.golang.org/",
    "go.uber.org/",
    "helm.sh/",
)
TABLE_NAMES = {"pods-wide.txt", "top-pods.txt", "top-nodes.txt", "leases.txt"}
PROFILE_FILE_RE = re.compile(
    r"^(?P<pod>.+)-(?:goroutine|heap|threadcreate|block|mutex|profile)-"
    r"\d{4}-\d{2}-\d{2}T.+$"
)
POD_FILE_SUFFIXES = (
    "-previous.log",
    "-events.txt",
    "-describe.txt",
    "-audit.log",
    "-metrics.txt",
    ".log",
)
DESCRIBE_LINE = re.compile(r"(?m)^(Name|Namespace|Node|IP):\s+(\S+)")
INVENTORY_ORDER = (
    "ip",
    "node",
    "ns",
    "pod",
    "svc",
    "sec",
    "user",
    "group",
    "name",
)


def read_varint(buf, index):
    shift = 0
    value = 0
    while True:
        if index >= len(buf) or shift > 70:
            raise ValueError("truncated varint")
        byte = buf[index]
        index += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, index
        shift += 7


def write_varint(value):
    out = bytearray()
    while True:
        bits = value & 0x7F
        value >>= 7
        if value:
            out.append(bits | 0x80)
        else:
            out.append(bits)
            return bytes(out)


def profile_string_table(buf):
    """Return pprof string_table entries, or None when buf is not a profile."""
    strings = []
    index = 0
    size = len(buf)
    while index < size:
        try:
            key, index = read_varint(buf, index)
        except ValueError:
            return None
        field = key >> 3
        wire = key & 7
        if field <= 0:
            return None
        if wire == 0:
            try:
                _, index = read_varint(buf, index)
            except ValueError:
                return None
        elif wire == 1:
            index += 8
        elif wire == 5:
            index += 4
        elif wire == 2:
            try:
                length, index = read_varint(buf, index)
            except ValueError:
                return None
            end = index + length
            if length < 0 or end > size:
                return None
            if field == 6:
                try:
                    strings.append(buf[index:end].decode("utf-8"))
                except UnicodeDecodeError:
                    return None
            index = end
        else:
            return None
        if index > size:
            return None
    if not strings or strings[0] != "":
        return None
    return strings


def rewrite_profile(buf, transform):
    """Rewrite Profile.string_table. Other fields are copied unchanged."""
    if profile_string_table(buf) is None:
        return None
    out = bytearray()
    index = 0
    string_index = 0
    size = len(buf)
    while index < size:
        start = index
        key, index = read_varint(buf, index)
        field = key >> 3
        wire = key & 7
        if wire == 0:
            _, index = read_varint(buf, index)
            out += buf[start:index]
        elif wire == 1:
            index += 8
            out += buf[start:index]
        elif wire == 5:
            index += 4
            out += buf[start:index]
        elif wire == 2:
            length, data_start = read_varint(buf, index)
            data_end = data_start + length
            if field == 6:
                raw = buf[data_start:data_end]
                text = raw.decode("utf-8")
                new_text = text if string_index == 0 else transform(text)
                new_raw = new_text.encode("utf-8")
                out += write_varint(key) + write_varint(len(new_raw)) + new_raw
                string_index += 1
            else:
                out += buf[start:data_end]
            index = data_end
        else:
            return None
    return bytes(out)


def unpack_profile(data):
    if data.startswith(b"\x1f\x8b"):
        try:
            return gzip.decompress(data), True
        except (OSError, EOFError, zlib.error):
            # Truncated or corrupt captures land here. obfuscate_tree turns a
            # profile in this state into a hard failure instead of a pass-through.
            return None, False
    return data, False


def skip_ip(value):
    try:
        addr = ipaddress.ip_address(value)
    except ValueError:
        return True
    if addr.is_loopback or addr.is_unspecified or addr.is_multicast:
        return True
    if addr.version == 4 and str(addr) == "255.255.255.255":
        return True
    return False


def skip_fqdn(value):
    host = value.lower().rstrip(".")
    if host in SKIP_HOSTS:
        return True
    if any(host.endswith(suffix) for suffix in SKIP_SUFFIXES):
        return True
    tld = host.rsplit(".", 1)[-1]
    if tld in FILE_EXTS:
        return True
    return False


def plausible_fqdn(value):
    """True when value looks like a DNS name rather than a Go symbol."""
    if any(char.isupper() for char in value) or "(" in value or ")" in value:
        return False
    host = value.lower().rstrip(".")
    labels = host.split(".")
    if len(labels) < 2 or any(not label or len(label) > 63 for label in labels):
        return False
    tld = labels[-1]
    if tld not in FQDN_TLDS:
        return False
    if len(labels) == 2 and len(tld) == 2:
        left = labels[0]
        if not any(char.isdigit() or char == "-" for char in left):
            return False
    return True


def is_code_string(value):
    """True for one pprof string that is a stack frame, file, or import path.

    A whitespace-free hostname such as node.example.com is not code, so it
    can still be tokenized. Callers obfuscate log files as prose and mask
    these tokens inside the line before substituting inventory names.
    """
    if not value or any(char.isspace() for char in value):
        return False
    if value.endswith(".go") or ".go:" in value:
        return True
    if "/modcache/" in value or "/pkg/mod/" in value:
        return True
    if any(hint in value for hint in CODE_HINTS):
        return True
    if "(" in value or ")" in value:
        return True
    if "." in value and any(char.isupper() for char in value):
        return True
    if (
        value.count(".") == 1
        and "/" not in value
        and all(part.isidentifier() for part in value.split("."))
        and value.rsplit(".", 1)[-1].lower() not in FQDN_TLDS
    ):
        return True
    if plausible_fqdn(value) and "/" not in value:
        return False
    # Import paths and stdlib trees, not Kubernetes object paths such as
    # Deployment/cattle-system/rancher-webhook.
    if not value.startswith("/") and value.count("/") >= 2:
        if "." in value or value.startswith(STDLIB_PREFIXES):
            return True
    return False


STDLIB_PREFIXES = (
    "archive/",
    "compress/",
    "container/",
    "context/",
    "crypto/",
    "database/",
    "debug/",
    "embed/",
    "encoding/",
    "hash/",
    "html/",
    "image/",
    "index/",
    "internal/",
    "io/",
    "log/",
    "math/",
    "mime/",
    "net/",
    "os/",
    "path/",
    "plugin/",
    "reflect/",
    "regexp/",
    "runtime/",
    "sync/",
    "testing/",
    "text/",
    "unicode/",
    "unsafe/",
    "vendor/",
)


CODE_TOKEN_RE = re.compile(r"[^\s\"',]+")


def mask_code_tokens(text):
    """Hide stack frames and import paths from inventory-name substitution."""
    pieces = []
    saved = []
    cursor = 0
    for match in CODE_TOKEN_RE.finditer(text):
        token = match.group(0)
        if not is_code_string(token):
            continue
        pieces.append(text[cursor : match.start()])
        pieces.append("\ue000%d\ue001" % len(saved))
        saved.append(token)
        cursor = match.end()
    if not saved:
        return text, saved
    pieces.append(text[cursor:])
    return "".join(pieces), saved


def unmask_code_tokens(text, saved):
    for index, token in enumerate(saved):
        text = text.replace("\ue000%d\ue001" % index, token)
    return text


def file_kind(path):
    name = os.path.basename(path)
    if name in TABLE_NAMES or name.endswith("-events.txt"):
        return "table"
    if name.endswith(".log") or name.endswith(".txt"):
        return "text"
    return "binary"


def usable_name(value):
    if not isinstance(value, str):
        return False
    value = value.strip()
    if len(value) < 2 or len(value) > 200:
        return False
    if value in {"<none>", "<unknown>", "-", "***"}:
        return False
    if value.startswith("system:"):
        return False
    if JWT_RE.fullmatch(value):
        return False
    return True


def is_strong(value):
    if any(char.isdigit() for char in value):
        return True
    if any(char in value for char in "-._/:@") or " " in value:
        return True
    return len(value) >= 16


def classify(value, suggested):
    try:
        ipaddress.ip_address(value)
        return "ip"
    except ValueError:
        pass
    if RANCHER_ID_RE.fullmatch(value) or TOKEN_RESOURCE_RE.fullmatch(value):
        return "id"
    if UUID_RE.fullmatch(value):
        return "uuid"
    return suggested


def redact_secrets(text):
    text = PRIVATE_KEY_RE.sub("***", text)
    text = JWT_RE.sub("***", text)
    text = AWS_KEY_RE.sub("***", text)
    text = BEARER_RE.sub(r"\1***", text)
    text = BASIC_RE.sub(r"\1***", text)
    text = TOKEN_SECRET_RE.sub(r"\1:***", text)
    text = ASSIGN_RE.sub(lambda match: match.group(1) + "***", text)
    return text


def replace_many(text, names, token_of):
    pending = [name for name in names if name and name in text]
    pending.sort(key=len, reverse=True)
    chunk_size = 80
    for offset in range(0, len(pending), chunk_size):
        chunk = [name for name in pending[offset : offset + chunk_size] if name in text]
        if not chunk:
            continue
        pattern = re.compile(
            r"(?<![A-Za-z0-9-])(?:%s)(?![A-Za-z0-9-])" % "|".join(re.escape(name) for name in chunk)
        )
        text = pattern.sub(lambda match: token_of(match.group(0)), text)
    return text


def iter_ip_spans(text):
    spans = []
    for match in IPV4_RE.finditer(text):
        if not skip_ip(match.group(0)):
            spans.append((match.start(), match.end(), match.group(0)))
    for match in IPV6_RE.finditer(text):
        raw = match.group(0)
        if raw.count(":") < 2 or skip_ip(raw):
            continue
        spans.append((match.start(), match.end(), raw))
    spans.sort()
    chosen = []
    cursor = 0
    for start, end, raw in spans:
        if start < cursor:
            continue
        chosen.append((start, end, raw))
        cursor = end
    return chosen


def apply_spans(text, spans, token_of):
    if not spans:
        return text
    parts = []
    cursor = 0
    for start, end, raw in spans:
        parts.append(text[cursor:start])
        parts.append(token_of(raw))
        cursor = end
    parts.append(text[cursor:])
    return "".join(parts)


class Mapper:
    def __init__(self, path):
        self.path = path
        self.salt, self.entries = load_map(path)
        self.strong = []
        self.weak = []
        self._bucketed = set()

    def token_for(self, kind, value):
        if value in self.entries:
            return self.entries[value]
        digest = hmac.new(
            bytes.fromhex(self.salt), value.encode("utf-8"), hashlib.sha256
        ).hexdigest()
        length = 8
        used = set(self.entries.values())
        while True:
            token = "%s-%s" % (kind, digest[:length])
            if token not in used:
                break
            length += 4
            if length > len(digest):
                token = "%s-%s-%d" % (kind, digest, len(self.entries))
                break
        self.entries[value] = token
        return token

    def add_name(self, value, kind):
        if not usable_name(value):
            return
        value = value.strip()
        if value not in self.entries:
            self.token_for(classify(value, kind), value)
        # Bucket the name even when it is already in the map. Every cycle after
        # the first loads the map from disk, and returning early here left
        # strong/weak empty, so no inventory name was substituted at all.
        bucket = self.strong if is_strong(value) else self.weak
        if value not in self._bucketed:
            self._bucketed.add(value)
            bucket.append(value)

    def add_inventory(self, inventory):
        for kind in INVENTORY_ORDER:
            for value in inventory.get(kind, []):
                self.add_name(value, kind)

    def learn_filename(self, name):
        match = PROFILE_FILE_RE.match(name)
        if match:
            self.add_name(match.group("pod"), "pod")
            return
        for suffix in POD_FILE_SUFFIXES:
            if not name.endswith(suffix):
                continue
            pod = name[: -len(suffix)]
            if re.search(r"\d", pod) and "-" in pod:
                self.add_name(pod, "pod")
            return

    def learn_known_file(self, name, text):
        if name == "pods-wide.txt":
            learn_table(self, text, "pod")
        elif name == "top-pods.txt":
            learn_table(self, text, "pod")
        elif name == "top-nodes.txt":
            learn_table(self, text, "node")
        elif name.endswith("-describe.txt"):
            learn_describe(self, text)

    def learn(self, text):
        for match in USER_OBJECT_RE.finditer(text):
            body = match.group(1)
            for name_match in OBJECT_NAME_RE.finditer(body):
                self.add_name(name_match.group(1), "user")
            for name_match in USER_FIELD_RE.finditer(body):
                self.add_name(name_match.group(1), "user")
            for uid_match in QUOTED_UID_RE.finditer(body):
                self.add_name(uid_match.group(1), "user")
        for match in USER_FIELD_RE.finditer(text):
            self.add_name(match.group(1), "user")
        for match in GROUP_ARRAY_RE.finditer(text):
            kind = "group"
            if "principal" in match.group(0).lower():
                kind = "user"
            for item in QUOTED_ITEM_RE.finditer(match.group(1)):
                self.add_name(item.group(1), kind)
        for match in KV_USER_RE.finditer(text):
            self.add_name(match.group(1).strip("\"'"), "user")

    def replace_weak(self, text, tabular):
        for name in self.weak:
            if name not in text:
                continue
            token = self.entries[name]
            escaped = re.escape(name)
            text = re.sub(
                STRUCTURAL_KEY + escaped + r"\b",
                lambda match, token=token: match.group(1) + token,
                text,
                flags=re.IGNORECASE,
            )
            def replace_segment(match, token=token, source=text):
                # /usr/bin/rancher and /var/lib/rancher are install paths.
                if source[max(0, match.start() - 4) : match.start()] in ("/bin", "/lib"):
                    return match.group(0)
                return "/" + token

            text = re.sub(
                r"(/)" + escaped + r"(?![A-Za-z0-9-])",
                replace_segment,
                text,
            )
            text = re.sub(
                r"(['\"])" + escaped + r"\1",
                lambda match, token=token: match.group(1) + token + match.group(1),
                text,
            )
            if tabular:
                text = re.sub(
                    r"(?m)(?:^|(?<=\s))" + escaped + r"(?=\s|$)",
                    token,
                    text,
                )
        return text

    def obfuscate_text(self, text, code=False, tabular=False):
        text = redact_secrets(text)
        # Stack frames and import paths stay literal. A Service named
        # "rancher" must not be written into github.com/rancher/...
        if not code:
            text, saved = mask_code_tokens(text)
            text = replace_many(text, self.strong, lambda name: self.entries[name])
            text = self.replace_weak(text, tabular=tabular)
            text = unmask_code_tokens(text, saved)
        text = apply_spans(text, iter_ip_spans(text), lambda raw: self.token_for("ip", raw))
        text = TOKEN_RESOURCE_RE.sub(lambda match: self.token_for("id", match.group(0)), text)
        text = RANCHER_ID_RE.sub(lambda match: self.token_for("id", match.group(0)), text)
        text = UUID_RE.sub(lambda match: self.token_for("uuid", match.group(0)), text)
        if not code:
            text = FQDN_RE.sub(self._replace_fqdn, text)
        return text

    def _replace_fqdn(self, match):
        host = match.group(0)
        if not plausible_fqdn(host) or skip_fqdn(host):
            return host
        if host in self.entries:
            return self.entries[host]
        return self.token_for("host", host)

    def save(self):
        parent = os.path.dirname(os.path.abspath(self.path))
        if parent and not os.path.isdir(parent):
            os.makedirs(parent)
        temporary = self.path + ".tmp"
        payload = {
            "salt": self.salt,
            "entries": {key: self.entries[key] for key in sorted(self.entries)},
        }
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.chmod(temporary, 0o600)
        os.replace(temporary, self.path)
        os.chmod(self.path, 0o600)


def load_map(path):
    if not os.path.exists(path):
        return secrets.token_hex(16), {}
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    salt = data.get("salt")
    entries = data.get("entries")
    if not isinstance(salt, str) or not isinstance(entries, dict):
        raise ValueError("invalid mapping file: %s" % path)
    bytes.fromhex(salt)
    for key, value in entries.items():
        if not isinstance(key, str) or not isinstance(value, str):
            raise ValueError("invalid mapping file: %s" % path)
    return salt, dict(entries)


def learn_table(mapper, text, name_kind):
    lines = [line for line in text.splitlines() if line.strip()]
    if len(lines) < 2:
        return
    kinds = []
    for column in lines[0].split():
        upper = column.upper()
        if upper == "NAME":
            kinds.append(name_kind)
        elif upper == "NAMESPACE":
            kinds.append("ns")
        elif upper in {"NODE", "NOMINATED"}:
            kinds.append("node")
        elif upper == "IP":
            kinds.append("ip")
        else:
            kinds.append(None)
    for line in lines[1:]:
        for kind, value in zip(kinds, line.split()):
            if kind:
                mapper.add_name(value, kind)


def learn_describe(mapper, text):
    for match in DESCRIBE_LINE.finditer(text):
        key, value = match.group(1), match.group(2)
        if key == "Name":
            mapper.add_name(value, "pod")
        elif key == "Namespace":
            mapper.add_name(value, "ns")
        elif key == "IP":
            mapper.add_name(value, "ip")
        elif key == "Node":
            node, _, address = value.partition("/")
            mapper.add_name(node, "node")
            if address:
                mapper.add_name(address, "ip")


def mapped_filename(name, entries):
    match = PROFILE_FILE_RE.match(name)
    if match:
        pod = match.group("pod")
        if pod in entries:
            return entries[pod] + name[len(pod) :]
        return name
    for suffix in POD_FILE_SUFFIXES:
        if name.endswith(suffix):
            pod = name[: -len(suffix)]
            if pod in entries:
                return entries[pod] + suffix
            return name
    return name


def read_text(path):
    with open(path, "r", encoding="utf-8", errors="replace") as handle:
        return handle.read()


def write_text(path, text):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def inspect_binary(path):
    with open(path, "rb") as handle:
        data = handle.read()
    payload, gzipped = unpack_profile(data)
    if payload is not None and profile_string_table(payload) is not None:
        return "pprof", data, gzipped
    try:
        return "text", data.decode("utf-8"), False
    except UnicodeDecodeError:
        return "skipped", data, False


def rewrite_pprof(path, data, gzipped, mapper):
    payload, packed = unpack_profile(data)
    if payload is None:
        return False
    rewritten = rewrite_profile(
        payload, lambda text: mapper.obfuscate_text(text, code=is_code_string(text))
    )
    if rewritten is None:
        return False
    body = gzip.compress(rewritten, mtime=0) if (gzipped or packed) else rewritten
    with open(path, "wb") as handle:
        handle.write(body)
    return True


def _strings_from_items(document, fields):
    if not document:
        return []
    found = []
    for item in document.get("items", []):
        if not isinstance(item, dict):
            continue
        meta = item.get("metadata") or {}
        spec = item.get("spec") or {}
        if isinstance(meta.get("name"), str):
            found.append(meta["name"])
        for field in fields:
            value = item.get(field, spec.get(field))
            if isinstance(value, str):
                found.append(value)
            elif isinstance(value, list):
                found.extend(entry for entry in value if isinstance(entry, str))
    return found


def _kubectl_json(args):
    try:
        proc = subprocess.run(
            ["kubectl", *list(args), "-o", "json"],
            check=False,
            capture_output=True,
            text=True,
            timeout=60,
            stdin=subprocess.DEVNULL,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None


def _kubectl_names(args):
    """Names only, one per line.

    Used for the kinds where nothing but metadata.name is needed, so a capture
    does not pull whole objects into memory: "kubectl get secrets -A -o json"
    returns every secret's data, where this returns a few KiB.
    """
    try:
        proc = subprocess.run(
            ["kubectl", *list(args), "-o", "custom-columns=NAME:.metadata.name", "--no-headers"],
            check=False,
            capture_output=True,
            text=True,
            timeout=60,
            stdin=subprocess.DEVNULL,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def collect_inventory(run=None, lines=None):
    run = run or _kubectl_json
    lines = lines or _kubectl_names
    inventory = {kind: [] for kind in INVENTORY_ORDER}
    failed = []

    def objects(args):
        document = run(args)
        if document is None:
            failed.append("kubectl " + " ".join(args))
        return document

    def names(args):
        values = lines(args)
        if values is None:
            failed.append("kubectl " + " ".join(args))
            return []
        return values

    nodes = objects(["get", "nodes"])
    if nodes:
        for item in nodes.get("items", []):
            meta = item.get("metadata") or {}
            if meta.get("name"):
                inventory["node"].append(meta["name"])
            hostname = (meta.get("labels") or {}).get("kubernetes.io/hostname")
            if hostname:
                inventory["node"].append(hostname)
            for address in (item.get("status") or {}).get("addresses", []):
                value = address.get("address")
                if not value:
                    continue
                try:
                    ipaddress.ip_address(value)
                    inventory["ip"].append(value)
                except ValueError:
                    inventory["node"].append(value)
    inventory["ns"].extend(names(["get", "ns"]))
    inventory["pod"].extend(names(["get", "pods", "-A"]))
    inventory["svc"].extend(names(["get", "svc", "-A"]))
    inventory["sec"].extend(names(["get", "secrets", "-A"]))
    inventory["user"].extend(
        _strings_from_items(
            objects(["get", "users.management.cattle.io"]),
            ["displayName", "username", "principalIds"],
        )
    )
    inventory["group"].extend(
        _strings_from_items(objects(["get", "groups.management.cattle.io"]), ["displayName"])
    )
    for kind in ("clusters.management.cattle.io", "projects.management.cattle.io"):
        for value in _strings_from_items(objects(["get", kind]), ["displayName"]):
            if value != "local":
                inventory["name"].append(value)
    if failed:
        # A missing kind is not fatal, but names of that kind are then only
        # caught by the pattern passes, so say so instead of archiving quietly.
        print(
            "warning: inventory incomplete, obfuscation may be weaker; failed: %s"
            % ", ".join(failed),
            file=sys.stderr,
        )
    return inventory


def obfuscate_tree(root, map_path, inventory):
    root_real = os.path.realpath(root)
    map_real = os.path.realpath(map_path)
    if map_real == root_real or map_real.startswith(root_real + os.sep):
        raise ValueError("mapping file must not be inside the collection directory")
    mapper = Mapper(map_path)
    mapper.add_inventory(inventory)
    paths = []
    for dirpath, _, filenames in os.walk(root):
        for filename in filenames:
            paths.append(os.path.join(dirpath, filename))
    texts = {}
    pprofs = []
    counts = {"text": 0, "table": 0, "pprof": 0, "skipped": 0, "renamed": 0}
    for path in paths:
        if file_kind(path) != "binary":
            texts[path] = read_text(path)
            continue
        kind, payload, gzipped = inspect_binary(path)
        if kind == "pprof":
            pprofs.append((path, payload, gzipped))
        elif kind == "text":
            texts[path] = payload
        else:
            if PROFILE_FILE_RE.match(os.path.basename(path)):
                raise ValueError("unreadable profile, refusing to archive: %s" % path)
            counts["skipped"] += 1
    for path in paths:
        mapper.learn_filename(os.path.basename(path))
    for path, text in texts.items():
        mapper.learn_known_file(os.path.basename(path), text)
    for text in texts.values():
        mapper.learn(text)
    for path, text in texts.items():
        kind = "text" if file_kind(path) == "binary" else file_kind(path)
        write_text(path, mapper.obfuscate_text(text, tabular=(kind == "table")))
        counts[kind] += 1
    for path, payload, gzipped in pprofs:
        if rewrite_pprof(path, payload, gzipped, mapper):
            counts["pprof"] += 1
        else:
            raise ValueError("could not rewrite profile, refusing to archive: %s" % path)
    for path in paths:
        directory, name = os.path.split(path)
        renamed = mapped_filename(name, mapper.entries)
        if renamed == name:
            continue
        destination = os.path.join(directory, renamed)
        if os.path.exists(destination):
            continue
        os.rename(path, destination)
        counts["renamed"] += 1
    mapper.save()
    print(
        "obfuscated text=%d table=%d pprof=%d skipped=%d renamed=%d"
        % (counts["text"], counts["table"], counts["pprof"], counts["skipped"], counts["renamed"]),
        file=sys.stderr,
    )
    return counts


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if len(argv) != 2:
        print("usage: obfuscate_profiles.py DIRECTORY MAPFILE", file=sys.stderr)
        return 2
    root, map_path = argv
    if not os.path.isdir(root):
        print("not a directory: %s" % root, file=sys.stderr)
        return 1
    try:
        obfuscate_tree(root, map_path, collect_inventory())
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print("obfuscation failed: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
END_OBFUSCATE_PROFILES
}

collect() {
  if [ "$OBFUSCATE" = true ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      techo "python3 is required for -o. Refusing to collect unredacted data."
      exit 1
    fi
    if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      techo "-o needs python3 3.8 or newer, found $(python3 -V 2>&1). Refusing to collect unredacted data."
      exit 1
    fi
    techo "Obfuscation enabled. Mapping file: ${OBFUSCATE_MAP}"
    techo "Do not upload the mapping file with the tarball."
  fi

  init_app_env

  trap shutdown EXIT SIGINT SIGTERM

  while true; do

    TMPDIR=$(mktemp -d ${MKTEMP_BASEDIR:+"$MKTEMP_BASEDIR"}) || {
      techo 'Creating temporary directory failed, please check options'
      exit 1
    }
    techo "Created ${TMPDIR}"
    echo

    echo "Start: $(date -Iseconds)" >>"${TMPDIR}/timestamps.txt"

    kubectl top pods -A >>"${TMPDIR}/top-pods.txt"
    kubectl top nodes >>"${TMPDIR}/top-nodes.txt"

    if [ "$APP" == "rancher" ] || [ "$APP" == "cattle-cluster-agent" ]; then
      collect_rancher
    else
      collect_fleet
    fi

    techo "Getting leases"
    kubectl get leases -n kube-system >"${TMPDIR}/leases.txt"

    techo "Getting pod details"
    kubectl get pods -A -o wide >"${TMPDIR}/pods-wide.txt"

    echo "End:   $(date -Iseconds)" >>"${TMPDIR}/timestamps.txt"

    if [ "$OBFUSCATE" = true ]; then
      techo "Obfuscating collected files"
      if ! obfuscate_collection "$TMPDIR"; then
        techo "Obfuscation failed. Refusing to archive unredacted data."
        OBFUSCATE_FAILED=1
        exit 1
      fi
      printf '%s\n' "obfuscated: true" "Identifiers were replaced with stable tokens. Credentials were redacted." >"${TMPDIR}/obfuscation.txt"
    fi

    FILENAME="${PREFIX}-profiles-$(date +'%Y-%m-%d_%H_%M').tar.xz"
    techo "Creating tarball ${FILENAME}"
    tar cfJ "/tmp/${FILENAME}" --directory "${TMPDIR}"/ .

    # Upload to Azure Blob Storage if URL was set
    if [ -n "$BLOB_URL" ]; then
      techo "Uploading ${FILENAME}"
      curl -H "x-ms-blob-type: BlockBlob" --upload-file "/tmp/${FILENAME}" "${BLOB_URL}/${FILENAME}?${BLOB_TOKEN}"
    else
      tar rf "$MAIN_FILENAME" "/tmp/${FILENAME}"
    fi

    echo
    cleanup_files
    echo

    techo "Sleeping ${SLEEP} seconds before next capture..."
    sleep "$SLEEP"
  done

}

while getopts "a:p:d:s:t:l:oh" opt; do
  case $opt in
  a)
    APP="${OPTARG}"
    if [ "${APP}" != "rancher" ] && [ "${APP}" != "cattle-cluster-agent" ] && [ "${APP}" != "fleet-controller" ] && [ "${APP}" != "fleet-agent" ]; then
      help
    fi
    ;;
  p)
    IFS=',' read -r -a PROFILES <<<"${OPTARG}"

    # Check if the array is populated correctly (for debugging)
    techo "Profiles array: ${PROFILES[*]}"
    ;;
  s)
    SLEEP="${OPTARG}"
    ;;
  t)
    DURATION="${OPTARG}"
    ;;
  l)
    LOGLEVEL="${OPTARG}"
    ;;
  o)
    OBFUSCATE=true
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
    ;;
  esac
done

collect
