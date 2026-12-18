"""Offline installer tests. Run with python3 -m unittest discover -s tests."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class Installer(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for directory in ("etc/init.d", "etc/config", "etc/rc.d", "etc/tailscale",
                          "usr/bin", "tmp", "mock", "lib/upgrade/keep.d"):
            (self.root / directory).mkdir(parents=True)
        self.write("etc/openwrt_version", "test")
        self.write("etc/config/tailscaled.state", "old identity")
        self.write("etc/tailscale/extra", "saved")
        self.write("etc/init.d/tailscale", 'echo "$1" >> service.log', True)
        for name in ("K1tailscale", "S99tailscale"):
            (self.root / "etc/rc.d" / name).symlink_to("../init.d/tailscale")
        for name in ("tailscale", "tailscaled"):
            (self.root / "usr/bin" / name).symlink_to("tailscale.combined")
        self.write("usr/bin/tailscale.combined", """
case "$1" in
 version) echo 1.0 ;;
 status) echo '{"BackendState":"Running"}' ;;
 ip) echo 100.64.0.14 ;;
 up|set) echo unexpected > up.log; exit 1 ;;
esac
""", True)
        # Run against a temporary filesystem, never the host's /etc or /usr.
        source = (Path(__file__).resolve().parents[1] / "install.sh").read_text()
        source = source.replace('-C / ', '-C "$PWD" ').replace('-C / ||', '-C "$PWD" ||')
        source = source.replace('$WORK/staging$path', '$WORK/staging${path#"$PWD"}').replace('$WORK/staging$BIN', '$WORK/staging${BIN#"$PWD"}').replace('$WORK/staging$INIT', '$WORK/staging${INIT#"$PWD"}')
        source = source.replace('${path#/}', '${path#"$PWD"/}')
        for prefix in ("/tmp/", "/etc/", "/usr/bin/", "/lib/upgrade/"):
            source = source.replace(prefix, str(self.root) + prefix)
        source = source.replace("$WORK/staging" + str(self.root), "$WORK/staging")
        source = source.replace("-c /dev/net/tun", "-f tun")
        self.write("tun", "")
        self.write("install.sh", source)
        self.mock("apk", '[ "$3" != tailscale ] && [ "$3" != tailscaled ]')
        self.mock("sysupgrade", """
test "$1" = -l || exit 1
while read -r f; do find "$f" ! -name "${OMIT:-none}" ! -type d; done < lib/upgrade/keep.d/openwrt-smaller-tailscale
""")
        self.mock("uname", "echo aarch64")
        self.mock("sleep", "exit 0")
        self.mock("uci", """
case "$*" in
 "show firewall") printf 'firewall.@zone[0]=zone\\nfirewall.f1=forwarding\\nfirewall.f2=forwarding\\n' ;;
 *zone*name) echo tailscale ;;
 *f1.src|*f2.dest) echo tailscale ;;
 *f2.src|*f1.dest) echo lan ;;
 *get*network.tailscale) echo interface ;;
 *) echo "$*" >> uci.log; exit 1 ;;
esac
""")
        self.mock("curl", """
while [ "$1" != -o ]; do shift; done
case "$3" in https:*) cp release.json "$2" ;; *) cp asset.tgz "$2" ;; esac
""")
        self.write("mock/jsonfilter", """#!/usr/bin/env python3
import json, sys, re
args = sys.argv
data = json.load(open(args[args.index('-i')+1]) if '-i' in args else sys.stdin)
for i, arg in enumerate(args):
    if arg != '-e':
        continue
    value = data
    try:
        for key in re.findall(r'[\\w-]+', args[i+1]):
            value = value[int(key)] if key.isdigit() else value[key]
        print(value)
    except (KeyError, IndexError):
        pass
