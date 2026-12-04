#!/usr/bin/env python3
"""Host tests for tools/hunt/hunt.py. No network, no car, no etk-cloud.

  python3 tools/hunt/test_hunt.py

  [MINT]  committed branch inputs -> forge.sh --hunt argv + env, the artifact name, mNN
          numbering, mint.json; bad --base/--id/--patch/--marker refused before forge runs;
          one mint at a time.
  [CAR]   put chunks the core with its sha, pin sends the game and core, unpin/rollback/end
          send their ops, a car refusal (Autonomy off) exits 1.
"""
import base64
import contextlib
import fcntl
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hunt  # noqa: E402

HID = "hunt-20261011-gt6"
FAKE_FORGE = r"""#!/usr/bin/env python3
import json, os, sys
rec = {"argv": sys.argv[1:], "env": {k: v for k, v in os.environ.items() if k.startswith("HUNT_")}}
rec["patch"] = open(os.environ["HUNT_PATCH"]).read()
rec["scripts"] = sorted(os.listdir(os.path.join(os.environ["HUNT_FORK"], "scripts")))
json.dump(rec, open(os.environ["FAKE_RECORD"], "w"))
print("fake forge:", " ".join(sys.argv[1:]))
rc = int(os.environ.get("FAKE_RC", "0"))
if rc == 0 and "--dry-run" not in sys.argv:
    os.makedirs(os.environ["FAKE_STAGE"], exist_ok=True)
    open(os.path.join(os.environ["FAKE_STAGE"], os.environ["HUNT_ARTIFACT"]), "wb").write(b"appimage")
sys.exit(rc)
"""


def sha(b):
    return hashlib.sha256(b).hexdigest()


