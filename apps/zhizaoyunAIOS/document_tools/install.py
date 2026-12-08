"""Install the AIOS extraction CLI inside the selected managed virtual environment."""
import os
import sys
import sysconfig
from pathlib import Path
from tempfile import NamedTemporaryFile

if sys.prefix == sys.base_prefix:
    raise SystemExit("Use the AIOS runtime's virtual environment Python")
source = Path(__file__).with_name("aios_documents.py").read_bytes()
root = Path(sys.prefix).resolve()
destination = Path(sysconfig.get_path("purelib")).resolve() / "aios_documents.py"
if not destination.is_relative_to(root) or destination.is_symlink():
    raise SystemExit("Invalid AIOS virtual environment module path")
if not destination.is_file() or destination.read_bytes() != source:
    with NamedTemporaryFile(dir=destination.parent, delete=False) as handle:
        temporary = Path(handle.name)
        handle.write(source)
    try:
        temporary.chmod(0o644)
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
