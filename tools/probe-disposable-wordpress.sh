#!/usr/bin/env bash
# Synthetic runner capability only; no customer data or provider access.
set -Eeuo pipefail
umask 077
tag="20i-probe-$$_$(date +%s)"
net="$tag-net"; db="$tag-db"; wp="$tag-wp"; wp_restore="$tag-wp-restored"
dbvol="$tag-dbvol"; wpvol="$tag-wpvol"; restorevol="$tag-restorevol"
scratch="$(mktemp -d)"
stage=setup
cleanup() {
  local rc=$? failed=0
  trap - EXIT
  if (( rc != 0 )); then printf 'FAIL stage=%s exit=%s\n' "$stage" "$rc" >&2; fi
  for container in "$wp_restore" "$wp" "$db"; do
    if docker container inspect "$container" >/dev/null 2>&1; then
      docker rm -f "$container" >/dev/null || failed=1
    fi
  done
  for volume in "$restorevol" "$wpvol" "$dbvol"; do
    if docker volume inspect "$volume" >/dev/null 2>&1; then
      docker volume rm "$volume" >/dev/null || failed=1
    fi
  done
  if docker network inspect "$net" >/dev/null 2>&1; then
    docker network rm "$net" >/dev/null || failed=1
  fi
  rm -rf -- "$scratch" || failed=1
  if (( failed != 0 )); then echo 'FAIL cleanup' >&2; exit 1; fi
  echo 'PASS cleanup: disposable resources removed'
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
dbimage='mariadb:11.4@sha256:221c31c85c2243416cd7067326bc803694243bcf1d1edd3e655bee3e3124a476'
wpimage='wordpress:php8.2-apache@sha256:2786db67508e6571257ecd08b7aab47130f16b4cd7625ccd17abae5574d74114'
cliimage='wordpress:cli@sha256:a952446de3c7cd9401d75a89c4e73f7123f500d9a3a981a9b72a936b8c390737'
stage=image-pull
for image in "$dbimage" "$wpimage" "$cliimage"; do docker pull "$image" >/dev/null; done
stage=isolated-network
docker network create --internal "$net" >/dev/null
test "$(docker network inspect -f '{{.Internal}}' "$net")" = true
docker volume create "$dbvol" >/dev/null
docker volume create "$wpvol" >/dev/null
dbpass="$(python3 -c 'import secrets;print(secrets.token_hex(24))')"
rootpass="$(python3 -c 'import secrets;print(secrets.token_hex(24))')"
stage=containers
docker run -d --name "$db" --network "$net" -v "$dbvol:/var/lib/mysql" \
  -e MARIADB_ROOT_PASSWORD="$rootpass" -e MARIADB_DATABASE=wordpress \
  -e MARIADB_USER=wp -e MARIADB_PASSWORD="$dbpass" "$dbimage" >/dev/null
docker run -d --name "$wp" --network "$net" -v "$wpvol:/var/www/html" \
  -e WORDPRESS_DB_HOST="$db:3306" -e WORDPRESS_DB_NAME=wordpress \
  -e WORDPRESS_DB_USER=wp -e WORDPRESS_DB_PASSWORD="$dbpass" \
  -e WORDPRESS_CONFIG_EXTRA="define('WP_ENVIRONMENT_TYPE','local'); define('DISABLE_WP_CRON',true); define('WP_HTTP_BLOCK_EXTERNAL',true);" \
  "$wpimage" >/dev/null
test -z "$(docker port "$wp")"
test -z "$(docker port "$db")"
wpcli() {
  docker run --rm --network "$net" --volumes-from "$wp" \
    -e WORDPRESS_DB_HOST="$db:3306" -e WORDPRESS_DB_NAME=wordpress \
    -e WORDPRESS_DB_USER=wp -e WORDPRESS_DB_PASSWORD="$dbpass" \
    -e WORDPRESS_CONFIG_EXTRA="define('WP_ENVIRONMENT_TYPE','local'); define('DISABLE_WP_CRON',true); define('WP_HTTP_BLOCK_EXTERNAL',true);" \
    --user 33:33 --workdir /var/www/html "$cliimage" wp "$@"
}
# The DB client reads a temporary option file inside the disposable DB
# container. The random password is never a client command-line argument.
# The container daemon/root can still inspect its environment.
dbcli() {
  docker exec -i "$db" sh -c '
    set -eu
    : "${MARIADB_USER:?}" "${MARIADB_PASSWORD:?}" "${MARIADB_DATABASE:?}"
    umask 077
    f="$(mktemp)"
    trap "rm -f -- \"$f\"" EXIT
    printf "[client]\nuser=%s\npassword=%s\n" "$MARIADB_USER" "$MARIADB_PASSWORD" > "$f"
    cmd="$1"; shift
    "$cmd" --defaults-extra-file="$f" "$@" "$MARIADB_DATABASE"
  ' sh "$@"
}
stage=readiness
ready=0
for _ in $(seq 1 90); do
  if docker exec "$wp" test -f /var/www/html/wp-config.php &&
     dbcli mariadb -e "SELECT 1" >/dev/null 2>&1; then
    ready=1; break
  fi
  sleep 2
done
test "$ready" = 1
stage=install
wpcli core install --url=http://example.invalid --title="Synthetic runner probe" \
  --admin_user=probe_admin --admin_email=probe@example.invalid --skip-email >/dev/null
wpcli core is-installed
wpcli eval 'if (wp_get_environment_type() !== "local" || is_multisite() || !WP_HTTP_BLOCK_EXTERNAL || !DISABLE_WP_CRON) { exit(1); }'
echo 'PASS isolated single-site local WordPress'
wpcli core version
wpcli --version
docker exec "$wp" php -r 'echo "Web PHP ".PHP_VERSION.PHP_EOL;'
inventory() {
  wpcli eval 'global $wpdb; echo wp_json_encode($wpdb->get_results("SELECT * FROM {$wpdb->posts} ORDER BY ID", ARRAY_A));'
}
# Ordered logical SQL snapshot of the complete disposable database. Do not
# log dump contents (they include generated credentials and synthetic rows).
logical_dump() {
  dbcli mariadb-dump --single-transaction --skip-lock-tables \
    --skip-comments --skip-dump-date --order-by-primary --hex-blob
}
assert_database_restored() {
  logical_dump > "$scratch/restored-full.sql"
  if ! cmp -s "$scratch/db.sql" "$scratch/restored-full.sql"; then
    echo 'FAIL complete logical database snapshot differs after restore' >&2
    return 1
  fi
  echo 'PASS complete logical database snapshot restored'
}
# Warm the synthetic default theme before snapshotting: the first real
# frontend request can materialize a core-managed navigation record.
probe_homepage() {
  ready=0
  for _ in $(seq 1 30); do
    if docker exec "$1" php -r '
      $ctx = stream_context_create(["http" => ["header" => "Host: example.invalid\r\n", "timeout" => 5, "follow_location" => 0]]);
      $body = @file_get_contents("http://127.0.0.1/", false, $ctx);
      if ($body === false || !preg_match("~^HTTP/\S+ 200(?: |$)~", $http_response_header[0] ?? "") ||
          !str_contains($body, "Synthetic runner probe") || !str_contains($body, "Hello world!")) { exit(1); }
    ' >/dev/null 2>&1; then
      ready=1; break
    fi
    sleep 2
  done
  test "$ready" = 1
}
compare_posts() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
before, after = ({str(r["ID"]): r for r in json.load(open(p))} for p in sys.argv[1:3])
added = sorted(set(after) - set(before))
removed = sorted(set(before) - set(after))
changed = {i: sorted(k for k in set(before[i]) | set(after[i])
                      if before[i].get(k) != after[i].get(k))
           for i in sorted(set(before) & set(after)) if before[i] != after[i]}
# Only IDs, types, and changed field names; no data values in logs.
print("POST_DIFF", sys.argv[3], json.dumps({
    "added": [{"id": i, "type": after[i]["post_type"], "status": after[i]["post_status"]} for i in added],
    "removed": removed, "changed_fields": changed}, sort_keys=True))
if sys.argv[3] == "initial-warmup":
    assert not removed and not changed
    assert len(added) == 1
    assert after[added[0]]["post_type"] == "wp_navigation"
    assert after[added[0]]["post_status"] == "publish"
else:
    assert not added and not removed and not changed
PY
}
stage=initial-frontend-warmup
inventory > "$scratch/pre-warmup.json"
probe_homepage "$wp"
inventory > "$scratch/post-warmup.json"
compare_posts "$scratch/pre-warmup.json" "$scratch/post-warmup.json" initial-warmup
probe_homepage "$wp"
inventory > "$scratch/stable-warmup.json"
compare_posts "$scratch/post-warmup.json" "$scratch/stable-warmup.json" stable-warmup
echo 'PASS initial frontend baseline stabilized'
stage=snapshot
inventory > "$scratch/before.json"
logical_dump > "$scratch/db.sql"
test -s "$scratch/db.sql"
stage=draft
post="$(wpcli post create --post_type=post --post_status=draft --post_title='Synthetic disposable draft' --post_name=synthetic-disposable-probe --porcelain)"
[[ "$post" =~ ^[1-9][0-9]*$ ]]
test "$(wpcli post get "$post" --field=post_status)" = draft
inventory > "$scratch/after.json"
python3 - "$scratch/before.json" "$scratch/after.json" "$post" <<'PY'
import json,sys
before=json.load(open(sys.argv[1])); after=json.load(open(sys.argv[2]))
new=[x for x in after if str(x["ID"])==sys.argv[3]]
assert len(new)==1 and new[0]["post_status"]=="draft" and new[0]["post_type"]=="post"
assert [x for x in after if str(x["ID"])!=sys.argv[3]]==before
PY
echo 'PASS synthetic draft and unchanged pre-existing post inventory'
stage=nonpost-mutations
# Verify a real option and user mutation outside wp_posts, so a post-only
# restoration cannot satisfy the database rollback test.
wpcli option add 20i_synthetic_rollback_probe synthetic-marker >/dev/null
test "$(wpcli option get 20i_synthetic_rollback_probe)" = synthetic-marker
uid="$(wpcli user create probe_rollback_user rollback@example.invalid --role=subscriber --porcelain)"
[[ "$uid" =~ ^[1-9][0-9]*$ ]]
test "$(wpcli user get "$uid" --field=user_login)" = probe_rollback_user
logical_dump > "$scratch/mutated-full.sql"
if cmp -s "$scratch/db.sql" "$scratch/mutated-full.sql"; then
  echo 'FAIL mutation did not alter logical database snapshot' >&2
  exit 1
