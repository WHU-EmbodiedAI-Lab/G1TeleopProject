"""Check measured hand -> Swift FK -> Vuer, then compare with the robot's actual URDFs.

Usage: python3 verify.py ../robot_cpp/assets/brainco_hand
"""
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

FINGERS = ("thumb", "index", "middle", "ring", "pinky")
IDENTITY = ((1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (0, 0, 0, 1))


def compose(a, b):
    return [[sum(a[i][s] * b[s][j] for s in range(4)) for j in range(4)] for i in range(4)]


def rotate(axis, angle):
    x, y, z = axis
    c, s, d = math.cos(angle), math.sin(angle), 1 - math.cos(angle)
    return [[c+x*x*d, x*y*d-z*s, x*z*d+y*s, 0],
            [y*x*d+z*s, c+y*y*d, y*z*d-x*s, 0],
            [z*x*d-y*s, z*y*d+x*s, c+z*z*d, 0],
            [0, 0, 0, 1]]


def triple(text):
    return list(map(float, text.split()))


def fk(model, side, finger, flex, opposition):
    q = {}
    matrices = {"base_link": IDENTITY}
    for joint in model.findall("joint"):
        parent = joint.find("parent").get("link")
        child = joint.find("child").get("link")
        xyz = triple(joint.find("origin").get("xyz"))
        roll, pitch, yaw = triple(joint.find("origin").get("rpy"))
        mat = compose(rotate((0, 0, 1), yaw), compose(rotate((0, 1, 0), pitch), rotate((1, 0, 0), roll)))
        for i in range(3):
            mat[i][3] = xyz[i]
        if joint.get("type") == "revolute":
            name = joint.get("name")
            mimic = joint.find("mimic")
            if mimic is not None:
                value = q[mimic.get("joint")] * float(mimic.get("multiplier")) + float(mimic.get("offset"))
            else:
                value = opposition if "thumb_metacarpal" in name else flex
            limits = joint.find("limit")
            q[name] = max(float(limits.get("lower")), min(float(limits.get("upper")), value))
            mat = compose(mat, rotate(triple(joint.find("axis").get("xyz")), q[name]))
        matrices[child] = compose(matrices[parent], mat)
    result = matrices[f"{side}_{FINGERS[finger]}_tip"]
    return [result[i][3] for i in range(3)]


def main():
    root = Path(__file__).resolve().parents[2]
    assets = Path(sys.argv[1])
    urdfs = {side: ET.parse(assets / f"brainco_{side}.urdf").getroot() for side in ("left", "right")}
    with tempfile.TemporaryDirectory() as tmp:
        exe = Path(tmp) / "verify"
        subprocess.run(["swiftc", "-module-cache-path", str(Path(tmp) / "cache"), "-o", str(exe),
                        str(root / "Shared/BrainCoFingerMapping.swift"), str(root / "Shared/PalmWristFrame.swift"),
                        str(root / "Shared/MsgPack.swift"),
                        str(root / "Shared/VuerProtocol.swift"), str(Path(__file__).with_name("main.swift"))], check=True)
        rows = subprocess.check_output([exe, Path(__file__).with_name("captured_ok.json")], text=True).splitlines()
    max_err = 0
    for row in rows:
        side, f, q, opp, x, y, z = row.split()
        expected = fk(urdfs[side], side, int(f), float(q), float(opp))
        # tv_wrapper takes a wrist-local OpenXR vector to URDF space with the
        # product T_TO_UNITREE_HAND * T_ROBOT_OPENXR. Apply these independently.
        robot_basis = [-float(z), -float(x), float(y)]
        recovered = [robot_basis[2], -robot_basis[0], -robot_basis[1]]
        max_err = max(max_err, math.dist(expected, recovered))
    assert len(rows) == 50 and max_err < 1e-6, max_err
    print(f"Vuer packets, independent fingers, occlusion, rigid motion, captured OK and simultaneous contact passed; "
          f"{len(rows)} FK poses matched both URDFs (max error {max_err:.2g} m).")


if __name__ == "__main__":
    main()
