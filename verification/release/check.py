"""Offline Windows release checks. No process launches except the Bash artifact gate."""

from contextlib import nullcontext
from itertools import product
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "windows/scripts"))
import check_registration as check


class Registry(dict):
    HKEY_CURRENT_USER = object()
    REG_SZ = 1

    def OpenKey(self, root, path):
        if root is not self.HKEY_CURRENT_USER or path not in self:
            raise FileNotFoundError(path)
        return nullcontext(self[path])

    def CreateKey(self, root, path):
        self.setdefault(path, {})
        return self.OpenKey(root, path)

    def QueryInfoKey(self, key):
        return 0, len(key), 0

    def EnumValue(self, key, index):
        name = list(key)[index]
        return name, key[name], self.REG_SZ

    def QueryValueEx(self, key, name):
        if name not in key:
            raise FileNotFoundError(name)
        return key[name], self.REG_SZ

    def SetValueEx(self, key, name, reserved, kind, value):
        key[name] = value


class Registration(unittest.TestCase):
    app = r"C:\Test Folder\WhisperJot.exe"
    scheme = fr"Software\Classes\{check.SCHEME}"
    capabilities = r"Software\Microsoft\WindowsAppRuntimeApplications\App.abc\Capabilties"
    associations = capabilities + r"\UrlAssociations"
    prog_id = "App.abc.Protocol"
    prog_key = fr"Software\Classes\{prog_id}"
    command = prog_key + r"\shell\open\command"

    def registry(self):
        return Registry({
            self.scheme: {"URL Protocol": ""},
            r"Software\RegisteredApplications": {"App.abc": self.capabilities, "Other": r"Software\Other"},
            self.associations: {check.SCHEME: self.prog_id},
            self.prog_key: {},
            self.command: {"": f'{self.app} "----ms-protocol:%1"'},
        })

    def test_setup_must_register_the_installed_handler(self):
        for path in (self.scheme, self.associations, self.command):
            with self.subTest(path=path), self.assertRaises(RuntimeError):
                reg = self.registry()
                del reg[path]
                check.installed(reg, self.app)
        for command in (f'{self.app}.other "----ms-protocol:%1"', f'{self.app} "----ms-protocol:"'):
            with self.subTest(command=command), self.assertRaises(RuntimeError):
                reg = self.registry()
                reg[self.command][""] = command
                check.installed(reg, self.app)

    def test_sign_in_must_be_opt_in(self):
        reg = self.registry()
        reg[check.RUN] = {check.NAME: "existing"}
        with self.assertRaisesRegex(RuntimeError, "existing"):
            check.installed(reg, self.app)
        self.assertEqual(reg[check.RUN][check.NAME], "existing")

    def test_missing_seed_cannot_pass_as_cleanup(self):
        reg = self.registry()
        reg.SetValueEx = lambda *args: None
        with self.assertRaisesRegex(RuntimeError, "seed"):
            check.installed(reg, self.app)

    def test_uninstall_must_remove_each_owned_entry(self):
        for survivor in (None, self.associations, self.prog_key, check.RUN):
            with self.subTest(survivor=survivor):
                reg = self.registry()
                handler = check.installed(reg, self.app)
                self.assertEqual(handler, (self.associations, self.prog_id))
                self.assertEqual(reg[check.RUN][check.NAME], f'"{self.app}"')
                if survivor != self.associations:
                    del reg[self.associations][check.SCHEME]
                if survivor != self.prog_key:
                    del reg[self.prog_key], reg[self.command]
                if survivor != check.RUN:
                    del reg[check.RUN][check.NAME]
                if survivor:
                    with self.assertRaises(RuntimeError):
                        check.removed(reg, *handler)
                else:
                    check.removed(reg, *handler)


class Downloads(unittest.TestCase):
    workflow = (ROOT / ".github/workflows/release.yml").read_text()
    gate = textwrap.dedent(workflow.split("- name: Verify downloads", 1)[1]
                           .split("run: |", 1)[1].split("sha256sum --", 1)[0])

    def accepts(self, arch, package, files, tag="v1.2.3", windows="success"):
        with tempfile.TemporaryDirectory() as dist:
            for name, data in files.items():
                (Path(dist) / name).write_bytes(data)
            result = subprocess.run(
                ["bash", "-e", "-c", self.gate], cwd=dist, capture_output=True,
                env=dict(os.environ, WINDOWS_ARCH=arch, WINDOWS_FORMAT=package, RELEASE_TAG=tag,
                         WINDOWS_RESULT=windows, MACOS_RESULT="skipped"))
            return result.returncode == 0

    def test_tag_and_manual_selections(self):
        for arch, package in product(("x64", "arm64", "both"), ("Exe", "Msix", "All")):
            with self.subTest(arch=arch, package=package):
                arches = ("x64", "arm64") if arch == "both" else (arch,)
                suffixes = {"Exe": ["-setup.exe"], "Msix": [".msix"], "All": ["-setup.exe", ".msix"]}
                files = {f"WhisperJot-1.2.3-{a}{s}": b"data" for a, s in product(arches, suffixes[package])}
                self.assertTrue(self.accepts(arch, package, files))
                self.assertTrue(self.accepts(arch, package, files, "1.2.3"))
                self.assertFalse(self.accepts(arch, package, files, "v1.2.4"))
                for missing in files:
                    self.assertFalse(self.accepts(arch, package, {k: v for k, v in files.items() if k != missing}))
                    self.assertFalse(self.accepts(arch, package, {**files, missing: b""}))
                self.assertFalse(self.accepts(arch, package, {**files, "older-setup.exe": b"old"}))
        self.assertTrue(self.accepts("both", "Exe", {}, windows="skipped"))


if __name__ == "__main__":
    unittest.main()
