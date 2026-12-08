"""Stage verified LibreOffice and an OFL Chinese font, without seeding a prior Python cache."""
import hashlib
import json
from pathlib import Path
import subprocess
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
FONT_SOURCE = "https://raw.githubusercontent.com/google/fonts/a85815a42757630ce188fdad368c2dfc444d4773/ofl/notosanssc/"
FONT_FILES = [
    ("NotoSansSC%5Bwght%5D.ttf", "NotoSansSC.ttf", "a3041811a78c361b1de50f953c805e0244951c21c5bd412f7232ef0d899af0da"),
    ("OFL.txt", "NotoSansSC-OFL.txt", "1c05c68c34f9708415aada51f17e1b0092d2cea709bf4a94cd38114f9e73d7d9"),
]


def copy_verified(source, path, expected):
    path.parent.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    with path.open("xb") as target:
        while data := source.read(1024 * 1024):
            target.write(data)
            digest.update(data)
    if digest.hexdigest() != expected:
        path.unlink()
        raise ValueError(f"Checksum mismatch: {path.name}")


def main():
    app = ROOT / "apps/zhizaoyunAIOS"
    lock = json.loads((app / "office-windows.lock.json").read_text())
    build = app / "runtime/office-build"
    office = build / ("libreoffice-" + lock["version"])
    build.mkdir(parents=True, exist_ok=True)
    if office.exists():
        raise FileExistsError(f"Start with a clean build directory: {office}")
    subprocess.run(["node", str(ROOT / "scripts/prepare-office-windows.mjs")], check=True)
    manifest_file = office / "office-bundle.manifest.json"
    manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
    for remote, filename, sha in FONT_FILES:
        relative = "share/fonts/truetype/" + filename
        with urllib.request.urlopen(FONT_SOURCE + remote, timeout=90) as source:
            copy_verified(source, office / relative, sha)
        manifest["files"].append({"path": relative, "sha256": sha})
    manifest_file.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
