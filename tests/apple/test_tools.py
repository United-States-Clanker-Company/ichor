"""Check product and runtime selection without Xcode, Simulator or installed apps."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import call, patch

import products
import resources

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ios"))
import run


class ProductTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        directories = patch.object(products, "PRODUCTS", self.root)
        directories.start()
        self.addCleanup(directories.stop)

    def builds(self, configuration, *dates):
        apps = []
        for name, date in zip(("Ichor", "Ichor Experimental"), dates):
            app = self.root / configuration / (name + ".app")
            app.mkdir(parents=True, exist_ok=True)
            (app / name).touch()
            os.utime(app / name, (date, date))
            apps.append(app)
        return apps

    def test_newest_pair_per_sdk_even_after_partial_rebuild(self):
        self.builds("Debug-iphonesimulator", 15, 10)
        simulator = self.builds("Release-iphonesimulator", 12, 13)
        device = self.builds("Debug-iphoneos", 10, 11)
        self.builds("Release-iphoneos", 16)
        self.assertEqual(list(products.defaults()), [Path(".build/Ichor.app"), *simulator, *device])

    def test_incomplete_outputs_do_not_mix_configurations(self):
        self.builds("Debug-iphonesimulator", 14)
        self.builds("Release-iphonesimulator", 15)
        with self.assertRaisesRegex(ValueError, "No iphonesimulator configuration"):
            list(products.defaults())

    def test_missing_executable_is_left_for_the_audit(self):
        self.builds("Debug-iphonesimulator", 10, 11)
        pair = self.builds("Release-iphonesimulator", 14, 15)
        (pair[0] / "Ichor").unlink()
        self.builds("Release-iphoneos", 11, 12)
        self.assertEqual(list(products.defaults())[1:3], pair)


class DownloadTests(unittest.TestCase):
    def test_checksum_identifies_one_versioned_apple_silicon_image(self):
        with tempfile.TemporaryDirectory() as temp:
            checksum = Path(temp) / "download.sha256"
            digest = "ab" * 32
            name = "Ichor-10.2.31-macos-arm64.dmg"
            checksum.write_text(f"{digest}  {name}\n")
            self.assertEqual(resources.checksum(checksum), (digest, name))
            for invalid in ("Ichor.dmg", "Ichor-v1.2.3-macos-arm64.dmg", "Ichor-1.2-macos-arm64.dmg",
                            "Ichor-1.2.3-macos-x86_64.dmg", "../" + name, f"{name}\n{digest}  {name}"):
                with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                    checksum.write_text(f"{digest}  {invalid}\n")
                    resources.checksum(checksum)


class RuntimeTests(unittest.TestCase):
    def test_cleanup_after_simulator_shutdown(self):
        with patch.object(run, "simctl") as simctl:
            run.remove_test_apps("device", "standard", "experimental")
            self.assertEqual(simctl.call_args_list, [
                call("bootstatus", "device", "-b"),
                call("uninstall", "device", "standard"),
                call("uninstall", "device", "experimental"),
            ])

    def test_cleanup_cannot_silently_reuse_an_installation(self):
        with patch.object(run, "simctl", side_effect=["", OSError("device unavailable")]):
            with self.assertRaisesRegex(OSError, "device unavailable"):
                run.remove_test_apps("device", "app")

    def runtime(self, version, *models):
        return {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-"),
                "name": "iOS " + version, "version": version, "isAvailable": True,
                "supportedDeviceTypes": [{"identifier": run.device_type(model)} for model in models]}

    def select(self, models, *runtimes):
        with patch.object(run, "simctl", return_value=json.dumps({"runtimes": runtimes})) as inventory:
            selected = run.runtimes_for(models)
            inventory.assert_called_once_with("list", "runtimes", "-j")
            return selected

    def test_newest_compatible_runtime_for_each_model(self):
        both = self.runtime("26.2", "phone", "compact")
        latest = self.runtime("27.3", "phone")
        self.assertEqual(self.select(["phone", "compact"], both, latest), {"phone": latest, "compact": both})

    def test_older_inventory_without_model_list(self):
        runtime = self.runtime("17.5")
        del runtime["supportedDeviceTypes"]
        self.assertEqual(self.select(["compact"], runtime), {"compact": runtime})

    def test_unavailable_command_line_tools(self):
        with patch.object(run, "simctl", side_effect=FileNotFoundError("xcrun")):
            with self.assertRaisesRegex(SystemExit, "Select full Xcode"):
                run.runtimes_for(["phone"])

    def test_missing_runtime_and_model_diagnostics(self):
        unavailable = dict(self.runtime("27.3", "phone"), isAvailable=False)
        with self.assertRaisesRegex(SystemExit, "iOS 17 or newer"):
            self.select(["phone"], self.runtime("16.4", "compact"), unavailable)
        with self.assertRaisesRegex(SystemExit, "iPhone-17"):
            self.select(["compact", "phone"], self.runtime("17.5", "compact"))


if __name__ == "__main__":
    unittest.main()
