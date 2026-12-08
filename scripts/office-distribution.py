"""Build the AIOS QwenPaw wheel and check installable payloads before publication.

Only the eight optional upstream Office skill asset trees are removed. The Python
runtime, Hub, distribution metadata, upstream licenses, and AIOS office-* skills
retain their original bytes. Run with Python 3.11 or newer.
"""
import argparse
import base64
import csv
import hashlib
import io
import json
import os
import re
import shutil
import tempfile
from email.parser import BytesParser
from pathlib import Path, PurePosixPath
from zipfile import ZIP_DEFLATED, BadZipFile, ZipFile, ZipInfo

SKILL_ROOT = 'qwenpaw/agents/skills/'
EXCLUDED = {f'{fmt}-{lang}' for fmt in ('docx', 'xlsx', 'pptx', 'pdf') for lang in ('en', 'zh')}
RECEIPT = 'AIOS-DISTRIBUTION.json'
POLICY = 'aios-office-assets/1'
# The same license file in all eight 2.3.0.post1 trees. Also detect a copied
# license outside its original directory (including an unpacked uv archive).
OLD_LICENSE_SHA256 = '79f6d8f5b427252fa3b1c11ecdbdb6bf610b944f7530b4de78f770f38741cfaa'
FIXED_DATE = (1980, 1, 1, 0, 0, 0)
OCR_NOTICE_DIR = Path(__file__).parent / 'redistribution' / 'rapidocr'
OCR_NOTICES = ('LICENSE.txt', 'MODEL_LICENSES.md', 'MODELS.json')


def notice_bytes(name):
    return (OCR_NOTICE_DIR / name).read_bytes().replace(b'\r\n', b'\n')


def excluded_skill(name):
    parts = PurePosixPath(name.replace('\\', '/').lower()).parts
    for pos, part in enumerate(parts):
        if part == 'qwenpaw' and parts[pos + 1:pos + 3] == ('agents', 'skills'):
            if len(parts) > pos + 3 and parts[pos + 3] in EXCLUDED:
                return parts[pos + 3]
    return None


