"""Stream the isolated Windows payload into a ZIP consumable by .NET Framework."""
from argparse import ArgumentParser
import os
from pathlib import Path
from tempfile import NamedTemporaryFile
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile


def pack(source: Path, output: Path) -> None:
    with NamedTemporaryFile(dir=output.parent, suffix=".building.zip", delete=False) as file:
        temporary = Path(file.name)
    try:
        with ZipFile(temporary, "w", compression=ZIP_DEFLATED, compresslevel=6, strict_timestamps=False) as bundle:
            for folder, dirs, filenames in os.walk(source):
                dirs[:] = sorted(d for d in dirs if d != ".git")
                for dirname in dirs:
                    path = Path(folder, dirname)
                    if path.is_symlink() or path.is_junction():
                        raise ValueError(f"Unresolved directory link in Windows package: {path}")
                    bundle.write(path, path.relative_to(source).as_posix() + "/")
                for name in sorted(filenames):
                    if name == ".git":
                        continue
                    path = Path(folder, name)
                    if path.is_symlink() or not path.is_file():
                        raise ValueError(f"Unexpected Windows package entry: {path}")
                    method = ZIP_STORED if path.suffix.lower() in {".whl", ".zip", ".png", ".jpg", ".woff2"} else ZIP_DEFLATED
                    bundle.write(path, path.relative_to(source).as_posix(), compress_type=method)
        with ZipFile(temporary) as bundle:
            if not bundle.namelist():
                raise ValueError("Empty Windows package")
            invalid = bundle.testzip()
            if invalid is not None:
                raise ValueError(f"CRC verification failed for {invalid}")
        os.replace(temporary, output)
    finally:
        temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = ArgumentParser()
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    pack(args.source.resolve(), args.output.resolve())