""")
        (self.root / "mock/jsonfilter").chmod(0o755)
        self.keep = self.root / "lib/upgrade/keep.d/openwrt-smaller-tailscale"

    def mock(self, name, body):
        self.write("mock/" + name, body, True)

    def write(self, name, data, executable=False):
        path = self.root / name
        path.write_text(("#!/bin/sh\n" if executable else "") + data)
        if executable:
            path.chmod(0o755)

    def invoke(self, *args, ok=True, **extra):
        env = dict(os.environ, PATH=f"{self.root}/mock:{self.root}/usr/bin:/usr/bin:/bin",
                   TAILSCALE_LOGIN_SERVER="")
        result = subprocess.run(["sh", "install.sh", *args], cwd=self.root,
                                env={**env, **extra}, capture_output=True, timeout=15)
        self.assertEqual(result.returncode == 0, ok, (result.stdout, result.stderr))

    def test_preservation(self):
        self.invoke("--enable-sysupgrade")
        first = self.keep.stat().st_ino
        self.invoke("--enable-sysupgrade")
        self.assertEqual(first, self.keep.stat().st_ino)
        self.assertIn(str(self.keep), self.keep.read_text().splitlines())
        self.invoke("--check-sysupgrade", OMIT="tailscaled", ok=False)
        self.invoke("--check-sysupgrade", OMIT="extra", ok=False)
        self.write("manifest", '{"manifest":{"kmod-tun":"1"}}')
        self.invoke("--check-sysupgrade", "manifest")
        for packages in ({}, {"tailscale": "1", "kmod-tun": "1"}):
            self.write("manifest", json.dumps({"manifest": packages}))
            self.invoke("--check-sysupgrade", "manifest", ok=False)
        self.invoke("--disable-sysupgrade")
        self.assertFalse(self.keep.exists())
        self.assertFalse((self.root / "service.log").exists())

    def release(self, version="1.0", digest=None, arch="arm64"):
        name = f"tailscale_{version}_{arch}.tar.gz"
        self.write("release.json", json.dumps({"tag_name": "v" + version, "assets": [
            {"name": name, "browser_download_url": "asset", "digest": digest}]}))

    def test_existing_zone_and_prefs(self):
        self.release()
        self.invoke()
        self.assertTrue(self.keep.exists())
        self.assertFalse((self.root / "uci.log").exists())
        self.assertFalse((self.root / "up.log").exists())

    def test_legacy_variable_leaves_saved_routes_unchanged(self):
        self.release()
        saved = '{"AdvertiseRoutes":["192.168.77.0/24"]}'
        self.write("etc/config/tailscaled.state", saved)
        self.invoke(TAILSCALE_ADVERTISE_ROUTE="10.0.0.0/24")
        self.assertFalse((self.root / "up.log").exists())
        self.assertEqual((self.root / "etc/config/tailscaled.state").read_text(), saved)

    def test_asset_checks_before_stop(self):
        self.write("asset.tgz", "broken")
        for arch, digest in (("arm", None), ("arm64", None), ("arm64", "sha256:bad")):
            self.release("2.0", digest, arch)
            self.invoke(ok=False)
        self.assertFalse((self.root / "service.log").exists())

    def test_rollback_after_start(self):
        binary = self.root / "usr/bin/tailscale.combined"
        original = binary.read_bytes()
        binary.write_text("#!/bin/sh\nexit 1\n")
        subprocess.run(["tar", "-czf", "asset.tgz", "usr/bin", "etc/init.d"],
                       cwd=self.root, check=True)
        binary.write_bytes(original)
        digest = hashlib.sha256((self.root / "asset.tgz").read_bytes()).hexdigest()
        self.release("2.0", "sha256:" + digest)
        self.invoke(ok=False)
        self.assertEqual(binary.read_bytes(), original)
        self.assertTrue((self.root / "usr/bin/tailscaled").is_symlink())
        self.assertEqual((self.root / "service.log").read_text().splitlines(),
                         ["stop", "start", "stop", "start"])

    def test_reinstall_with_saved_identity(self):
        subprocess.run(["tar", "-czf", "asset.tgz", "usr/bin", "etc/init.d"],
                       cwd=self.root, check=True)
        for path in (self.root / "usr/bin").iterdir():
            path.unlink()
        digest = hashlib.sha256((self.root / "asset.tgz").read_bytes()).hexdigest()
        self.release("2.0", "sha256:" + digest)
        self.invoke()
        self.assertTrue(self.keep.exists())
        self.assertTrue((self.root / "usr/bin/tailscaled").is_file())
        self.assertFalse((self.root / "up.log").exists())
        self.assertEqual((self.root / "etc/config/tailscaled.state").read_text(), "old identity")
