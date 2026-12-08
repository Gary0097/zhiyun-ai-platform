"""Re-test the authenticated pilot/stable Windows component in a fresh, offline venv."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def run(bundle):
    if sys.platform != "win32" or sys.version_info[:2] != (3, 12):
        raise RuntimeError("Requires Windows x64 and Python 3.12")
    manifest = json.loads((bundle / "verified-channel.json").read_text("utf8"))
    asset = manifest["assets"][0]
    archive = bundle / asset["name"]
    with tempfile.TemporaryDirectory(prefix="runtime-revalidate-") as directory:
        work = Path(directory)
        wheels = work / "wheels"
        wheels.mkdir()
        spec = importlib.util.spec_from_file_location("transaction", Path(__file__).with_name("runtime-transaction.py"))
        transaction = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(transaction)
        transaction.unpack_wheels(archive, wheels, asset)
        env = dict(os.environ, PIP_NO_INDEX="1", PYTHONNOUSERSITE="1", PYTHONUTF8="1")
        def check(*args):
            subprocess.run(args, cwd=ROOT, env=env, check=True, timeout=1800)
        venv = work / "venv"
        check(sys.executable, "-m", "venv", venv)
        python = venv / "Scripts/python.exe"
        check(python, "-m", "pip", "install", "--no-index", "--only-binary=:all:", "--find-links", wheels,
              "qwenpaw[hub]==" + manifest["componentVersion"], "-r", ROOT / "skills/office/requirements-office-windows.lock.txt")
        check(python, "-m", "pip", "check")
        check(venv / "Scripts/qwenpaw.exe", "hub", "--help")
        check(python, "-I", ROOT / "scripts/test-runtime-policy-migration.py")
        check(python, ROOT / "scripts/test-offline-documents.py")
        env["SOFFICE"] = str(ROOT / "extras/libreoffice/program/soffice.com")
        output = work / "office-smoke"
        check(python, ROOT / "scripts/test-office-capabilities.py", "--output", output)
        report = json.loads((output / "results.json").read_text("utf8"))
        passed = {r["name"] for r in report["results"] if r["status"] == "pass"}
        required = {"word", "excel", "ppt", "pdf", "ocr", "file-data-image", "office-convert-recalculate"}
        if not required <= passed:
            raise RuntimeError(f"Missing business checks: {sorted(required-passed)}")
        shutil.copy2(output / "results.json", bundle / "windows-revalidation.json")
        with archive.open("rb") as source:
            if hashlib.file_digest(source, "sha256").hexdigest() != asset["sha256"]:
                raise ValueError("Component bytes changed during revalidation")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve())
