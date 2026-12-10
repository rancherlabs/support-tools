#!/usr/bin/env python3
"""Behavior tests for obfuscate_profiles.py."""

import contextlib
import gzip
import io
import ipaddress
import json
import os
import stat
import tempfile
import unittest

import obfuscate_profiles as obf


def string_field(text):
    raw = text.encode("utf-8")
    return obf.write_varint((6 << 3) | 2) + obf.write_varint(len(raw)) + raw


def varint_field(field, value):
    return obf.write_varint((field << 3) | 0) + obf.write_varint(value)


class ObfuscateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = os.path.join(self.tmp.name, "capture")
        self.map_path = os.path.join(self.tmp.name, "profile-obfuscation-map.json")
        os.makedirs(self.root)

    def inventory(self):
        return {
            "ip": ["10.1.2.3", "2001:db8::10"],
            "node": ["ip-10-1-2-3", "ip-10-1-2-3.example.com"],
            "ns": ["cattle-system", "default", "kube-system"],
            "pod": ["rancher-799f4c9f4-xk2pq"],
            "svc": ["kubernetes"],
            "sec": ["tls-rancher"],
            "user": ["alice"],
            "group": ["acme-devs"],
            "name": ["Production EU"],
        }

    def write(self, name, text):
        path = os.path.join(self.root, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def read(self, name):
        with open(os.path.join(self.root, name), encoding="utf-8") as handle:
            return handle.read()

    def run_obfuscate(self, inventory=None):
        obf.obfuscate_tree(self.root, self.map_path, inventory if inventory is not None else self.inventory())
        with open(self.map_path, encoding="utf-8") as handle:
            return json.load(handle)

    def test_addresses_ids_and_credentials(self):
        jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.signature1"
        self.write(
            "rancher-799f4c9f4-xk2pq.log",
            "\n".join(
                [
                    "dial 10.1.2.3:443 and 2001:db8::10 failed, local 127.0.0.1",
                    "node ip-10-1-2-3 via ip-10-1-2-3.example.com",
                    "namespace cattle-system pod rancher-799f4c9f4-xk2pq",
                    "using the default backend",
                    'request /v3/clusters/c-m-abcde/projects/p-fghij user u-12345',
                    'service account cattle-impersonation-u-b4qkhsnliz',
                    "cluster Production EU",
                    "Authorization: Bearer " + jwt,
                    "password=hunter2 token=anothersecret",
                    "AKIAIOSFODNN7EXAMPLE",
                    "management.cattle.io github.com/rancher/rancher/pkg/foo",
                    "stack trace stays at net/http.(*conn).serve",
                ]
            )
            + "\n",
        )
        mapping = self.run_obfuscate()
        name = mapping["entries"]["rancher-799f4c9f4-xk2pq"] + ".log"
        text = self.read(name)
        self.assertNotIn("10.1.2.3", text)
        self.assertNotIn("2001:db8::10", text)
        self.assertIn("127.0.0.1", text)
        self.assertNotIn("ip-10-1-2-3", text)
        self.assertNotIn("example.com", text)
        self.assertNotIn("cattle-system", text)
        self.assertNotIn("rancher-799f4c9f4-xk2pq", text)
        self.assertIn("using the default backend", text)
        self.assertIn("/v3/clusters/", text)
        self.assertIn("/projects/", text)
        self.assertNotIn("c-m-abcde", text)
        self.assertNotIn("p-fghij", text)
        self.assertNotIn("u-12345", text)
        self.assertNotIn("u-b4qkhsnliz", text)
        self.assertNotIn("Production EU", text)
        self.assertNotIn(jwt, text)
        self.assertNotIn("hunter2", text)
        self.assertNotIn("anothersecret", text)
        self.assertNotIn("AKIAIOSFODNN7EXAMPLE", text)
        self.assertIn("Bearer ***", text)
        self.assertIn("management.cattle.io", text)
        self.assertIn("github.com/rancher/rancher/pkg/foo", text)
        self.assertIn("net/http.(*conn).serve", text)
        self.assertNotIn("hunter2", json.dumps(mapping))
        self.assertNotIn(jwt, json.dumps(mapping))
        self.assertTrue(text.split("dial ", 1)[1].startswith("ip-"))
        mode = stat.S_IMODE(os.stat(self.map_path).st_mode)
        self.assertEqual(mode, 0o600)

    def test_audit_users_and_structural_default(self):
        self.write(
            "rancher-799f4c9f4-xk2pq-audit.log",
            "\n".join(
                [
                    '{"user":{"name":"alice","groups":["system:authenticated","acme-devs"]},"requestURI":"/apis/management.cattle.io/v3"}',
                    '{"username":"bob","namespace":"default"}',
                    "user=carol",
                ]
            )
            + "\n",
        )
        self.write(
            "pods-wide.txt",
            "NAMESPACE NAME\ndefault rancher-799f4c9f4-xk2pq\n",
        )
        mapping = self.run_obfuscate()
        audit_name = mapping["entries"]["rancher-799f4c9f4-xk2pq"] + "-audit.log"
        audit = self.read(audit_name)
        table = self.read("pods-wide.txt")
        self.assertNotIn("alice", audit)
        self.assertNotIn("bob", audit)
        self.assertNotIn("carol", audit)
        self.assertNotIn("acme-devs", audit)
        self.assertIn("system:authenticated", audit)
        self.assertIn("management.cattle.io", audit)
        self.assertNotIn('"default"', audit)
        self.assertNotIn("\ndefault ", "\n" + table)
        self.assertIn(mapping["entries"]["default"], table)
        self.assertIn(mapping["entries"]["rancher-799f4c9f4-xk2pq"], table)

    def test_tokens_stay_stable_across_runs(self):
        self.write("notes.log", "seen 10.9.8.7 at db.internal.example.com\n")
        first = self.run_obfuscate({"ip": [], "node": [], "ns": [], "pod": [], "svc": [], "sec": [], "user": [], "group": [], "name": []})
        first_text = self.read("notes.log")
        os.remove(os.path.join(self.root, "notes.log"))
        self.write("notes.log", "seen 10.9.8.7 at db.internal.example.com\n")
        second = self.run_obfuscate({"ip": [], "node": [], "ns": [], "pod": [], "svc": [], "sec": [], "user": [], "group": [], "name": []})
        self.assertEqual(first["entries"]["10.9.8.7"], second["entries"]["10.9.8.7"])
        self.assertEqual(first_text, self.read("notes.log"))
        self.assertFalse(second["entries"]["10.9.8.7"].startswith("10."))

    def test_pprof_string_table_and_unrelated_bytes(self):
        long_func = "github.com/rancher/rancher/" + ("pkg/" * 40) + "foo.Bar"
        profile = b"".join(
            [
                string_field(""),
                string_field(long_func),
                string_field("10.20.30.40"),
                string_field("ip-10-1-2-3"),
                varint_field(9, 123456789),
                obf.write_varint((2 << 3) | 2) + obf.write_varint(4) + b"\x01\x02\x03\x04",
            ]
        )
        self.assertGreater(len(long_func.encode("utf-8")), 127)
        path = os.path.join(self.root, "rancher-799f4c9f4-xk2pq-goroutine-2026-11-26T10_30_00")
        with open(path, "wb") as handle:
            handle.write(gzip.compress(profile))
        self.write("error-without-extension", "pods \"rancher-799f4c9f4-xk2pq\" not found on ip-10-1-2-3\n")
        untouched = os.path.join(self.root, "mystery.bin")
        blob = gzip.compress(b"\x00\x01not a profile")
        with open(untouched, "wb") as handle:
            handle.write(blob)
        mapping = self.run_obfuscate()
        renamed = [
            name
            for name in os.listdir(self.root)
            if "goroutine" in name
        ]
        self.assertEqual(len(renamed), 1)
        self.assertTrue(renamed[0].startswith("pod-"))
        with open(os.path.join(self.root, renamed[0]), "rb") as handle:
            rewritten = gzip.decompress(handle.read())
        strings = obf.profile_string_table(rewritten)
        self.assertEqual(strings[0], "")
        self.assertEqual(strings[1], long_func)
        self.assertNotIn("10.20.30.40", strings)
        self.assertNotIn("ip-10-1-2-3", strings)
        self.assertIn(b"\x01\x02\x03\x04", rewritten)
        self.assertIn(varint_field(9, 123456789), rewritten)
        error_name = mapping["entries"]["rancher-799f4c9f4-xk2pq"]
        error_files = [name for name in os.listdir(self.root) if name == error_name]
        self.assertEqual(error_files, [])
        loose = [
            name
            for name in os.listdir(self.root)
            if name not in renamed and name != "mystery.bin" and not name.endswith(".txt")
        ]
        self.assertTrue(loose)
        loose_text = self.read(loose[0])
        self.assertNotIn("rancher-799f4c9f4-xk2pq", loose_text)
        self.assertNotIn("ip-10-1-2-3", loose_text)
        with open(untouched, "rb") as handle:
            self.assertEqual(handle.read(), blob)

    def test_mapping_file_cannot_live_inside_the_capture(self):
        self.write("notes.log", "hello\n")
        with self.assertRaises(ValueError):
            obf.obfuscate_tree(self.root, os.path.join(self.root, "map.json"), {})

    def test_inventory_from_kubectl_json(self):
        docs = {
            ("get", "nodes"): {
                "items": [
                    {
                        "metadata": {
                            "name": "ip-10-1-2-3",
                            "labels": {"kubernetes.io/hostname": "worker-a.example.com"},
                        },
                        "status": {
                            "addresses": [
                                {"type": "InternalIP", "address": "10.1.2.3"},
                                {"type": "Hostname", "address": "worker-a.example.com"},
                            ]
                        },
                    }
                ]
            },
            ("get", "users.management.cattle.io"): {
                "items": [
                    {
                        "metadata": {"name": "u-12345"},
                        "displayName": "Alice Example",
                        "username": "alice",
                        "principalIds": ["local://u-12345"],
                    }
                ]
            },
            ("get", "groups.management.cattle.io"): {
                "items": [{"metadata": {"name": "github_org://acme"}, "displayName": "Acme"}]
            },
            ("get", "clusters.management.cattle.io"): {
                "items": [
                    {"metadata": {"name": "local"}, "spec": {"displayName": "local"}},
                    {"metadata": {"name": "c-m-abcde"}, "spec": {"displayName": "Production EU"}},
                ]
            },
            ("get", "projects.management.cattle.io"): {
                "items": [{"metadata": {"name": "p-fghij"}, "spec": {"displayName": "Platform"}}]
            },
        }

        names = {
            ("get", "ns"): ["cattle-system"],
            ("get", "pods", "-A"): ["rancher-799f4c9f4-xk2pq"],
            ("get", "svc", "-A"): ["kubernetes"],
            ("get", "secrets", "-A"): ["tls-rancher"],
        }

        def run(args):
            return docs.get(tuple(args))

        def lines(args):
            return names.get(tuple(args))

        inventory = obf.collect_inventory(run, lines)
        self.assertIn("10.1.2.3", inventory["ip"])
        self.assertIn("ip-10-1-2-3", inventory["node"])
        self.assertIn("worker-a.example.com", inventory["node"])
        self.assertIn("cattle-system", inventory["ns"])
        self.assertIn("rancher-799f4c9f4-xk2pq", inventory["pod"])
        self.assertIn("alice", inventory["user"])
        self.assertIn("u-12345", inventory["user"])
        self.assertIn("Production EU", inventory["name"])
        self.assertIn("c-m-abcde", inventory["name"])
        self.assertNotIn("local", inventory["name"])
        for value in inventory["ip"]:
            ipaddress.ip_address(value)

    def test_names_are_masked_on_every_cycle(self):
        """A map reused across cycles must not switch name substitution off."""
        body = "scheduled on ip-10-1-2-3 in cattle-system\n"
        self.write("rancher-799f4c9f4-xk2pq.log", body)
        first = self.run_obfuscate()
        pod_token = first["entries"]["rancher-799f4c9f4-xk2pq"]
        first_text = self.read(pod_token + ".log")

        os.remove(os.path.join(self.root, pod_token + ".log"))
        self.write("rancher-799f4c9f4-xk2pq.log", body)
        second = self.run_obfuscate()
        second_text = self.read(pod_token + ".log")

        for text in (first_text, second_text):
            self.assertNotIn("cattle-system", text)
            self.assertNotIn("ip-10-1-2-3", text)
        self.assertEqual(first["entries"]["cattle-system"], second["entries"]["cattle-system"])
        self.assertEqual(first_text, second_text)

    def test_inventory_failure_is_reported(self):
        def run(args):
            return None

        def lines(args):
            return None

        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            inventory = obf.collect_inventory(run, lines)
        self.assertEqual(inventory, {kind: [] for kind in obf.INVENTORY_ORDER})
        self.assertIn("inventory incomplete", stderr.getvalue())
        self.assertIn("kubectl get secrets -A", stderr.getvalue())

    def test_names_are_learned_from_the_capture_itself(self):
        self.write(
            "pods-wide.txt",
            "NAMESPACE NAME READY STATUS RESTARTS AGE IP NODE NOMINATED NODE READINESS GATES\n"
            "cattle-system rancher-799f4c9f4-xk2pq 1/1 Running 0 1d 10.42.0.8 ip-10-1-2-3 <none> <none>\n",
        )
        self.write(
            "top-nodes.txt",
            "NAME CPU(cores) CPU% MEMORY(bytes) MEMORY%\nip-10-9-8-7 100m 1% 100Mi 1%\n",
        )
        self.write(
            "rancher-799f4c9f4-xk2pq-describe.txt",
            "Name: rancher-799f4c9f4-xk2pq\nNamespace: cattle-system\nNode: ip-10-1-2-3/10.1.2.3\nIP: 10.42.0.8\n",
        )
        self.write(
            "rancher-799f4c9f4-xk2pq.log",
            "scheduled on ip-10-1-2-3 and ip-10-9-8-7 in cattle-system\n",
        )
        empty = {kind: [] for kind in ("ip", "node", "ns", "pod", "svc", "sec", "user", "group", "name")}
        mapping = self.run_obfuscate(empty)
        text = self.read(mapping["entries"]["rancher-799f4c9f4-xk2pq"] + ".log")
        wide = self.read("pods-wide.txt")
        self.assertNotIn("ip-10-1-2-3", text)
        self.assertNotIn("ip-10-9-8-7", text)
        self.assertNotIn("cattle-system", text)
        self.assertNotIn("rancher-799f4c9f4-xk2pq", wide)
        self.assertNotIn("10.42.0.8", wide)
        self.assertNotIn("10.1.2.3", wide)
        self.assertIn("1/1", wide)
        self.assertIn("Running", wide)

    def test_go_names_stay_when_a_service_is_named_rancher(self):
        frames = [
            "runtime.gopark",
            "runtime.memclrNoHeapPointers",
            "bytes.growSlice",
            "json.structEncoder.encode",
            "http.setRequestCancel",
            "net/http.(*conn).serve",
            "github.com/rancher/lasso/pkg/cache.(*deferredCache).Run",
            "/root/.cache/go/modcache/github.com/rancher/lasso@v0.2.9/pkg/cache/cache.go",
            "10.20.30.40",
            "ip-10-1-2-3",
        ]
        profile = b"".join(string_field(frame) for frame in [""] + frames)
        path = os.path.join(self.root, "rancher-799f4c9f4-xk2pq-goroutine-2026-11-26T10_30_00")
        with open(path, "wb") as handle:
            handle.write(gzip.compress(profile))
        self.write(
            "rancher-799f4c9f4-xk2pq.log",
            "\n".join(
                [
                    "goroutine parked in runtime.gopark",
                    "import github.com/rancher/rancher/pkg/foo",
                    "GET /v1/services/rancher",
                    "resource Deployment/cattle-system/rancher-webhook",
                    "binary /usr/bin/rancher state /var/lib/rancher",
                    "dial db.internal.example.com from 10.20.30.40",
                ]
            )
            + "\n",
        )
        inventory = self.inventory()
        inventory["svc"] = ["rancher", "kubernetes"]
        mapping = self.run_obfuscate(inventory)
        renamed = [name for name in os.listdir(self.root) if "goroutine" in name][0]
        with open(os.path.join(self.root, renamed), "rb") as handle:
            strings = obf.profile_string_table(gzip.decompress(handle.read()))
        for frame in frames[:-2]:
            self.assertIn(frame, strings)
        self.assertNotIn("10.20.30.40", strings)
        self.assertNotIn("ip-10-1-2-3", strings)
        log_name = mapping["entries"]["rancher-799f4c9f4-xk2pq"] + ".log"
        log = self.read(log_name)
        self.assertIn("runtime.gopark", log)
        self.assertIn("github.com/rancher/rancher/pkg/foo", log)
        self.assertNotIn("/v1/services/rancher", log)
        self.assertIn("/v1/services/" + mapping["entries"]["rancher"], log)
        self.assertNotIn("cattle-system", log)
        self.assertIn("Deployment/" + mapping["entries"]["cattle-system"] + "/rancher-webhook", log)
        self.assertIn("/usr/bin/rancher", log)
        self.assertIn("/var/lib/rancher", log)
        self.assertNotIn("db.internal.example.com", log)
        self.assertNotIn("10.20.30.40", log)

    def test_shell_script_embeds_the_same_obfuscator(self):
        directory = os.path.dirname(obf.__file__)
        script = os.path.join(directory, "continuous_profiling.sh")
        with open(obf.__file__, encoding="utf-8") as handle:
            source = handle.read()
        with open(script, encoding="utf-8") as handle:
            text = handle.read()
        start = text.index("<< 'END_OBFUSCATE_PROFILES'\n") + len("<< 'END_OBFUSCATE_PROFILES'\n")
        end = text.index("\nEND_OBFUSCATE_PROFILES\n", start)
        embedded = text[start:end] + "\n"
        self.assertEqual(embedded, source)
        compile(embedded, "continuous_profiling.sh", "exec")

    def test_loopback_ipv6_is_kept(self):
        self.write("notes.log", "bind ::1 and :: and fe80::1\n")
        self.run_obfuscate({"ip": [], "node": [], "ns": [], "pod": [], "svc": [], "sec": [], "user": [], "group": [], "name": []})
        text = self.read("notes.log")
        self.assertRegex(text, r"^bind ::1 and :: and ip-[0-9a-f]+\n$")


if __name__ == "__main__":
    unittest.main()