fi
echo 'PASS non-post synthetic user and option mutations verified'
stage=restore
dbcli mariadb < "$scratch/db.sql"
assert_database_restored
inventory > "$scratch/restored.json"
cmp "$scratch/before.json" "$scratch/restored.json"
echo 'PASS disposable database restore: post inventory matches baseline'
echo 'SYNTHETIC_RUNTIME_PROBE_PASS_NOT_IMPORT_OR_DEPLOYMENT_APPROVAL'
stage=importer-source
test "$(git -C upstream-importer rev-parse HEAD)" = 2fd6589b4db2e1551ea7826f1ebe2dcc3db9f362
docker cp upstream-importer/src "$wp:/var/www/html/20i-importer"
docker cp tools/probe-synthetic-wxr-import.php "$wp:/var/www/html/20i-import-probe.php"
stage=synthetic-import
import_rc=0
wpcli eval-file /var/www/html/20i-import-probe.php > "$scratch/import.log" 2>&1 || import_rc=$?
cat "$scratch/import.log"
stage=import-restore
dbcli mariadb < "$scratch/db.sql"
assert_database_restored
inventory > "$scratch/import-restored.json"
cmp "$scratch/before.json" "$scratch/import-restored.json"
echo 'PASS synthetic importer database restore: full post rows match baseline'
test "$import_rc" = 0
grep -Fxq 'SYNTHETIC_WXR_IMPORT_PASS_NOT_TARGET_ADMISSION' "$scratch/import.log"