def file_hash(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def canonical_json(obj):
    return (json.dumps(obj, ensure_ascii=False, sort_keys=True, indent=2) + '\n').encode()


def wheel_hash(data):
    raw = hashlib.sha256(data).digest()
    return 'sha256=' + base64.urlsafe_b64encode(raw).rstrip(b'=').decode()


def wheel_identity(archive):
    candidates = [name for name in archive.namelist()
                  if name.count('/') == 1 and name.endswith('.dist-info/METADATA')]
    if len(candidates) != 1:
        raise ValueError('Wheel must have one top-level METADATA file')
    metadata = BytesParser().parsebytes(archive.read(candidates[0]), headersonly=True)
    return candidates[0].rsplit('/', 1)[0], metadata['Name'], metadata['Version']


def add_member(archive, name, data, attributes=0o100644 << 16):
    entry = ZipInfo(name, FIXED_DATE)
    entry.create_system = 3
    entry.external_attr = attributes
    archive.writestr(entry, data, compress_type=ZIP_DEFLATED, compresslevel=6)


def build_wheel(upstream, output_dir, expected_digest):
    if not re.fullmatch(r'[a-fA-F0-9]{64}', expected_digest) or file_hash(upstream) != expected_digest.lower():
        raise ValueError('Upstream wheel SHA-256 differs from the approved input digest')
    output_dir.mkdir(parents=True, exist_ok=True)
    target = output_dir / upstream.name
    if upstream.resolve() == target.resolve():
        raise ValueError('Keep the upstream input separate from the distribution wheelhouse')
    with ZipFile(upstream) as original:
        dist_info, name, version = wheel_identity(original)
        if not name or name.casefold() != 'qwenpaw' or not version:
            raise ValueError('Expected qwenpaw wheel metadata')
        members = sorted((info for info in original.infolist() if not info.is_dir()), key=lambda i: i.filename)
        if len({info.filename for info in members}) != len(members):
            raise ValueError('Ambiguous duplicate wheel entries')
        removed = sorted({skill for i in members if (skill := excluded_skill(i.filename))})
        record_path = f'{dist_info}/RECORD'
        receipt_path = f'{dist_info}/{RECEIPT}'
        if receipt_path in original.namelist() or record_path not in original.namelist():
            raise ValueError('Expected an original, well-formed upstream wheel')
        # A wheel signature, if present, applies only to the upstream RECORD.
        skip = {record_path, record_path + '.jws', record_path + '.p7s'}
        receipt = {
            'policy': POLICY, 'package': name, 'version': version,
            'upstream_file': upstream.name, 'upstream_sha256': expected_digest.lower(),
            'upstream_release': f'https://pypi.org/project/qwenpaw/{version}/',
            'removed_skill_trees': removed, 'upstream_signature_files_removed': sorted(skip.intersection(original.namelist()) - {record_path}),
            'modification': 'AIOS distribution removes optional upstream Office skill assets and regenerates wheel RECORD.',
        }
        # Use a sibling temporary file; a failed read/build never replaces a
        # previously completed wheel. Close before os.replace on Windows.
        with tempfile.NamedTemporaryFile(dir=output_dir, delete=False, suffix='.partial') as tmp:
            temporary = Path(tmp.name)
        try:
            with ZipFile(temporary, 'w') as clean:
                rows = []
                for info in members:
                    if info.filename in skip or excluded_skill(info.filename):
                        continue
                    data = original.read(info)
                    add_member(clean, info.filename, data, info.external_attr)
                    rows.append([info.filename, wheel_hash(data), str(len(data))])
                for notice in OCR_NOTICES:
                    member = f'{dist_info}/licenses/rapidocr/{notice}'
                    data = notice_bytes(notice)
                    add_member(clean, member, data)
                    rows.append([member, wheel_hash(data), str(len(data))])
                change = canonical_json(receipt)
                add_member(clean, receipt_path, change)
                rows.append([receipt_path, wheel_hash(change), str(len(change))])
                record = io.StringIO(newline='')
                writer = csv.writer(record, lineterminator='\n')
                writer.writerows(sorted(rows))
                writer.writerow([record_path, '', ''])
                add_member(clean, record_path, record.getvalue().encode())
            with ZipFile(temporary) as finished:
                verify_runtime_wheel(finished)
            os.replace(temporary, target)
        finally:
            temporary.unlink(missing_ok=True)
    return {**receipt, 'distributed_sha256': file_hash(target)}


def verify_runtime_wheel(archive):
    dist_info, package, version = wheel_identity(archive)
    names = [item.filename for item in archive.infolist() if not item.is_dir()]
    note = json.loads(archive.read(f'{dist_info}/{RECEIPT}'))
    if (package.casefold() != 'qwenpaw' or note.get('policy') != POLICY or note.get('version') != version
            or not re.fullmatch('[a-f0-9]{64}', note.get('upstream_sha256', ''))):
        raise ValueError('Missing or invalid AIOS runtime distribution provenance')
    for notice in OCR_NOTICES:
        if archive.read(f'{dist_info}/licenses/rapidocr/{notice}') != notice_bytes(notice):
            raise ValueError(f'Offline OCR notice mismatch: {notice}')
    record_path = f'{dist_info}/RECORD'
    table = list(csv.reader(io.StringIO(archive.read(record_path).decode(), newline='')))
    if (len(names) != len(set(names)) or len(table) != len(names)
            or {row[0] for row in table} != set(names)):
        raise ValueError('Runtime RECORD must describe every retained member once')
    for member, digest, size in table:
        if excluded_skill(member):
            raise ValueError(f'Excluded Office asset in runtime wheel: {member}')
        if member == record_path:
            if digest or size:
                raise ValueError('Invalid RECORD self-entry')
            continue
        data = archive.read(member)
        if wheel_hash(data) != digest or str(len(data)) != size:
            raise ValueError(f'Runtime RECORD check failed for {member}')


def check_path(name):
    normalized = '/' + name.lower().replace('\\', '/').strip('/') + '/'
    if excluded_skill(name):
        raise ValueError(f'Excluded upstream Office asset: {name}')
    if re.search(r'/(?:\.zcode/|zcode-plugins-official/)', normalized):
        raise ValueError(f'Local-only ZCode skill content in distribution: {name}')
    if '/runtime/cache/uv/' in normalized and not name.endswith('/'):
        raise ValueError(f'Build-machine uv cache is not a distribution wheelhouse: {name}')
    base = PurePosixPath(normalized.strip('/')).name
    if base.startswith('qwenpaw-') and base.endswith(('.tar.gz', '.tar.bz2', '.tar.xz', '.tgz')):
        raise ValueError(f'Unexpected runtime source archive: {name}')


def check_license(stream, label):
    data = stream.read(4097).replace(b'\r\n', b'\n')
    if hashlib.sha256(data).hexdigest() == OLD_LICENSE_SHA256:
        raise ValueError(f'Restricted Office license found outside excluded trees: {label}')


def nested_archive(name):
    return name.lower().endswith(('.zip', '.whl'))


def verify_ocr_wheel(archive):
    lock = json.loads((OCR_NOTICE_DIR / 'MODELS.json').read_bytes())
    archive.fp.seek(0)
    if hashlib.file_digest(archive.fp, 'sha256').hexdigest() != lock['wheelSha256']:
        raise ValueError('Offline OCR wheel differs from the reviewed PyPI distribution')
    dist_info, name, version = wheel_identity(archive)
    if name.lower().replace('_', '-') != lock['distribution'] or version != lock['version']:
        raise ValueError('Unreviewed RapidOCR wheel for this office pack')
    meta = BytesParser().parsebytes(archive.read(f'{dist_info}/METADATA'), headersonly=True)
    if meta.get('License') != lock['codeLicense']:
        raise ValueError('Unexpected OCR code license')
    expected = {'rapidocr_onnxruntime/models/' + name: digest for name, digest in lock['models'].items()}
    actual = {name for name in archive.namelist() if name.lower().endswith('.onnx')}
    if actual != set(expected):
        raise ValueError('Incomplete or unreviewed set of offline OCR models')
    expected['rapidocr_onnxruntime/config.yaml'] = lock['configSha256']
    for name, expected_digest in expected.items():
        with archive.open(name) as data:
            if hashlib.file_digest(data, 'sha256').hexdigest() != expected_digest:
                raise ValueError(f'Offline OCR model/config digest mismatch: {name}')


def audit_archive(archive, label, verified_ocr, depth=0):
    if depth > 8:
        raise ValueError(f'Archive nesting limit at {label}')
    runtime_count = 0
    entries = archive.infolist()
    has_metadata = any(re.fullmatch(r'qwenpaw-[^/]+\.dist-info/METADATA', entry.filename, re.I)
                       for entry in entries)
    runtime = has_metadata or bool(re.fullmatch(r'qwenpaw-.+\.whl', Path(label).name, re.I))
    if runtime:
        verify_runtime_wheel(archive)
        runtime_count += 1
    if re.fullmatch(r'rapidocr_onnxruntime-.+\.whl', Path(label).name, re.I):
        verify_ocr_wheel(archive)
        verified_ocr.append(label)
    for entry in entries:
        check_path(entry.filename)
        if entry.is_dir():
            continue
        if entry.filename.lower().endswith('license.txt') and entry.file_size <= 4096:
            with archive.open(entry) as stream:
                check_license(stream, f'{label}/{entry.filename}')
        if nested_archive(entry.filename):
            # Use bounded RAM when a whole wheelhouse is inside the update.
            with archive.open(entry) as stream, tempfile.SpooledTemporaryFile(max_size=4 << 20) as nested:
                shutil.copyfileobj(stream, nested)
                nested.seek(0)
                with ZipFile(nested) as child:
                    runtime_count += audit_archive(child, f'{label}/{entry.filename}', verified_ocr, depth + 1)
    return runtime_count


def audit_directory(path, verified_ocr):
    runtime_count = 0
    for item in path.rglob('*'):
        relative = item.relative_to(path).as_posix()
        check_path(relative + ('/' if item.is_dir() else ''))
        if item.is_file():
            if item.name.lower() == 'license.txt' and item.stat().st_size <= 4096:
                with item.open('rb') as stream:
                    check_license(stream, relative)
            if nested_archive(item.name):
                with ZipFile(item) as archive:
                    runtime_count += audit_archive(archive, str(item), verified_ocr)
    return runtime_count


def audit(path, require_ocr=False):
    verified_ocr = []
    if path.is_file():
        with ZipFile(path) as archive:
            count = audit_archive(archive, str(path), verified_ocr)
    elif path.is_dir():
        count = audit_directory(path, verified_ocr)
    else:
        raise ValueError(f'Missing payload: {path}')
    if require_ocr and not verified_ocr:
        raise ValueError('Offline RapidOCR wheel with verified detection, classification and recognition models is missing')
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    build = commands.add_parser('sanitize-wheel', help='prepare the downstream wheel in a separate wheelhouse')
    build.add_argument('upstream', type=Path)
    build.add_argument('output_dir', type=Path)
    build.add_argument('--sha256', required=True, help='approved upstream wheel digest')
    scan = commands.add_parser('audit', help='check an unpacked payload, USB ZIP, runtime ZIP, SFX or wheel')
    scan.add_argument('payload', type=Path)
    scan.add_argument('--require-runtime', action='store_true', help='require at least one cleaned runtime wheel in this payload')
    scan.add_argument('--require-ocr', action='store_true', help='require the reviewed offline OCR wheel, config and model weights')
    args = parser.parse_args()
    try:
        if args.command == 'sanitize-wheel':
            print(json.dumps(build_wheel(args.upstream, args.output_dir, args.sha256), ensure_ascii=False))
        else:
            count = audit(args.payload, require_ocr=args.require_ocr)
            if args.require_runtime and count == 0:
                raise ValueError('No cleaned QwenPaw wheel in this payload')
            print(f'PASS distribution audit: {args.payload} ({count} verified runtime wheel(s))')
    except (ValueError, KeyError, OSError, BadZipFile) as error:
        parser.exit(1, f'Distribution validation failed: {error}\n')


if __name__ == '__main__':
    main()
