"""Verify the SFX contains exactly the accepted offline ZIP after its marker."""
import argparse
import hashlib
from pathlib import Path


def verify(executable, archive):
    marker = b'ZYLZWC1!'
    offset = executable.stat().st_size - archive.stat().st_size - len(marker)
    if offset < 2:
        raise ValueError('Truncated installer')
    with executable.open('rb') as sfx, archive.open('rb') as payload:
        if sfx.read(2) != b'MZ':
            raise ValueError('Expected a Windows executable')
        sfx.seek(offset)
        if sfx.read(len(marker)) != marker:
            raise ValueError('Missing installer payload marker')
        if hashlib.file_digest(sfx, 'sha256').digest() != hashlib.file_digest(payload, 'sha256').digest():
            raise ValueError('Embedded bytes differ from the verified offline ZIP')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('executable', type=Path)
    parser.add_argument('archive', type=Path)
    args = parser.parse_args()
    verify(args.executable, args.archive)
    print('PASS Windows installer contains the complete verified offline archive')
