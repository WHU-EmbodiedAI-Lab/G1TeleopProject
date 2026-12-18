"""Offline regression tests for G1Login. No AppKit, real SSH or live keys."""

import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest


HOST = "192.0.2.17"
DIGEST = "aA+/" * 10 + "ABc"
QUESTION = "Are you sure you want to continue connecting (yes/no/[fingerprint])?"
INTRO = f"The authenticity of host '{HOST} ({HOST})' can't be established"
KEY = f"ED25519 key fingerprint is: SHA256:{DIGEST}"
TRUST = f"ED25519 SHA256:{DIGEST}"
PASSWORD = f"unitree@{HOST}'s password: "


def prompt(intro=INTRO, key=KEY, question=QUESTION):
    return f"{intro}\n{key}\nThis key is not known by any other names.\n{question} "


DRIVER = r"""
struct Probe: Decodable { let host, text: String; let kind: String? }
let probes = try JSONDecoder().decode([Probe].self, from: FileHandle.standardInput.readDataToEndOfFile())
// The test process has a Python parent. Environment markers alone must not
// allow the helper to present a password or first-trust dialog.
precondition(!AskpassSource.allowed(["G1_SSH_ASKPASS": "1"], parent: getppid()))
let results = probes.map { probe -> String in
    switch LoginRequest.parse(probe.text, host: probe.host, kind: probe.kind) {
    case .trust(let key): return key
    case .password: return "account"
    case nil: return "reject"
    }
}
FileHandle.standardOutput.write(try JSONEncoder().encode(results))
"""


class LoginPromptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        source = Path(__file__).with_name("G1Login.swift").read_text(encoding="utf-8")
        test_source = Path(work.name) / "main.swift"
        cls.executable = Path(work.name) / "test-login-parser"
        test_source.write_text(source + "\n" + DRIVER, encoding="utf-8")
        subprocess.run(["swiftc", "-D", "G1_LOGIN_TEST", "-warnings-as-errors",
                        str(test_source), "-o", str(cls.executable)], check=True, timeout=60)

    def check(self, *cases):
        probes = [{"text": text, "host": host, "kind": kind} for text, host, kind, _ in cases]
        run = subprocess.run([str(self.executable)], input=json.dumps(probes), text=True,
                             capture_output=True, check=True, timeout=10)
        self.assertEqual(json.loads(run.stdout), [result for _, _, _, result in cases])

    def test_openssh_10_5_and_legacy_formats_preserve_every_digest_character(self):
        self.check(
            (prompt(), HOST, None, TRUST),
            (prompt(intro=INTRO + ".", key=KEY + "."), HOST, "confirm", TRUST),
            (prompt(intro=INTRO + ".", key=KEY.replace("is:", "is") + "."), HOST, None, TRUST),
            (prompt(key=KEY.replace("is:", "is")), HOST, None, TRUST),
            (prompt().replace("\n", "\r\n"), HOST, None, TRUST),
        )

    def test_case_and_address_forms(self):
        self.check(
            (prompt(intro=INTRO.upper(), key=KEY.replace("fingerprint", "FINGERPRINT"),
                    question=QUESTION.upper()), HOST, None, TRUST),
            (prompt(intro=INTRO.replace(HOST + " (", "PC2.Local (")), "pc2.local", None, TRUST),
            (prompt(intro=INTRO.replace(f" ({HOST})", "")), HOST, None, TRUST),
            (prompt(intro=INTRO.replace(HOST, "2001:db8::a")), "2001:db8::A", None, TRUST),
            (prompt(intro=INTRO.replace(HOST, "2001:db8::a").replace("2001:db8::a", "2001:db8:0::a", 1)),
             "2001:db8:0::a", None, TRUST),
        )

    def test_wrong_host_or_unrelated_question(self):
        denied = [
            prompt(intro=INTRO.replace(HOST, HOST + "0", 1)),
            prompt(intro=INTRO.replace(f"({HOST})", "(192.0.2.18)")),
            prompt(intro=INTRO.replace(f"({HOST})", "(arbitrary text)")),
            prompt(question=QUESTION.replace("/[fingerprint]", "")),
            prompt(question="Accept updated hostkeys? (yes/no):"),
            prompt() + "extra",
            prompt().replace("ED25519", "\x1b[31mED25519"),
            "x" * 8193 + prompt(),
        ]
        self.check(*[(text, HOST, None, "reject") for text in denied],
                   (prompt(), HOST, "none", "reject"),
                   (prompt(), HOST + "\n", None, "reject"))

    def test_reject_invalid_or_ambiguous_digests(self):
        denied = [KEY[:-1], KEY + "D", KEY + "=", KEY + "..", KEY + " extra", KEY + "\n" + KEY,
                  KEY.replace("SHA256:", "MD5:"), KEY.replace("+", "_"), KEY.replace("ED25519", "")]
        self.check(*[(prompt(key=key), HOST, None, "reject") for key in denied])

    def test_password_requires_exact_account_and_no_confirmation_hint(self):
        self.check(
            (PASSWORD, HOST, None, "account"),
            ("unitree@PC2.local's Password:", "pc2.LOCAL", None, "account"),
            (PASSWORD, HOST, "confirm", "reject"),
            (PASSWORD, HOST, "none", "reject"),
            (PASSWORD.replace("unitree", "root"), HOST, None, "reject"),
            (PASSWORD, "192.0.2.18", None, "reject"),
            (PASSWORD + "\ncontinue?", HOST, None, "reject"),
            ("Enter passphrase for key:", HOST, None, "reject"),
        )


if __name__ == "__main__":
    unittest.main()
