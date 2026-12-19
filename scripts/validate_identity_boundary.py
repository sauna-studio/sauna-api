#!/usr/bin/env python3
"""Reproduce external-module identity forgery rejection against the current built identity target."""
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def clang_import_flags(build_root, checkouts):
    """Discover Clang imports omitted by a standalone swiftc invocation.

    SwiftPM's native and Xcode build systems place generated module maps in
    different directories. Use their declarations instead of target names or
    dependency versions; skip Swift's generated Objective-C compatibility maps.
    """
    flags = []
    for include in sorted(checkouts.glob('*/Sources/*/include')):
        if include.is_dir():
            flags.extend(['-I', str(include.resolve())])
    seen = set()
    for path in sorted(build_root.rglob('*.modulemap')):
        if checkouts in path.parents:
            continue
        text = path.read_text()
        module = re.search(r'\bmodule\s+(\w+)\s*\{', text)
        headers = re.findall(r'\b(?:umbrella\s+header|header|umbrella)\s+"([^"]+)"', text)
        if not module or not headers or module[1] in seen:
            continue
        if any(header.endswith('-Swift.h') or not (path.parent / header).exists() for header in headers):
            continue
        seen.add(module[1])
        flags.extend(['-Xcc', '-fmodule-map-file=' + str(path.resolve())])
    return flags


def main():
    subprocess.run(['swift', 'build', '--target', 'SaunaAPIIdentity', '--force-resolved-versions'], cwd=ROOT, capture_output=True, text=True, check=True, timeout=120)
    result = subprocess.run(['swift', 'build', '--show-bin-path'], cwd=ROOT, capture_output=True, text=True, check=True, timeout=60)
    lines = result.stdout.strip().splitlines()
    if not lines:
        raise RuntimeError('Swift build did not report an artifact directory')
    binary = Path(lines[-1])
    modules = next((p for p in [binary, binary / 'Modules'] if (p / 'SaunaAPIIdentity.swiftmodule').exists()), None)
    if modules is None:
        raise RuntimeError('Build the identity module before running the boundary check')
    import_flags = clang_import_flags(ROOT / '.build', ROOT / '.build' / 'checkouts')
    probes = [
        ('control', 'import Foundation\nimport SaunaAPIIdentity\nfunc identity(_ value: VerifiedSubject) -> UUID { value.userID }\n', None),
        ('link_control', '@testable import SaunaAPIIdentity\nlet service = WorkspaceLinkService.self\nlet handoff = WorkspaceLinkHandoff.self\n', None),
        ('constructor', 'import Foundation\nimport SaunaAPIIdentity\nlet subject = VerifiedSubject(userID: UUID())\n', ('initializer', 'inaccessible', 'internal')),
        ('decoding', 'import Foundation\nimport SaunaAPIIdentity\nfunc decode(_ data: Data) throws { _ = try JSONDecoder().decode(VerifiedSubject.self, from: data) }\n', ('Decodable',)),
        ('https_candidate', 'import SaunaAPIIdentity\nfunc configure(_ id: String, _ customer: String, _ staff: String) throws { _ = try PasskeyRelyingParty.httpsCandidates(id: id, customer: customer, staff: staff) }\n', ("cannot find 'PasskeyRelyingParty' in scope",)),
        ('account_bound_assertion', 'import Foundation\nimport SaunaAPIIdentity\nfunc verify(_ service: LivePasskeyVerifier, bytes: Data, stored: StoredPasskeyCredential) throws { _ = try service.verifyAccountBoundAssertion(credentialJSON: bytes, challenge: bytes, storedCredential: stored) }\n', ('inaccessible', 'internal')),
        ('link_service', 'import SaunaAPIIdentity\nlet service = WorkspaceLinkService.self\n', ("cannot find 'WorkspaceLinkService' in scope",)),
        ('link_handoff', 'import SaunaAPIIdentity\nlet handoff = WorkspaceLinkHandoff.self\n', ("cannot find 'WorkspaceLinkHandoff' in scope",)),
    ]
    with tempfile.TemporaryDirectory(prefix='sauna-identity-probe-') as temporary:
        for name, source, reason in probes:
            path = Path(temporary) / (name + '.swift')
            path.write_text(source)
            compiled = subprocess.run(['swiftc', '-swift-version', '6', '-typecheck', '-I', str(modules), *import_flags, str(path)], capture_output=True, text=True, timeout=60)
            if reason is None:
                if compiled.returncode:
                    raise RuntimeError('Expected identity type access did not compile')
            elif compiled.returncode == 0 or not all(marker in compiled.stderr for marker in reason):
                raise RuntimeError('Identity forgery was not rejected for the expected access/type reason')
    print('External identity type access succeeds; initializer, JSON decoding, HTTPS candidates, account-bound verification and Workspace link types are rejected')


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, OSError, ValueError, subprocess.SubprocessError):
        raise SystemExit('Identity boundary verification failed; compiler diagnostics suppressed.') from None
