"""The unattended installer image (installer/): what goes into it, and its disk guard.

    python3 -m unittest discover -s tests

Building a real image needs xorriso and a Debian ISO, so these tests check the
files the image is made from (--tree-only) and run the guard (early.sh) against
a stand-in /dev/disk/by-id. Needs bash, sh, openssl.
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INST = ROOT / "installer"
PIN = "sha256//" + "A" * 43 + "="


class Installer(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="pb-inst-"))
        self.hash = self.tmp / "hash"
        self.hash.write_text("$6$salt$" + "x" * 86 + "\n")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def build(self, *extra, tree="tree"):
        args = ["bash", str(INST / "make-installer.sh"), "--server", "https://192.0.2.10:8443", "--pin", PIN,
                "--hostname", "web1", "--disk", "nvme-Model_SERIAL1", "--password-hash-file", str(self.hash),
                "--tree-only", str(self.tmp / tree), *extra]
        return subprocess.run(args, capture_output=True, text=True)

    def test_tree_has_everything_filled_in(self):
        r = self.build("--keep-mount", "LABEL=srv:/srv", "--payload-args", "web1 --yes", "--timezone", "Asia/Kolkata")
        self.assertEqual(r.returncode, 0, r.stderr)
        t = self.tmp / "tree"
        for f in ("preseed.cfg", "grub.cfg", "isolinux.cfg", "pb/settings", "pb/firstboot.conf", "pb/early.sh",
                  "pb/late.sh", "pb/firstboot.sh", "pb/purrbrews-firstboot.service"):
            self.assertTrue((t / f).is_file(), f)
        pre = (t / "preseed.cfg").read_text()
        self.assertNotRegex(pre, r"@(HOSTNAME|MIRROR|USER|TIMEZONE|PASSWORD_HASH)@")
        self.assertIn("d-i netcfg/hostname string web1", pre)
        self.assertIn("d-i time/zone string Asia/Kolkata", pre)
        self.assertIn("d-i passwd/user-password-crypted password " + self.hash.read_text().strip(), pre)
        self.assertIn("d-i passwd/root-login boolean false", pre)
        self.assertIn("partman/early_command string sh /pb/early.sh", pre)
        self.assertIn("preseed/late_command string sh /pb/late.sh", pre)
        settings = (t / "pb/settings").read_text()
        self.assertIn("DISK_ID=nvme-Model_SERIAL1", settings)
        self.assertIn('MOUNTS_KEEP="LABEL=srv:/srv"', settings)
        self.assertIn("Install web1, ERASING disk nvme-Model_SERIAL1", (t / "grub.cfg").read_text())
        self.assertIn("set default=0", (t / "grub.cfg").read_text())
        out = subprocess.run(["bash", "-c", f'. "{t}/pb/firstboot.conf"; printf "%s|%s|%s|%s" "$SERVER" "$PIN" "$PB_HOSTNAME" "$PAYLOAD_ARGS"'],
                             capture_output=True, text=True).stdout
        self.assertEqual(out, f"https://192.0.2.10:8443|{PIN}|web1|web1 --yes")

    def test_ask_makes_not_installing_the_default(self):
        r = self.build("--ask")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("set default=1", (self.tmp / "tree/grub.cfg").read_text())
        self.assertIn("default local", (self.tmp / "tree/isolinux.cfg").read_text())

    def test_each_build_has_its_own_id(self):
        self.build(tree="a"); self.build(tree="b")
        ids = [next(l for l in (self.tmp / d / "pb/settings").read_text().splitlines() if l.startswith("BUILD_ID="))
               for d in ("a", "b")]
        self.assertNotEqual(ids[0], ids[1])

    def test_bad_input_is_refused(self):
        cases = {
            "--pin": "sha256//short",
            "--disk": "nvme-Model_SERIAL1-part1",
            "--hostname": "bad_name",
            "--payload-args": "x; rm -rf /",
            "--bootstrap-args": "--only user -- evil",
            "--keep-mount": "LABEL=srv:/../etc",
            "--server": "http://192.0.2.10:8443",
        }
        for opt, val in cases.items():
            r = self.build(opt, val)
            self.assertNotEqual(r.returncode, 0, f"{opt} {val} was accepted")
        self.hash.write_text("not a hash\n")
        self.assertNotEqual(self.build().returncode, 0)

    def test_scripts_parse(self):
        for f in ("make-installer.sh", "firstboot.sh"):
            self.assertEqual(subprocess.run(["bash", "-n", str(INST / f)]).returncode, 0, f)
        for f in ("early.sh", "late.sh"):                  # the installer has busybox sh, not bash
            self.assertEqual(subprocess.run(["sh", "-n", str(INST / f)]).returncode, 0, f)


@unittest.skipUnless(shutil.which("xorriso") and shutil.which("cpio"), "xorriso or cpio not installed")
class Image(unittest.TestCase):
    """A real build and --verify, on a stand-in ISO laid out like a Debian netinst (UEFI boot entry only)."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="pb-img-"))
        src = self.tmp / "src"
        for d in ("install.amd", "boot/grub"):
            (src / d).mkdir(parents=True)
        (src / "install.amd/vmlinuz").write_bytes(b"kernel")
        ird = self.tmp / "ird"; ird.mkdir(); (ird / "init").write_text("#!/bin/sh\n")
        subprocess.run(f'cd "{ird}" && find . | cpio -o -H newc --quiet | gzip > "{src}/install.amd/initrd.gz"',
                       shell=True, check=True)
        (src / "boot/grub/grub.cfg").write_text("menuentry original {}\n")
        (src / "boot/grub/efi.img").write_bytes(b"\0" * 1474560)
        self.iso = self.tmp / "netinst.iso"
        subprocess.run(["xorriso", "-as", "mkisofs", "-quiet", "-r", "-o", str(self.iso), "-e", "boot/grub/efi.img",
                        "-no-emul-boot", str(src)], check=True, capture_output=True)
        self.hash = self.tmp / "hash"; self.hash.write_text("$6$salt$" + "x" * 86 + "\n")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def mk(self, *args):
        return subprocess.run(["bash", str(INST / "make-installer.sh"), *args], capture_output=True, text=True)

    def test_build_then_verify(self):
        out = self.tmp / "web1.iso"
        r = self.mk("--iso", str(self.iso), "--out", str(out), "--server", "https://192.0.2.10:8443", "--pin", PIN,
                    "--hostname", "web1", "--disk", "nvme-Model_SERIAL1", "--password-hash-file", str(self.hash),
                    "--payload-args", "web1 --yes")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("passed. When booted it will:", r.stdout)       # every build verifies its result
        v = self.mk("--verify", str(out))
        self.assertEqual(v.returncode, 0, v.stdout + v.stderr)
        self.assertIn("install   web1", v.stdout)
        self.assertIn("ERASE     /dev/disk/by-id/nvme-Model_SERIAL1, and no other disk", v.stdout)
        self.assertIn(PIN, v.stdout)
        self.assertIn("payload web1 --yes", v.stdout)
        self.assertNotIn("x" * 20, v.stdout)                          # the hash is checked, never printed

    def test_an_image_it_did_not_make_fails(self):
        v = self.mk("--verify", str(self.iso))
        self.assertNotEqual(v.returncode, 0)
        self.assertIn("DISK_ID is not in the image", v.stdout)


