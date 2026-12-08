"""Dependency and package-metadata tests; no macOS installation is performed."""
import importlib.util
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

PROJECT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("prepare_installer", PROJECT / "scripts/prepare-installer.py")
PREPARE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PREPARE)
REQUIREMENTS = json.loads((PROJECT / "installer/requirements.json").read_text())


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="ArgyllStudio-installer-tests-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.project = self.root / "project"
        contents = self.project / "dist/Argyll Studio.app/Contents"
        contents.mkdir(parents=True)
        shutil.copy2(PROJECT / "Resources/Info.plist", contents / "Info.plist")
        (self.project / "installer").symlink_to(PROJECT / "installer", target_is_directory=True)
        self.bin = self.root / "Homebrew bin"
        self.bin.mkdir()
        self.config = dict(REQUIREMENTS, directories=[str(self.bin)])
        self.output = self.generate(self.config, "fixture")

    def generate(self, config, name):
        path = self.root / (name + ".json")
        path.write_text(json.dumps(config))
        output = self.root / name
        PREPARE.prepare(self.project, output, "arm64", path)
        return output

    def complete_installation(self):
        for tool in REQUIREMENTS["tools"]:
            file = self.bin / tool
            # The checker must never execute these, especially as Installer's root user.
            file.write_text("#!/bin/sh\ntouch " + str(self.root / "executed") + "\nexit 99\n")
            file.chmod(0o755)

    def preinstall(self, output=None, target="/"):
        return subprocess.run(["/bin/bash", str((output or self.output) / "scripts/preinstall"), "test.pkg", "/", target], capture_output=True, text=True)

    def gui_check(self, output, files, version="27.2"):
        if shutil.which("node") is None:
            self.skipTest("Node.js is needed only to test Installer's JavaScript")
        script = r'''
const fs = require('fs'), vm = require('vm');
const files = new Set(JSON.parse(process.argv[2]));
const context = {my: {result: {}}, system: {
    files: {fileExistsAtPath: path => files.has(path)},
    version: {ProductVersion: process.argv[3]},
    compareVersions: (a, b) => {
        const x = a.split('.').map(Number), y = b.split('.').map(Number);
        for (let i = 0; i < Math.max(x.length, y.length); i++) {
            if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) - (y[i] || 0);
        }
        return 0;
    }
}};
vm.createContext(context);
vm.runInContext(fs.readFileSync(process.argv[1], 'utf8'), context);
process.stdout.write(JSON.stringify({allowed: context.installationCheck(), directory: context.findArgyllDirectory(), result: context.my.result}));
'''
        result = subprocess.run(["node", "-e", script, str(output / "installation-check.js"), json.dumps(files), version], check=True, capture_output=True, text=True)
        return json.loads(result.stdout)

    def test_gui_accepts_apple_silicon_intel_and_unlinked_homebrew(self):
        output = self.generate(REQUIREMENTS, "standard")
        for directory in REQUIREMENTS["directories"]:
            with self.subTest(directory=directory):
                result = self.gui_check(output, [directory + "/" + t for t in REQUIREMENTS["tools"]])
                self.assertTrue(result["allowed"])
                self.assertEqual(result["directory"], directory)

    def test_gui_allows_missing_and_incomplete_optional_argyll_installations(self):
        for tools in ([], [str(self.bin / t) for t in REQUIREMENTS["tools"][:-1]]):
            result = self.gui_check(self.output, tools)
            self.assertTrue(result["allowed"])
            self.assertIsNone(result["directory"])

    def test_gui_blocks_an_unsupported_macos(self):
        result = self.gui_check(self.output, [str(self.bin / t) for t in REQUIREMENTS["tools"]], "13.6")
        self.assertFalse(result["allowed"])
        self.assertIn("14.0", result["result"]["message"])

    def test_preinstall_accepts_complete_paths_with_spaces_without_running_tools(self):
        self.complete_installation()
        result = self.preinstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(str(self.bin), result.stdout)
        self.assertFalse((self.root / "executed").exists())

    def test_preinstall_accepts_missing_and_nonexecutable_optional_tools(self):
        self.complete_installation()
        (self.bin / "spotread").chmod(0o644)
        result = self.preinstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Optional ArgyllCMS tools unavailable", result.stdout)
        (self.bin / "spotread").unlink()
        self.assertEqual(self.preinstall().returncode, 0)

    def test_preinstall_detects_usable_symlinks_without_blocking_on_broken_links(self):
        self.complete_installation()
        keg = self.root / "keg"
        self.bin.rename(keg)
        self.bin.mkdir()
        for tool in REQUIREMENTS["tools"]:
            (self.bin / tool).symlink_to(keg / tool)
        self.assertEqual(self.preinstall().returncode, 0)
        (keg / "spotread").unlink()
        result = self.preinstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Optional ArgyllCMS tools unavailable", result.stdout)

    def test_preinstall_rejects_other_installation_volumes(self):
        self.complete_installation()
        result = self.preinstall(target="/Volumes/Other Mac")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("startup disk", result.stderr)

    def test_package_installs_to_applications_instead_of_relocating_a_source_build(self):
        with (self.output / "components.plist").open("rb") as stream:
            component = plistlib.load(stream)[0]
        self.assertFalse(component["BundleIsRelocatable"])
        self.assertEqual(component["RootRelativeBundlePath"], "Applications/Argyll Studio.app")
        distribution = ET.parse(self.output / "Distribution.xml").getroot()
        self.assertEqual(distribution.find("options").get("hostArchitectures"), "arm64")
        self.assertEqual(distribution.find("domains").get("enable_anywhere"), "false")
        self.assertEqual(distribution.find("installation-check").get("script"), "installationCheck()")
        self.assertEqual(distribution.find("pkg-ref/must-close/app").get("id"), "local.argyllstudio.app")
        self.assertEqual(distribution.find("script").text, (self.output / "installation-check.js").read_text())

    def test_actual_homebrew_dependency_check(self):
        installed = next((directory for directory in REQUIREMENTS["directories"] if all((Path(directory) / t).is_file() and (Path(directory) / t).stat().st_mode & 0o111 for t in REQUIREMENTS["tools"])), None)
        if installed is None:
            self.skipTest("ArgyllCMS is not installed on this test host")
        output = self.generate(REQUIREMENTS, "actual-host")
        result = self.preinstall(output=output)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(installed, result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
