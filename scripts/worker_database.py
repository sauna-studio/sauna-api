"""Credentials and completion checks for disposable PostgreSQL worker tests."""
import os
import secrets
import subprocess


def create_password(directory, name):
    if name not in ('worker-password', 'customer-password', 'cancellation-password', 'dispatch-password',
                    'release-password', 'delivery-password', 'assertion-password'):
        raise RuntimeError('Unexpected worker password file')
    path = directory / name
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as writer:
        writer.write(secrets.token_urlsafe(36).encode('ascii'))
    return path


def run_suite(args, root, *, suite, variables, receipt):
    build_keys = ('PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'DEVELOPER_DIR', 'SDKROOT', 'TOOLCHAINS', 'LANG', 'LC_ALL')
    env = {key: os.environ[key] for key in build_keys if key in os.environ}
    env.update(variables)
    # Filters matching zero tests and disabled tests may return zero.
    result = subprocess.run([*args, '--filter', suite], cwd=root, env=env, timeout=1200, capture_output=True)
    if result.returncode or result.stdout.splitlines().count(receipt.encode('ascii')) != 1:
        raise RuntimeError('Isolated worker database test did not complete')
    print(f'{suite} verified on isolated PostgreSQL 18', flush=True)
    return 0
