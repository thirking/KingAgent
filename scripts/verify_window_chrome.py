#!/usr/bin/env python3
"""先运行 swift build，再用隔离数据和进程内鼠标事件验证真实 SwiftUI 标题栏。"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
PRODUCTS = ROOT / '.build/out/Products/Debug'
ACCESSOR = ROOT / '.build/out/Intermediates.noindex/KingAgent.build/Debug/KingAgent-p.build/DerivedSources/resource_bundle_accessor.swift'
ENV = {**os.environ, 'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer'}


def main():
    with tempfile.TemporaryDirectory(prefix='kingagent-window-check-') as directory:
        fixture = Path(directory)
        original = ROOT / 'Sources/KingAgent/KingAgentApp.swift'
        source = original.read_text()
        anchor = '                .onAppear {'
        assert source.count(anchor) == 1
        app = fixture / original.name
        app.write_text(source.replace(anchor, '                .task { await WindowChromeHarness.verify() }\n' + anchor))
        sources = sorted(path for path in (ROOT / 'Sources/KingAgent').rglob('*.swift') if path != original)
        harness = 'WindowChromeHarness'
        if '--files' in sys.argv:
            harness = 'FilesPanelHarness'
            app.write_text(app.read_text().replace('WindowChromeHarness.verify()', 'FilesPanelHarness.verify()'))
            files_view = ROOT / 'Sources/KingAgent/Views/FilesView.swift'
            instrumented = files_view.read_text()
            probes = {
                '        .onAppear {': 'panel',
                '                    .onSubmit { Task { await reload() } }': 'path',
                '                .listStyle(.inset)': 'list',
                '                .padding(4)': 'editor',
                '                    .disabled(session.editorText == session.editorOriginal)': 'save',
            }
            for anchor, name in probes.items():
                assert instrumented.count(anchor) == 1, anchor
                probe = f'        .background(FilesLayoutProbe(name: "{name}"))'
                replacement = f'{probe}\n{anchor}' if name == 'panel' else f'{anchor}\n{probe}'
                instrumented = instrumented.replace(anchor, replacement)
            instrumented = instrumented.replace('        .onTapGesture(count: 2) {',
                '        .background(FilesLayoutProbe(name: entry.path))\n        .onTapGesture(count: 2) {')
            patched = fixture / 'FilesView.swift'
            patched.write_text(instrumented)
            sources = [path for path in sources if path != files_view] + [patched]
            # 复用现有测试的本地传输替身，RemoteFS 与文件编辑保存仍执行真实代码。
            transport = (ROOT / 'scripts/tests/AgentStopHarness.swift').read_text().split('actor EventRecorder', 1)[0]
            transport = transport.replace('init(profile: HostProfile)',
                                          'init(profile: HostProfile, controlPathSuffix: String = "")')
            transport = transport.replace('func connect() throws {}',
                'func connect() throws { throw SSHError.notConnected("fixture skips auto-connect") }')
            transport = transport.replace('process.standardOutput = pipe',
                'process.standardOutput = pipe\n        process.standardError = FileHandle.nullDevice')
            local_ssh = fixture / 'SSHClient.swift'
            local_ssh.write_text(transport)
            sources = [path for path in sources if path.name != 'SSHClient.swift'] + [local_ssh]
        binary = fixture / 'verify-window'
        subprocess.run([
            'xcrun', 'swiftc', '-swift-version', '6', '-D', 'DEBUG', '-parse-as-library',
            '-target', 'arm64-apple-macos15.0', '-I', str(PRODUCTS),
            *map(str, sources), str(ACCESSOR), str(app),
            str(ROOT / f'scripts/tests/{harness}.swift'), str(PRODUCTS / 'SwiftTerm.o'),
            '-o', str(binary),
        ], env=ENV, check=True)
        env = {**ENV, 'HOME': str(fixture), 'CFFIXED_USER_HOME': str(fixture),
               'PACKAGE_RESOURCE_BUNDLE_PATH': str(PRODUCTS)}
        result = subprocess.run([str(binary)], env=env, capture_output=True, text=True, timeout=30)
        print(result.stdout, end='')
        print(result.stderr, end='', file=sys.stderr)
        result.check_returncode()
        assert 'Window move completed without beginning' not in result.stderr, '窗口移动警告仍然存在'


if __name__ == '__main__':
    main()