# Test a separate clean-volume restore, not a destructive in-place overwrite.
# The baseline contains only disposable synthetic files; keep its bytes private
# to runner scratch and never upload or print the archive.
stage=filesystem-baseline
docker exec "$wp" sh -c 'umask 077; mkdir /var/www/html/.20i-rollback-probe; printf "%s\n" baseline > /var/www/html/.20i-rollback-probe/marker'
docker exec "$wp" tar --sort=name --numeric-owner --format=gnu -cf - -C /var/www/html . > "$scratch/files-before.tar"
test -s "$scratch/files-before.tar"
stage=filesystem-mutation
docker exec "$wp" sh -c 'printf "%s\n" changed > /var/www/html/.20i-rollback-probe/marker; printf "%s\n" extra > /var/www/html/.20i-rollback-probe/extra'
docker exec "$wp" sh -c 'test "$(cat /var/www/html/.20i-rollback-probe/marker)" = changed && test -f /var/www/html/.20i-rollback-probe/extra'
docker exec "$wp" tar --sort=name --numeric-owner --format=gnu -cf - -C /var/www/html . > "$scratch/files-mutated.tar"
if cmp -s "$scratch/files-before.tar" "$scratch/files-mutated.tar"; then
  echo 'FAIL synthetic filesystem mutation did not change archive' >&2
  exit 1