class Tmp(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.stage = os.path.join(self.d, "stage")
        self.state = os.path.join(self.d, "state", "hunt")
        self.saved = (hunt.FORGE, hunt.HUNT_STAGE, hunt.HUNT_STATE, hunt.fork_dir, hunt.garage_session)
        hunt.HUNT_STAGE, hunt.HUNT_STATE = self.stage, self.state

    def tearDown(self):
        hunt.FORGE, hunt.HUNT_STAGE, hunt.HUNT_STATE, hunt.fork_dir, hunt.garage_session = self.saved
        shutil.rmtree(self.d, ignore_errors=True)

    def run_hunt(self, *argv):
        out = []
        with contextlib.redirect_stderr(io.StringIO()):
            try:
                rc = hunt.main(list(argv), out.append)
            except SystemExit as e:
                rc = e.code
        return rc, "\n".join(out)


class MintTests(Tmp):
    def setUp(self):
        super().setUp()
        self.fork = os.path.join(self.d, "fork")
        os.makedirs(os.path.join(self.fork, "patches"))
        os.makedirs(os.path.join(self.fork, "scripts"))
        for rel, body in (("patches/gt6.patch", "COMMITTED PATCH\n"), ("scripts/package-appimage.sh", "pkg\n"),
                          ("scripts/verify-markers.sh", "vm\n")):
            with open(os.path.join(self.fork, rel), "w") as f:
                f.write(body)
        g = ["git", "-C", self.fork, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run(g[:3] + ["init", "-q", "-b", "main"], check=True)
        subprocess.run(g + ["add", "-A"], check=True)
        subprocess.run(g + ["commit", "-q", "--no-verify", "-m", "x"], check=True)
        subprocess.run(g[:3] + ["branch", f"hunt/{HID}"], check=True)
        with open(os.path.join(self.fork, "patches/gt6.patch"), "w") as f:
            f.write("UNCOMMITTED EDIT\n")             # the working tree must never be minted
        fake = os.path.join(self.d, "forge.sh")
        with open(fake, "w") as f:
            f.write(FAKE_FORGE)
        os.chmod(fake, 0o755)
        self.record = os.path.join(self.d, "record.json")
        self.env = {k: os.environ.get(k) for k in ("FAKE_RECORD", "FAKE_STAGE", "FAKE_RC")}
        os.environ.update(FAKE_RECORD=self.record, FAKE_STAGE=self.stage, FAKE_RC="0")
        hunt.FORGE, hunt.fork_dir = [fake], lambda: self.fork

    def tearDown(self):
        for k, v in self.env.items():
            os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
        super().tearDown()

    def mint(self, *argv, hid=HID):
        return self.run_hunt("mint", "--id", hid, "--patch", "patches/gt6.patch", *argv)

    def mint_json(self, n):
        with open(os.path.join(self.state, HID, "mints", f"m{n:02d}", "mint.json")) as f:
            return json.load(f)

    def test_minted(self):
        rc, text = self.mint("--base", "a74a0f3e0aa", "--label", "endpoint good", "--marker", "etk_hunt_fix")
        self.assertEqual(rc, 0, text)
        with open(self.record) as f:
            rec = json.load(f)
        self.assertEqual(rec["argv"], ["--hunt", HID, "rpcs3", "--verbose"])
        self.assertEqual(rec["patch"], "COMMITTED PATCH\n")
        self.assertEqual(rec["scripts"], ["package-appimage.sh", "verify-markers.sh"])
        art = f"rpcs3-etk_{HID}-m01_armsx3-a74a0f3e0_linux_aarch64.AppImage"
        src = os.path.join(self.state, HID, "mints", "m01", "src")
        self.assertEqual(rec["env"], {"HUNT_BASE": "a74a0f3e0aa", "HUNT_FORK": src, "HUNT_ARTIFACT": art,
                                      "HUNT_PATCH": os.path.join(src, "patches/gt6.patch"),
                                      "HUNT_MARKER": "etk_hunt_fix"})
        m = self.mint_json(1)
        self.assertEqual((m["n"], m["id"], m["base"], m["branch"], m["artifact"], m["rc"], m["label"], m["dry_run"]),
                         (1, HID, "a74a0f3e0aa", f"hunt/{HID}", art, 0, "endpoint good", False))
        self.assertEqual(m["patch_sha"], sha(b"COMMITTED PATCH\n"))
        self.assertEqual(m["sha256"], sha(b"appimage"))
        self.assertTrue(os.path.isfile(os.path.join(self.state, HID, "mints", "m01", "forge.log")))
        self.assertEqual(self.mint("--base", "8290349e5")[0], 0)
        self.assertIn("-m02_armsx3-8290349e5", self.mint_json(2)["artifact"])

    def test_default_id_is_today(self):
        subprocess.run(["git", "-C", self.fork, "branch", "-q", f"hunt/{hunt.today_id()}", f"hunt/{HID}"], check=True)
        rc, text = self.run_hunt("mint", "--base", "a74a0f3e0", "--patch", "patches/gt6.patch")
        self.assertEqual(rc, 0, text)
        with open(self.record) as f:
            self.assertEqual(json.load(f)["argv"][:2], ["--hunt", hunt.today_id()])

    def test_forge_fails(self):
        os.environ["FAKE_RC"] = "1"
        rc, text = self.mint("--base", "a74a0f3e0")
        self.assertEqual(rc, 1)
        self.assertIn("fake forge", text)
        self.assertEqual(self.mint_json(1)["rc"], 1)
        self.assertNotIn("sha256", self.mint_json(1))

    def test_dry_run(self):
        rc, _ = self.mint("--base", "a74a0f3e0", "--dry-run")
        self.assertEqual(rc, 0)
        with open(self.record) as f:
            self.assertIn("--dry-run", json.load(f)["argv"])
        self.assertTrue(self.mint_json(1)["dry_run"])
        self.assertEqual(self.run_hunt("put", "m01", "--id", HID)[0], 1)   # nothing to put

    def test_refusals(self):
        for argv, hid in ((["--base", "not-a-sha"], HID), (["--base", "a74a0f3e0"], "gt6"),
                          (["--base", "a74a0f3e0"], "hunt-x;reboot"),
                          (["--base", "a74a0f3e0", "--marker", "a b"], HID),
                          (["--base", "a74a0f3e0"], "hunt-nobranch")):
            rc, text = self.mint(*argv, hid=hid)
            self.assertNotEqual(rc, 0, (argv, hid, text))
        rc, _ = self.run_hunt("mint", "--id", HID, "--base", "a74a0f3e0", "--patch", "patches/x;reboot.patch")
        self.assertEqual(rc, 1)
        rc, _ = self.run_hunt("mint", "--id", HID, "--base", "a74a0f3e0", "--patch", "patches/none.patch")
        self.assertEqual(rc, 1)
        self.assertFalse(os.path.exists(self.record), "forge must not run on a refusal")

    def test_one_at_a_time(self):
        os.makedirs(self.state)
        with open(os.path.join(self.state, "mint.lock"), "w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            rc, text = self.mint("--base", "a74a0f3e0")
        self.assertEqual(rc, 1)
        self.assertIn("one at a time", text)
        self.assertFalse(os.path.exists(self.record))


class FakeGarage:
    """Stands in for client.GarageSession: records requests, answers like the car daemon."""
    def __init__(self, log, fail=None):
        self.log, self.fail, self.data = log, fail, bytearray()

    def __enter__(self):
        return self

    def __exit__(self, *e):
        pass

    def call(self, req, timeout=None):
        if self.fail and req["op"] == self.fail:
            raise RuntimeError(f"garage {req['op']}: hunt refused at the car: Pitstop TOOLS -> Autonomy is off")
        self.log.append({k: v for k, v in req.items() if k != "data"})
        if req["op"] == "put":
            self.data += base64.b64decode(req["data"])
            return {"ok": True, "received": len(self.data), "done": len(self.data) == req["total"]}
        if req["op"] == "hunt_status":
            return {"ok": True, "autonomy": "on", "refusals": [], "serial": "x", "now": 0,
                    "override": {}, "files": []}
        return {"ok": True, "override": {}}


class CarTests(Tmp):
    def setUp(self):
        super().setUp()
        os.makedirs(self.stage)
        self.art = f"rpcs3-etk_{HID}-m01_armsx3-a74a0f3e0_linux_aarch64.AppImage"
        self.blob = os.urandom(2 * hunt.PUT_CHUNK + 123)
        with open(os.path.join(self.stage, self.art), "wb") as f:
            f.write(self.blob)
        mdir = os.path.join(self.state, HID, "mints", "m01")
        os.makedirs(mdir)
        with open(os.path.join(mdir, "mint.json"), "w") as f:
            json.dump({"n": 1, "id": HID, "artifact": self.art, "sha256": "minted-sha", "rc": 0}, f)
        self.calls, self.fail, self.garages = [], None, []

        def fake(timeout):
            g = FakeGarage(self.calls, self.fail)
            self.garages.append(g)
            return g
        hunt.garage_session = fake

    def test_put_chunked(self):
        rc, text = self.run_hunt("put", "m01", "--id", HID)
        self.assertEqual(rc, 0, text)
        self.assertEqual(bytes(self.garages[0].data), self.blob)
        self.assertEqual([c["offset"] for c in self.calls], [0, hunt.PUT_CHUNK, 2 * hunt.PUT_CHUNK])
        self.assertTrue(all(c["op"] == "put" and c["name"] == self.art and c["sha256"] == sha(self.blob)
                            and c["total"] == len(self.blob) for c in self.calls))

    def test_put_by_artifact_name(self):
        self.assertEqual(self.run_hunt("put", self.art)[0], 0)
        self.assertEqual(bytes(self.garages[0].data), self.blob)
        self.assertEqual(self.run_hunt("put", "../etc/passwd")[0], 1)
        self.assertEqual(self.run_hunt("put", "m07", "--id", HID)[0], 1)

    def test_pin(self):
        self.assertEqual(self.run_hunt("pin", "m01", "--id", HID)[0], 2)          # --game required
        self.assertEqual(self.run_hunt("pin", "m01", "--id", HID, "--game", "gt6")[0], 2)
        rc, text = self.run_hunt("pin", "m01", "--id", HID, "--game", "BCUS98296")
        self.assertEqual(rc, 0, text)
        self.assertEqual(self.calls, [{"op": "pin", "game": "BCUS98296", "core": self.art}])

    def test_undo_ops(self):
        for argv, op in ((["unpin", "--game", "BCUS98296"], {"op": "unpin", "game": "BCUS98296"}),
                         (["rollback"], {"op": "unpin", "all": True}), (["end"], {"op": "hunt_end"})):
            rc, text = self.run_hunt(*argv)
            self.assertEqual(rc, 0, text)
            self.assertEqual(self.calls[-1], op)

    def test_car_refusal_exits_1(self):
        for op, argv in (("pin", ["pin", "m01", "--id", HID, "--game", "BCUS98296"]), ("put", ["put", "m01", "--id", HID])):
            self.fail = op
            rc, text = self.run_hunt(*argv)
            self.assertEqual(rc, 1)
            self.assertIn("Autonomy is off", text)

    def test_status(self):
        rc, text = self.run_hunt("status")
        self.assertEqual(rc, 0, text)
        self.assertIn("Autonomy on", text)
        self.assertIn(self.art, text)
        self.fail = "hunt_status"
        rc, text = self.run_hunt("status")
        self.assertEqual(rc, 1)
        self.assertIn(self.art, text)                    # the host's mints still listed


if __name__ == "__main__":
    unittest.main()
