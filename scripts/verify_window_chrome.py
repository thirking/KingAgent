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
        binary = fixture / 'verify-window'
        subprocess.run([
            'xcrun', 'swiftc', '-swift-version', '6', '-D', 'DEBUG', '-parse-as-library',
            '-target', 'arm64-apple-macos15.0', '-I', str(PRODUCTS),
            *map(str, sources), str(ACCESSOR), str(app),
            str(ROOT / 'scripts/tests/WindowChromeHarness.swift'), str(PRODUCTS / 'SwiftTerm.o'),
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
