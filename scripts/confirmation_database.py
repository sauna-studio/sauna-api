"""Isolated, single-facility TCP fixture for the confirmation worker tests."""
import os
import secrets
import subprocess

BOOTSTRAP = r'''set -eu
umask 077
test "$1" = 0.0.0.0 && test "$2" = worker || exit 1
run_dir=$(mktemp -d /tmp/sauna-confirmation.XXXXXXXX)
cp -R /input/. "$run_dir/"
cp /approved/worker-password "$run_dir/worker-password"
chmod 600 "$run_dir/worker-password"
chown -R postgres:postgres "$run_dir"
exec gosu postgres env -i PATH=/usr/lib/postgresql/18/bin:/usr/local/bin:/usr/bin:/bin HOME="$run_dir" LANG=C.UTF-8 /bin/bash "$run_dir/start.sh" "$run_dir" "$1" "$3"
'''

START = r'''set -euo pipefail
umask 077
run_dir=$1
listen=$2
owner=$3
[[ $(id -un) == postgres && $run_dir =~ ^/tmp/sauna-confirmation\.[A-Za-z0-9]+$ && $HOME == "$run_dir" ]]
[[ $listen == 0.0.0.0 && $owner =~ ^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$ ]]
[[ $(postgres --version) == 'postgres (PostgreSQL) 18.'* ]]
database=sauna_confirmation_worker_test
cluster="$run_dir/cluster"
socket="$run_dir/socket"
mkdir -m 700 "$socket"
initdb --pgdata="$cluster" --auth-local=peer --auth-host=reject > "$run_dir/init.log" 2>&1
cat > "$cluster/pg_ident.conf" <<'CONF'
sauna_ci postgres sauna_admin
sauna_ci postgres sauna_app
sauna_ci postgres sauna_checkout_east
sauna_ci postgres sauna_checkout_west
sauna_ci postgres sauna_checkout_unused
sauna_ci postgres sauna_checkout_install
CONF
cat > "$cluster/pg_hba.conf" <<'CONF'
local all postgres peer
local sauna_confirmation_worker_test sauna_admin,sauna_app,sauna_checkout_east,sauna_checkout_west,sauna_checkout_unused,sauna_checkout_install peer map=sauna_ci
local all all reject
host all all 0.0.0.0/0 reject
host all all ::0/0 reject
CONF
start_cluster() {
    pg_ctl --pgdata="$cluster" --log="$run_dir/server.log" --wait start \
        --options="-c listen_addresses='$1' -c unix_socket_directories='$socket' -c unix_socket_permissions=0700 -c password_encryption=scram-sha-256 -c log_statement=none -c log_min_error_statement=panic -c log_error_verbosity=terse -c track_functions=pl -c sauna.disposable_confirmation=on -c sauna.confirmation_run='$owner'" > /dev/null
}
query() {
    psql --no-password --no-psqlrc --host="$socket" --username="$1" --dbname="$2" \
        --set=ON_ERROR_STOP=1 --tuples-only --no-align "${@:3}"
}
start_cluster ''
trap 'pg_ctl --pgdata="$cluster" --mode=immediate --wait stop > /dev/null 2>&1 || true' EXIT
query postgres postgres <<'SQL' > "$run_dir/setup.log" 2>&1
CREATE ROLE sauna_admin LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE sauna_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE DATABASE sauna_confirmation_worker_test OWNER sauna_admin;
SQL
query postgres "$database" -c "SET statement_timeout='10s';
    $(cat "$run_dir/prerequisites-bootstrap.sql")" > "$run_dir/prerequisites.log" 2>&1
verify_sql=$(cat "$run_dir/prerequisites-verify.sql")
[[ $(query sauna_admin "$database" -c "$verify_sql") == 1 ]]
query sauna_admin "$database" -c "SET statement_timeout='10s';
    $(cat "$run_dir/schema.sql")
    REVOKE CREATE ON SCHEMA public FROM PUBLIC, sauna_app;" > "$run_dir/schema.log" 2>&1
/bin/bash "$run_dir/scripts/confirmation_replay.sh" "$run_dir" worker > "$run_dir/roles.log" 2>&1
[[ $(query sauna_admin "$database" -c "$verify_sql") == 1 ]]
query postgres postgres --set=secret_file="$run_dir/worker-password" <<'SQL' >> "$run_dir/setup.log" 2>&1
SELECT set_config('sauna.worker_password_file', :'secret_file', false);
DO $body$
DECLARE value text := pg_read_file(current_setting('sauna.worker_password_file'));
BEGIN
 IF value !~ '^[A-Za-z0-9_-]{48}$' THEN RAISE EXCEPTION 'Invalid worker password file'; END IF;
 EXECUTE format('ALTER ROLE sauna_checkout_east PASSWORD %L', value);
END;
$body$;
SQL
rm "$run_dir/worker-password"
pg_ctl --pgdata="$cluster" --mode=fast --wait stop > /dev/null
# The VM maps only host loopback. Remove all test peer mappings before TCP.
: > "$cluster/pg_ident.conf"
cat > "$cluster/pg_hba.conf" <<'CONF'
local all postgres peer
local all all reject
host sauna_confirmation_worker_test sauna_checkout_east 0.0.0.0/0 scram-sha-256
host all all 0.0.0.0/0 reject
host all all ::0/0 reject
CONF
start_cluster "$listen"
[[ $(query postgres postgres -c 'SHOW data_directory') == "$cluster" ]]
[[ $(query postgres postgres -c 'SHOW listen_addresses') == "$listen" ]]
[[ $(query postgres postgres -c 'SHOW sauna.confirmation_run') == "$owner" ]]
[[ $(query postgres postgres -c "SELECT count(*) FILTER (WHERE error IS NOT NULL)=0
    AND count(*) FILTER (WHERE type <> 'local' AND auth_method <> 'reject')=1
    AND count(*) FILTER (WHERE type='host' AND auth_method='scram-sha-256'
        AND database=ARRAY['sauna_confirmation_worker_test'] AND user_name=ARRAY['sauna_checkout_east'])=1
    FROM pg_hba_file_rules") == t ]]
reject_login() {
    if PGSSLMODE=disable PGGSSENCMODE=disable PGCONNECT_TIMEOUT=3 psql --no-password --no-psqlrc \
        --host=127.0.0.1 --username="$1" --dbname="$2" -c 'SELECT 1' > "$run_dir/denied.log" 2>&1; then
        exit 1
    fi
    grep -Fq 'pg_hba.conf rejects connection' "$run_dir/denied.log"
}
reject_login sauna_checkout_east postgres
reject_login sauna_checkout_west "$database"
reject_login sauna_app "$database"
reject_login postgres "$database"
touch /tmp/sauna-integration-ready
while sleep 30; do :; done
'''


def create_password(directory):
    path = directory / 'worker-password'
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as writer:
        writer.write(secrets.token_urlsafe(36).encode('ascii'))
    return path


def run_swift(args, root, password, owner):
    build_keys = ('PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'DEVELOPER_DIR', 'SDKROOT', 'TOOLCHAINS', 'LANG', 'LC_ALL')
    env = {key: os.environ[key] for key in build_keys if key in os.environ}
    env.update(SAUNA_CONFIRMATION_TEST_PASSWORD_FILE=str(password), SAUNA_CONFIRMATION_TEST_RUN=owner)
    # A missing filter target or a disabled Swift test can return zero. Require
    # one receipt from the current run, after every assertion has completed.
    result = subprocess.run([*args, '--filter', 'ConfirmationWorkerDatabaseTests'], cwd=root, env=env,
                            timeout=1200, capture_output=True)
    receipt = f'confirmation-worker-verified {owner}'.encode('ascii')
    if result.returncode or result.stdout.splitlines().count(receipt) != 1:
        raise RuntimeError('Confirmation database test did not complete')
    print('Confirmation worker verified on isolated PostgreSQL 18', flush=True)
    return 0
