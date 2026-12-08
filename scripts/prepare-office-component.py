"""Build one offline wheelhouse for the Windows installer and runtime component."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "apps/zhizaoyunAIOS"


def read_json(url):
    request = urllib.request.Request(url, headers={"User-Agent": "Zhiyun-AIOS-build"})
    with urllib.request.urlopen(request, timeout=90) as response:
        return json.load(response)


def retrieve(url, destination):
    with urllib.request.urlopen(url, timeout=180) as source, destination.open("xb") as target:
        shutil.copyfileobj(source, target, 1024 * 1024)


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def wheel_metadata(version):
    if not re.fullmatch(r"(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:\.post(0|[1-9]\d*))?", version):
        raise ValueError("Expected a final QwenPaw version or a PEP 440 post release")
    record = read_json(f"https://pypi.org/pypi/qwenpaw/{version}/json")
    filename = f"qwenpaw-{version}-py3-none-any.whl"
    matches = [f for f in record["urls"] if f["filename"] == filename and not f["yanked"]]
    if len(matches) != 1 or record["info"]["version"] != version:
        raise ValueError("Missing, ambiguous or withdrawn QwenPaw wheel")
    wheel = matches[0]
    location = urllib.parse.urlsplit(wheel["url"])
    if location.scheme != "https" or location.netloc != "files.pythonhosted.org":
        raise ValueError("Unexpected PyPI download origin")
    return wheel


def package_wheels(wheels, output):
    names = sorted(wheels.glob("*.whl"))
    if not names or len({p.name.split("-")[0].lower() for p in names}) != len(names):
        raise ValueError("Expected one wheel for each resolved package")
    with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_STORED) as archive:
        for item in names:
            archive.write(item, "wheels/" + item.name)


def prepare(version, expected_commit, wheels, dist):
    if os.name != "nt" or sys.version_info[:2] != (3, 12) or sys.maxsize < 2**32:
        raise RuntimeError("Use 64-bit Windows CPython 3.12 to resolve native runtime wheels")
    if wheels.exists():
        raise FileExistsError(f"Use a clean wheelhouse to avoid mixing components: {wheels}")
    lock = json.loads((APP / "qwenpaw.lock.json").read_text(encoding="utf-8"))
    version = version or lock["version"]
    wheel = wheel_metadata(version)
    commit = read_json(f"https://api.github.com/repos/agentscope-ai/QwenPaw/commits/v{version}")["sha"]
    if not re.fullmatch("[a-f0-9]{40}", commit):
        raise ValueError("Invalid upstream commit")
    if expected_commit and expected_commit != commit or lock["version"] == version and lock["commit"] != commit:
        raise ValueError("Upstream tag does not match the candidate commit")
    checksum = wheel["digests"]["sha256"]
    if version == "2.3.0.post1" and checksum != "dffb8d4cd548eeea0e91fe9abaf761b8162bb94c95556659b4b91688409727ac":
        raise ValueError("Bootstrap wheel checksum differs from the reviewed release")
    wheels.parent.mkdir(parents=True, exist_ok=True)
    dist.mkdir(parents=True, exist_ok=True)
    policy = ROOT / "scripts/office-distribution.py"
    with tempfile.TemporaryDirectory(prefix="candidate-", dir=wheels.parent) as directory:
        staging = Path(directory)
        original = staging / wheel["filename"]
        retrieve(wheel["url"], original)
        if digest(original) != checksum:
            raise ValueError("QwenPaw wheel hash mismatch")
        sanitized = staging / "sanitized"
        sanitized.mkdir()
        subprocess.run([sys.executable, str(policy), "sanitize-wheel", str(original), str(sanitized),
                        "--sha256", checksum], check=True)
        clean = sanitized / wheel["filename"]
        resolved = staging / "resolved"
        resolved.mkdir()
        # Use the sanitized direct requirement, including its Hub extra, throughout resolution.
        subprocess.run([sys.executable, "-m", "pip", "wheel", "--disable-pip-version-check",
                        "--wheel-dir", str(resolved), "--prefer-binary", "--index-url", "https://pypi.org/simple",
                        "qwenpaw[hub] @ " + clean.as_uri(), "-r",
                        str(ROOT / "skills/office/requirements-office-windows.lock.txt")], check=True)
        if digest(clean) != digest(resolved / wheel["filename"]):
            raise ValueError("Resolved dependency set did not retain the sanitized QwenPaw wheel")
        subprocess.run([sys.executable, str(policy), "audit", str(resolved), "--require-runtime", "--require-ocr"], check=True)
        archive = dist / f"aios-runtime-{version}-win32-x64.zip"
        temp_archive = staging / archive.name
        package_wheels(resolved, temp_archive)
        subprocess.run([sys.executable, str(policy), "audit", str(temp_archive), "--require-runtime", "--require-ocr"], check=True)
        sha = digest(temp_archive)
        receipt = {"componentVersion": version, "sourceCommit": commit, "upstreamWheelSHA256": checksum,
                   "sanitizedWheelSHA256": digest(clean), "componentSHA256": sha,
                   "wheels": {p.name: digest(p) for p in sorted(resolved.glob("*.whl"))}}
        resolved.rename(wheels)
        shutil.move(str(temp_archive), str(archive))
        (dist / (archive.name + ".sha256")).write_text(f"{sha}  {archive.name}\n", encoding="utf-8")
        (dist / "runtime-build.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", default=os.environ.get("AIOS_RUNTIME_VERSION", ""))
    parser.add_argument("--commit", default=os.environ.get("AIOS_RUNTIME_COMMIT", ""))
    args = parser.parse_args()
    prepare(args.version, args.commit, APP / "runtime/cache/wheels", ROOT / "dist")