fi
echo 'PASS synthetic filesystem mutations verified'
stage=filesystem-restore
docker volume create "$restorevol" >/dev/null
docker run --rm -i --network none --entrypoint tar \
  --mount "type=volume,source=$restorevol,target=/var/www/html,volume-nocopy" \
  "$wpimage" --numeric-owner -xpf - -C /var/www/html < "$scratch/files-before.tar"
docker run --rm --network none --entrypoint tar \
  --mount "type=volume,source=$restorevol,target=/var/www/html,volume-nocopy" \
  "$wpimage" --sort=name --numeric-owner --format=gnu -cf - -C /var/www/html . > "$scratch/files-restored.tar"
if ! cmp -s "$scratch/files-before.tar" "$scratch/files-restored.tar"; then
  echo 'FAIL restored clean volume differs from baseline archive' >&2
  exit 1
fi
docker run --rm --network none --entrypoint sh \
  --mount "type=volume,source=$restorevol,target=/var/www/html,volume-nocopy" \
  "$wpimage" -c 'test "$(cat /var/www/html/.20i-rollback-probe/marker)" = baseline && test ! -e /var/www/html/.20i-rollback-probe/extra'
echo 'PASS complete synthetic WordPress filesystem archive restored into clean volume'

# Boot the restored files with the restored database, not the original
# web container. No port publishing or non-synthetic requests.
stage=restored-boot
docker stop "$wp" >/dev/null
test "$(docker inspect -f '{{.State.Running}}' "$wp")" = false
docker run -d --name "$wp_restore" --network "$net" \
  --mount "type=volume,source=$restorevol,target=/var/www/html,volume-nocopy" \
  -e WORDPRESS_DB_HOST="$db:3306" -e WORDPRESS_DB_NAME=wordpress \
  -e WORDPRESS_DB_USER=wp -e WORDPRESS_DB_PASSWORD="$dbpass" \
  -e WORDPRESS_CONFIG_EXTRA="define('WP_ENVIRONMENT_TYPE','local'); define('DISABLE_WP_CRON',true); define('WP_HTTP_BLOCK_EXTERNAL',true);" \
  "$wpimage" >/dev/null
test -z "$(docker port "$wp_restore")"
test "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/www/html"}}{{.Name}}{{end}}{{end}}' "$wp_restore")" = "$restorevol"
test "$(docker network inspect -f '{{.Internal}}' "$net")" = true
wp="$wp_restore" inventory > "$scratch/boot-before-http.json"
compare_posts "$scratch/before.json" "$scratch/boot-before-http.json" restored-before-http
probe_homepage "$wp_restore"
echo 'PASS restored WordPress served expected synthetic homepage over internal HTTP'
wp="$wp_restore" wpcli core is-installed
wp="$wp_restore" wpcli eval 'if (wp_get_environment_type() !== "local" || is_multisite() || !WP_HTTP_BLOCK_EXTERNAL || !DISABLE_WP_CRON || get_option("blogname") !== "Synthetic runner probe" || !get_user_by("login","probe_admin") || get_user_by("login","probe_rollback_user") || get_option("20i_synthetic_rollback_probe", null) !== null) { exit(1); }'
wp="$wp_restore" inventory > "$scratch/boot-restored.json"
compare_posts "$scratch/before.json" "$scratch/boot-restored.json" restored-after-http
cmp "$scratch/before.json" "$scratch/boot-restored.json"
echo 'PASS restored WordPress CLI and complete baseline post inventory'
echo 'SYNTHETIC_RECOVERY_BOOT_PASS_NOT_PROVIDER_ADMISSION'