class DiskGuard(unittest.TestCase):
    """early.sh decides whether this machine may be erased; PB_TEST makes it exit instead of powering off."""

    def setUp(self):
        self.t = Path(tempfile.mkdtemp(prefix="pb-guard-"))
        for d in ("byid", "dev", "bin"):
            (self.t / d).mkdir()
        for f in ("nvme0n1", "nvme0n1p1", "sdb"):
            (self.t / "dev" / f).touch()
        os.symlink(self.t / "dev/nvme0n1", self.t / "byid/nvme-Model_SERIAL1")
        self.settings("nvme-Model_SERIAL1", "1234abcd")
        (self.t / "mounts").write_text("/dev/sr0 /cdrom iso9660 ro 0 0\n")
        self.blkid('echo "$1: TYPE=\\"ext4\\""')

    def tearDown(self):
        shutil.rmtree(self.t, ignore_errors=True)

    def settings(self, disk, build):
        (self.t / "settings").write_text(f"DISK_ID={disk}\nBUILD_ID={build}\n")

    def blkid(self, body):
        p = self.t / "bin/blkid"
        p.write_text("#!/bin/sh\n" + body + "\n"); p.chmod(0o755)

    def run_guard(self):
        env = dict(os.environ, PB_TEST="1", PB_SETTINGS=str(self.t / "settings"), PB_BYID_DIR=str(self.t / "byid"),
                   PB_SYS_BLOCK=str(self.t / "sys"),
                   PB_MOUNTS=str(self.t / "mounts"), PATH=f"{self.t / 'bin'}:{os.environ['PATH']}")
        return subprocess.run(["sh", str(INST / "early.sh")], capture_output=True, text=True, env=env)

    def test_the_named_disk_is_chosen(self):
        r = self.run_guard()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"target {self.t}/dev/nvme0n1", r.stdout)

    def test_another_machine_is_left_alone(self):
        self.settings("nvme-Other_SERIAL9", "1234abcd")
        r = self.run_guard()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("not in this machine", r.stderr)

    def test_a_stick_left_in_does_not_install_twice(self):
        self.blkid('case "$1" in *p1) echo "$1: LABEL=\\"pb-1234abcd\\"";; *) echo "$1: PTTYPE=\\"gpt\\"";; esac')
        r = self.run_guard()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("already installed by this stick", r.stderr)
        self.settings("nvme-Model_SERIAL1", "99990000")        # a new build may install again
        self.assertEqual(self.run_guard().returncode, 0)

    def test_a_stick_left_in_is_seen_without_blkid(self):
        """The label is read from the ext4 superblock, so an installer whose blkid can't read ext4 still stops."""
        self.blkid("exit 1")
        part = self.t / "dev/nvme0n1p1"
        with open(part, "wb") as f:
            f.write(b"\0" * 1144 + b"pb-1234abcd" + b"\0" * 5 + b"\0" * 900)
        r = self.run_guard()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("already installed by this stick", r.stderr)

    def test_a_missing_disk_lists_the_disks_there_are(self):
        self.settings("unknown", "1234abcd")
        os.symlink(self.t / "dev/nvme0n1p1", self.t / "byid/nvme-Model_SERIAL1-part1")
        os.symlink(self.t / "dev/sdb", self.t / "byid/usb-Stick_X-0:0")
        os.symlink(self.t / "dev/nvme0n1", self.t / "byid/nvme-eui.0025385")
        (self.t / "sys/nvme0n1").mkdir(parents=True)
        (self.t / "sys/nvme0n1/size").write_text("1953525168\n")
        r = self.run_guard()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("nothing was written", r.stderr)
        self.assertIn("nvme-Model_SERIAL1  (nvme0n1, 1000 GB)", r.stderr)
        self.assertIn("usb-Stick_X-0:0  (sdb)", r.stderr)
        self.assertNotIn("-part1", r.stderr)
        self.assertNotIn("eui", r.stderr)

    def test_never_the_installer_medium(self):
        (self.t / "mounts").write_text(f"{self.t}/dev/nvme0n1 /cdrom vfat ro 0 0\n")
        r = self.run_guard()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("installer stick itself", r.stderr)


if __name__ == "__main__":
    unittest.main()
