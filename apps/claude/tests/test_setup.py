"""duo2-claude-setup: its key check and its Claude Code launcher."""

import os
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SETUP = os.path.join(HERE, "..", "duo2-claude-setup")
GOOD = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
OTHER = "0123456789ABCDEF0123456789ABCDEF01234567"
SUB = "FEDCBA9876543210FEDCBA9876543210FEDCBA98"


def pub(fpr):
    return f"pub:-:4096:1:{fpr[-16:]}:1700000000:::-:::scESC::::::23::0:\nfpr:::::::::{fpr}:\n"


def sub(fpr):
    return f"sub:-:4096:1:{fpr[-16:]}:1700000000::::::e::::::23:\nfpr:::::::::{fpr}:\n"


def accepted(colons):
    env = dict(os.environ, DUO2_CLAUDE_SETUP_LIB="1")
    script = f'. "{SETUP}"; key_is_anthropics'
    run = subprocess.run(["sh", "-c", script], input=colons, text=True, env=env, check=False)
    return run.returncode == 0


class KeyCheck(unittest.TestCase):
    def test_the_published_key_passes(self):
        self.assertTrue(accepted(pub(GOOD)))

    def test_its_subkeys_do_not_count_as_other_keys(self):
        self.assertTrue(accepted(pub(GOOD) + sub(SUB)))

    def test_another_key_fails(self):
        self.assertFalse(accepted(pub(OTHER)))

    def test_a_second_key_beside_it_fails(self):
        self.assertFalse(accepted(pub(GOOD) + pub(OTHER)))

    def test_nothing_fails(self):
        self.assertFalse(accepted(""))

    def test_a_key_without_a_fingerprint_fails(self):
        self.assertFalse(accepted(pub(GOOD).splitlines()[0] + "\n"))


class Launcher(unittest.TestCase):
    def test_claude_code_opens_in_a_terminal(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "apps", "claude-code.desktop")
            env = dict(os.environ, DUO2_CLAUDE_SETUP_LIB="1")
            script = f'. "{SETUP}"; LAUNCHER="{path}"; launcher'
            subprocess.run(["sh", "-c", script], env=env, check=True)
            with open(path, encoding="utf-8") as f:
                entry = f.read()
        self.assertIn("Name=Claude Code\n", entry)
        self.assertIn('Exec=foot --app-id=claude-code --title="Claude Code" claude\n', entry)
        self.assertIn("StartupWMClass=claude-code\n", entry)


class Usage(unittest.TestCase):
    def test_unknown_command_is_a_usage_error(self):
        run = subprocess.run(
            ["sh", SETUP, "frobnicate"], capture_output=True, text=True, check=False
        )
        self.assertEqual(run.returncode, 2)
        self.assertIn("usage:", run.stderr)


if __name__ == "__main__":
    unittest.main()
