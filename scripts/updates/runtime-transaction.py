"""Install a verified Windows wheel bundle into both managed environments.

The PowerShell entry point holds the product mutex. No live databases, user
workspaces, or secrets are opened. The write-ahead plan covers every replaced
path so power loss before commit can be rolled back on the next invocation.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import uuid
import zipfile

MANAGED = (
    'runtime-wheels', 'zhizaoyunAIOS/venv', 'qwenpaw-hub/venv',
    'zhizaoyunAIOS/office-deps.ok', 'zhizaoyunAIOS/office-install.ok',
    'qwenpaw-hub/office-deps.ok', 'qwenpaw-hub/hub-office.ok', 'active-runtime.json',
)
PENDING = 'runtime-update.pending.json'


def atomic_json(path, data):
    temp = path.with_name('.' + path.name + '-' + uuid.uuid4().hex + '.tmp')
    with temp.open('x', encoding='utf-8') as stream:
        json.dump(data, stream, ensure_ascii=True)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temp, path)


def checked(path):
    for item in (path, *path.parents):
        if item.is_symlink() or getattr(item, 'is_junction', lambda: False)():
            raise RuntimeError(f'Unexpected redirected installation path: {item}')
    return path


def directories(root):
    return checked(root / 'apps/zhizaoyunAIOS/runtime'), checked(root / '.aios-updates/runtime-private')


def unpack_wheels(source, dest, receipt):
    # Verify the identical file handle used for extraction; constrain archive
    # contents to flat wheel filenames and bound the uncompressed input.
    with source.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
        if digest != receipt['sha256'] or os.fstat(stream.fileno()).st_size != receipt['size']:
            raise ValueError('Runtime component size or digest mismatch')
        stream.seek(0)
        with zipfile.ZipFile(stream) as bundle:
            entries = [i for i in bundle.infolist() if i.filename != 'wheels/']
            total = sum(i.file_size for i in entries)
            if not entries or len(entries) > 3000 or total > 12 * 1024**3:
                raise ValueError('Unexpected runtime component contents or size')
            if shutil.disk_usage(dest).free < total:
                raise OSError('Insufficient disk space for offline runtime wheels')
            names = set()
            for entry in entries:
                if not re.fullmatch(r'wheels/[a-zA-Z0-9_][a-zA-Z0-9_.+!-]*\.whl', entry.filename):
                    raise ValueError('Component accepts only wheels/*.whl')
                name = entry.filename.split('/')[1]
                if (name.casefold() in names or stat.S_ISLNK(entry.external_attr >> 16)
                        or re.match(r'^(CON|AUX|NUL|PRN|COM[0-9]|LPT[0-9])\.', name, re.I)):
                    raise ValueError('Invalid or duplicate wheel')
                names.add(name.casefold())
                with bundle.open(entry) as src, (dest / name).open('xb') as dst:
                    shutil.copyfileobj(src, dst, length=1024*1024)


def transaction_path(root, name):
    if not re.fullmatch(r'runtime-tx-[a-f0-9]{32}', name):
        raise ValueError('Invalid runtime transaction ID')
    return checked(directories(root)[1] / name)


def recover(root):
    runtime, _ = directories(root)
    pending = checked(runtime / PENDING)
    if not pending.exists():
        return False
    tx = transaction_path(root, json.loads(pending.read_text())['transaction'])
    if not (tx / 'complete.json').exists():
        existed = json.loads((tx / 'plan.json').read_text())['existed']
        if len(existed) != len(MANAGED) or any(type(x) is not bool for x in existed):
            raise ValueError('Invalid runtime recovery plan')
        for i, name in reversed(list(enumerate(MANAGED))):
            dest = checked(runtime / name)
            backup = checked(tx / 'previous' / str(i))
            if existed[i] and not backup.exists():
                # The move never occurred, or this item has already been restored.
                continue
            if dest.exists():
                dest.rename(checked(tx / 'quarantine' / str(i)))
            if backup.exists():
                backup.rename(dest)
    pending.unlink()
    return True


def snapshot(root, tx):
    # Fail closed on redirected customer data. Backups containing credentials
    # inherit the user/SYSTEM-only ACL from the transaction directory.
    data = tx / 'data-snapshot'
    data.mkdir()
    app = root / 'apps/zhizaoyunAIOS'
    for key, expected in [('QWENPAW_WORKING_DIR', app / 'workspace'),
                          ('QWENPAW_HOME', app / 'workspace'),
                          ('QWENPAW_SECRET_DIR', app / 'workspace.secret')]:
        if os.environ.get(key) and Path(os.environ[key]).resolve() != expected.resolve():
            raise RuntimeError(f'Custom {key} requires a separate migration backup')
    if (app / 'runtime/local-instance.json').exists():
        raise RuntimeError('An external local instance is configured; automatic data snapshot is unsupported')
    for name in ['apps/zhizaoyunAIOS/workspace', 'apps/zhizaoyunAIOS/workspace.secret', 'hub.yaml', 'hub.runtime.yaml']:
        src = checked(root / name)
        if not src.exists():
            continue
        dest = data / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            for directory, subdirs, files in os.walk(src):
                for child in subdirs + files:
                    checked(Path(directory) / child)
            shutil.copytree(src, dest)
        else:
            shutil.copy2(src, dest)


def verify_idle(root):
    tool = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
    subprocess.run([tool, '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
                    root / 'runtime-update.ps1', '-VerifyIdle'], check=True, timeout=120)


def install(root, package, receipt, provision, idle_check=lambda root: None):
    runtime, cache = directories(root)
    if (runtime / PENDING).exists():
        raise RuntimeError('Pending previous runtime transaction, recover first')
    name = 'runtime-tx-' + uuid.uuid4().hex
    tx = transaction_path(root, name)
    tx.mkdir(parents=True)
    previous = tx / 'previous'
    previous.mkdir()
    (tx / 'quarantine').mkdir()
    staged = tx / 'wheels'
    staged.mkdir()
    try:
        unpack_wheels(package, staged, receipt)
    except Exception:
        # This is a new, private, uncommitted staging directory.
        shutil.rmtree(tx)
        raise
    # Retain the exact install-time inputs for audit and subsequent repairs.
    existed = [checked(runtime / item).exists() for item in MANAGED]
    atomic_json(tx / 'plan.json', {'existed': existed})
    atomic_json(runtime / PENDING, {'transaction': name})
    try:
        idle_check(root)
        snapshot(root, tx)
        for i, item in enumerate(MANAGED):
            if existed[i]:
                (runtime / item).rename(previous / str(i))
        staged.rename(runtime / 'runtime-wheels')
        provision(root, runtime, tx, receipt)
        atomic_json(runtime / 'active-runtime.json', receipt)
        atomic_json(tx / 'complete.json', {'version': receipt['version']})
    except BaseException:
        recover(root)
        raise
    (runtime / PENDING).unlink()
    return tx


def provision_windows(root, runtime, tx, receipt):
    uv = checked(runtime / 'cache/bin/uv.exe')
    wheels = runtime / 'runtime-wheels'
    requirements = root / 'skills/office/requirements-office-windows.lock.txt'
    node = checked(root / 'extras/node/node.exe')
    versions = receipt['version']
    env = dict(os.environ, UV_OFFLINE='1', UV_NO_CONFIG='1', UV_NO_BUILD='1',
               UV_PYTHON_DOWNLOADS='never', UV_NO_INDEX='1',
               UV_CACHE_DIR=str(runtime / 'cache/uv'), UV_FIND_LINKS=str(wheels),
               PYTHONNOUSERSITE='1', PYTHONIOENCODING='utf-8', QWENPAW_TELEMETRY_DISABLED='1')
    for key in ('PYTHONPATH', 'PYTHONHOME', 'VIRTUAL_ENV'):
        env.pop(key, None)
    for name, extra in [('zhizaoyunAIOS', ''), ('qwenpaw-hub', '[hub]')]:
        venv = runtime / name / 'venv'
        venv.parent.mkdir(exist_ok=True)
        python = venv / 'Scripts/python.exe'
        for command in (
            [uv, 'venv', '--offline', '--python', sys.executable, venv],
            [uv, 'pip', 'install', '--offline', '--no-index', '--no-build',
             '--find-links', wheels, '--python', python, f'qwenpaw{extra}=={versions}', '-r', requirements],
            [python, '-I', '-c', "from importlib.metadata import version; import sys; sys.exit(version('qwenpaw')!=sys.argv[1])", versions],
            [uv, 'pip', 'check', '--python', python],
        ):
            subprocess.run(command, env=env, cwd=root, check=True, timeout=1800)
        console = venv / 'Lib/site-packages/qwenpaw/console'
        if not (console / 'index.html').is_file():
            raise RuntimeError('Runtime component has no bundled console')
        brand = [node, root / 'apps/zhizaoyunAIOS/scripts/patch-console-ui.mjs', '--console-dir', console]
        subprocess.run(brand, env=env, cwd=root, check=True, timeout=300)
        subprocess.run(brand + ['--check'], env=env, cwd=root, check=True, timeout=300)
        role_script = 'setup-office.mjs' if not extra else 'setup-hub-office.mjs'
        subprocess.run([node, root / 'apps/zhizaoyunAIOS/scripts' / role_script, '--offline'],
                       env=env, cwd=root, check=True, timeout=1800)
        subprocess.run([python, '-I', '-m', 'aios_documents', '--help'], env=env, check=True, timeout=120)
        cmd = [venv / 'Scripts/qwenpaw.exe'] + (['hub', '--help'] if extra else ['--version'])
        subprocess.run(cmd, env=env, cwd=root, check=True, timeout=120)
    # Exercise OCR and the genuine four-format workflow on isolated fixtures,
    # including Excel cached formula values. Do not start user services here.
    env['SOFFICE'] = str(root / 'extras/libreoffice/program/soffice.com')
    outputs = tx / 'office-smoke'
    subprocess.run([runtime / 'zhizaoyunAIOS/venv/Scripts/python.exe',
                    root / 'scripts/test-office-capabilities.py', '--output', outputs],
                   cwd=root, env=env, check=True, timeout=900)
    results = json.loads((outputs / 'results.json').read_text(encoding='utf-8'))['results']
    passed = {r['name'] for r in results if r['status'] == 'pass'}
    if not {'pdf','ppt','word','excel','ocr','file-data-image','office-convert-recalculate'} <= passed:
        raise RuntimeError('Office health checks incomplete')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('operation', choices=['recover', 'install'])
    parser.add_argument('root', type=Path)
    parser.add_argument('package', type=Path, nargs='?')
    parser.add_argument('receipt', type=Path, nargs='?')
    args = parser.parse_args()
    if sys.platform != 'win32':
        parser.error('Windows x64 component only')
    if args.operation == 'recover':
        recover(args.root.resolve())
    else:
        install(args.root.resolve(), args.package, json.loads(args.receipt.read_text(encoding='utf-8')), provision_windows, verify_idle)
