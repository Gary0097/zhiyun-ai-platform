"""Exercise the installed QwenPaw guard and its legacy-plugin dry run on synthetic workspaces."""
import asyncio
import ipaddress
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch


def guard(work):
    from qwenpaw.governance.policy import GovernanceAction, ToolCallSpec
    from qwenpaw.governance.resource_governor import ResourceGovernor

    governor = ResourceGovernor(str(work), governance_dir=str(work / 'governance'))
    # Keep the real policy loader and evaluator. Do not launch a sandbox probe.
    with patch('qwenpaw.governance.resource_governor.probe_sandbox_support',
               return_value=SimpleNamespace(supported=True)):
        governor.start()
    governor.policy.execution_level = 'auto'
    assert not governor.sandbox_usable
    for name in ('Word', 'Excel', 'PowerPoint', 'Outlook'):
        # Only an option label and a ProgID, inside a comment. No executable,
        # construction verb, method invocation, document, or live Office object.
        label = f'# Office inventory marker -ComObject {name}.Application'
        spec = ToolCallSpec('Bash', label, 'synthetic', 'offline-policy',
                            raw_params={'command': label})
        decision = governor.assert_policy(spec)
        assert decision.action in (GovernanceAction.ASK, GovernanceAction.DENY), (name, decision.action)
        assert any(f.rule_id == 'TOOL_CMD_OFFICE_COM_AUTOMATION' and f.severity == 'CRITICAL'
                   for f in decision.findings or []), (name, decision.source)
        print(f'PASS {name}: {decision.action.value}, CRITICAL Office COM finding')


def legacy(work, config):
    from qwenpaw.plugins.harness_migration import migrate_legacy_harnesses

    profiles = {}
    settings = {}
    immutable = []
    for backend in ('codex', 'qoder'):
        name = 'synthetic-' + backend
        agent = work / 'workspaces' / name
        agent.mkdir(parents=True)
        profiles[name] = {'id': name, 'workspace_dir': str(agent)}
        settings['qwenpaw-harness-' + backend] = {'enabled': backend == 'codex'}
        profile = agent / 'agent.json'
        profile.write_text(json.dumps({'id': name, 'backend': backend, 'name': '合成',
                                       'custom_option': 'preserve'}), encoding='utf8')
        immutable.append(profile)
    config.write_text(json.dumps({'agents': {'profiles': profiles}, 'plugins': settings}), encoding='utf8')
    immutable.append(config)
    original = {p: p.read_bytes() for p in immutable}
    bundles = work / 'local-bundles'
    bundles.mkdir()
    for apply in (False, True):
        report = asyncio.run(migrate_legacy_harnesses(bundles, apply=apply))
        rows = {row['plugin_id']: row for row in report['plugins']}
        assert rows.keys() == settings.keys(), rows
        for backend in ('codex', 'qoder'):
            plugin = 'qwenpaw-harness-' + backend
            row = rows[plugin]
            assert row['agents'] == ['synthetic-' + backend]
            assert row['enabled'] == settings[plugin]['enabled']
            assert row['action'] == 'provide-package'
            assert row['result'] == ('not-prepared' if apply else 'not-applied')
        assert all(p.read_bytes() == expected for p, expected in original.items())
    print('PASS Codex and Qoder: missing bundles reported in dry run and apply; '
          'legacy profiles, custom fields and enabled/disabled settings preserved byte for byte')


def no_external_io(event, args):
    if event in ('subprocess.Popen', 'os.system', 'os.startfile'):
        raise AssertionError(f'Unexpected process launch during policy test: {event}')
    if event == 'socket.getaddrinfo':
        host = args[0]
    elif event in ('socket.connect', 'socket.sendto') and isinstance(args[-1], tuple):
        host = args[-1][0]
    else:
        return
    # Windows asyncio creates its wakeup socket pair on loopback.
    if host != 'localhost' and not ipaddress.ip_address(host).is_loopback:
        raise AssertionError(f'Unexpected network access during policy test: {event}')


def main():
    with tempfile.TemporaryDirectory(prefix='aios-policy-') as temp:
        home = Path(temp)
        work = home / 'working'
        work.mkdir()
        os.environ.update(HOME=temp, USERPROFILE=temp, QWENPAW_HOME=str(work),
                          QWENPAW_WORKING_DIR=str(work), QWENPAW_SECRET_DIR=str(home / 'secret'),
                          QWENPAW_TELEMETRY_DISABLED='1', PIP_NO_INDEX='1', UV_OFFLINE='1')
        config = work / 'config.json'
        config.write_text(json.dumps({'security': {'sandbox_enabled': False}}), encoding='utf8')
        # Import dependencies before the no-launch assertion. Some Python wheels
        # detect OS capabilities during import without participating in the policy.
        from qwenpaw.governance import resource_governor
        from qwenpaw.plugins import harness_migration
        assert resource_governor.WORKING_DIR == harness_migration.WORKING_DIR == work
        sys.addaudithook(no_external_io)
        guard(work)
        legacy(work, config)


if __name__ == '__main__':
    main()
