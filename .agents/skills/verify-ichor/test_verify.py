"""Exercise the command-line routing without launching or building any product."""
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import verify


class HarnessTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(TemporaryDirectory())).resolve()
        self.output = self.root / "evidence"
        stack.enter_context(redirect_stdout(StringIO()))
        stack.enter_context(redirect_stderr(StringIO()))
        stack.enter_context(patch.dict(verify.os.environ, {
            "ICHOR_HOME": "regular", "ICHOR_APP_BUNDLE": "unrelated", "OPENAI_API_KEY": "synthetic"
        }))
        self.bundle = stack.enter_context(patch.object(verify, "check_bundle"))
        self.child = stack.enter_context(patch.object(verify.subprocess, "run"))

    def invoke(self, *args):
        with patch.object(sys, "argv", ["verify.py", *args]):
            verify.main()

    def test_shared_package_uses_mac_helper_and_captures_log(self):
        self.invoke("apple", "--out", str(self.output))
        self.bundle.assert_called_once_with()
        command = self.child.call_args
        self.assertEqual(command.args[0], ["swift", "test", "--package-path", "apple", "-j", "3"])
        self.assertEqual(command.kwargs["env"]["ICHOR_APP_BUNDLE"], str(verify.APP_BUNDLE))
        self.assertEqual(Path(command.kwargs["stdout"].name), self.output / "swift.log")
        self.assertTrue(command.kwargs["check"])

    def test_mobile_uses_disposable_runner_and_keeps_output_new(self):
        self.invoke("ios", "--device", "compact", "--device", "tablet", "--engines", "--release",
                    "--test", "StartAndBrowsing", "--test", "Accessibility", "--out", str(self.output))
        self.bundle.assert_not_called()
        self.assertFalse(self.output.exists())
        command = self.child.call_args
        self.assertEqual(command.args[0], [sys.executable, "-B", "tests/ios/run.py", "--product", "both",
                                          "--device", "compact", "--device", "tablet", "--test", "StartAndBrowsing",
                                          "--test", "Accessibility", "--engines", "--release", "--output", str(self.output)])
        for key in ("ICHOR_HOME", "ICHOR_APP_BUNDLE", "OPENAI_API_KEY"):
            self.assertNotIn(key, command.kwargs["env"])
        self.assertTrue(command.kwargs["check"])

    def test_one_mobile_scheme_for_all_sizes(self):
        self.invoke("ios", "--matrix", "--product", "experimental")
        self.assertEqual(self.child.call_args.args[0][-3:], ["--product", "experimental", "--matrix"])

    def test_invalid_selections_never_launch_a_child(self):
        for args in (("ios", "--device", "booted"), ("ios", "--device", "large", "--matrix"),
                     ("ios", "--out", str(self.root)), ("apple", "--out", str(self.root)),
                     ("ui", "-k", "NoSuchCase", "--out", str(self.output))):
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.invoke(*args)
        self.bundle.assert_not_called()
        self.child.assert_not_called()

    def test_mac_filter_still_uses_the_ui_suite(self):
        self.invoke("ui", "-k", "reader_restore", "--out", str(self.output))
        self.bundle.assert_called_once_with()
        self.assertEqual(self.child.call_args.args[0][2:], [str(verify.ROOT / "tests/ui/test_app.py"),
                                                            "--shots", str(self.output), "-k", "reader_restore"])

    def test_documented_filters_match_real_cases(self):
        docs = "\n".join(p.read_text() for p in Path(__file__).parent.rglob("*.md"))
        sources = (verify.ROOT / "tests/ios/UI").glob("*Tests.swift")
        ios = {name for p in sources for name in re.findall(r"^\s*func test(\w+)\(\)", p.read_text(), re.M)}
        mac = re.findall(r"^def (test_\w+)\(", (verify.ROOT / "tests/ui/test_app.py").read_text(), re.M)
        for method in re.findall(r"--test (\w+)", docs):
            self.assertIn(method.removeprefix("test"), ios)
        for pattern in re.findall(r"ui -k (\w+)", docs):
            self.assertTrue(any(pattern in name for name in mac), pattern)


if __name__ == "__main__":
    unittest.main()
