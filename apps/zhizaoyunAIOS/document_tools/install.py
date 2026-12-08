"""Install the AIOS extraction CLI inside the selected managed virtual environment."""
import os
import sys
import sysconfig
from pathlib import Path
from tempfile import NamedTemporaryFile

if sys.prefix == sys.base_prefix:
    raise SystemExit("Use the AIOS runtime's virtual environment Python")
root = Path(sys.prefix).resolve()
purelib = Path(sysconfig.get_path("purelib")).resolve()
if not purelib.is_relative_to(root):
    raise SystemExit("Invalid AIOS virtual environment module path")
for name in ("aios_documents.py", "aios_office_browser.py", "aios_offline_defaults.pth"):
    source = Path(__file__).with_name(name).read_bytes()
    destination = purelib / name
    if destination.is_symlink():
        raise SystemExit(f"Invalid managed module destination: {name}")
    if destination.is_file() and destination.read_bytes() == source:
        continue
    with NamedTemporaryFile(dir=destination.parent, delete=False) as handle:
        temporary = Path(handle.name)
        handle.write(source)
    try:
        temporary.chmod(0o644)
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
