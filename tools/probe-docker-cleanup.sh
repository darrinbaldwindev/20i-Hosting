#!/usr/bin/env bash
# Source-only helpers. Ownership is a random per-run Docker label.
# Never interpret a failed query as an empty inventory.
owned_inventory() {
  case "$1" in
    container) docker ps -aq --no-trunc --filter "label=$owner_label" ;;
    volume) docker volume ls -q --filter "label=$owner_label" ;;
    network) docker network ls -q --no-trunc --filter "label=$owner_label" ;;
    *) return 2 ;;
  esac
}
assert_no_ports() {
  local ports
  ports="$(docker port "$1")" || { echo 'FAIL port query' >&2; return 1; }
  [[ -z "$ports" ]] || { echo 'FAIL unexpected published port' >&2; return 1; }
}
assert_absent() {
  local kind ids names name
  for kind in container volume network; do
    ids="$(owned_inventory "$kind")" || return 1
    [[ -z "$ids" ]] || return 1
    case "$kind" in
      container)
        names="$(docker ps -a --format '{{.Names}}')" || return 1
        for name in "$wp_restore" "$wp" "$db"; do
          if grep -Fxq -- "$name" <<< "$names"; then return 1; fi
        done ;;
      volume)
        names="$(docker volume ls -q)" || return 1
        for name in "$restorevol" "$wpvol" "$dbvol"; do
          if grep -Fxq -- "$name" <<< "$names"; then return 1; fi
        done ;;
      network)
        names="$(docker network ls --format '{{.Name}}')" || return 1
        if grep -Fxq -- "$net" <<< "$names"; then return 1; fi ;;
    esac
  done
  return 0
}
cleanup_resources() {
  local kind ids id failed=0
  for kind in container volume network; do
    if ! ids="$(owned_inventory "$kind")"; then
      echo "FAIL $kind inventory query" >&2
      failed=1
      continue
    fi
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      # The list is filtered by this run's unguessable label, not a name prefix.
      # Container -v removes its anonymous volumes, never named mounts.
      case "$kind" in
        container) docker rm -fv "$id" >/dev/null || failed=1 ;;
        volume) docker volume rm "$id" >/dev/null || failed=1 ;;
        network) docker network rm "$id" >/dev/null || failed=1 ;;
      esac
    done <<< "$ids"
  done
  if ! assert_absent; then
    echo 'FAIL final Docker inventory' >&2
    failed=1
  fi
  rm -rf -- "$scratch" || failed=1
  if [[ -e "$scratch" || -L "$scratch" ]]; then
    echo 'FAIL scratch remains' >&2
    failed=1
  fi
  (( failed == 0 ))
}
cleanup() {
  local rc=$?
  trap - EXIT
  # Do not interrupt cleanup with a second ordinary signal.
  trap '' INT TERM
  if (( rc != 0 )); then printf 'FAIL stage=%s exit=%s\n' "$stage" "$rc" >&2; fi
  if ! cleanup_resources; then
    echo 'FAIL cleanup' >&2
    exit 1
  fi
  echo 'PASS cleanup: disposable resources removed; final inventories and scratch absent'
  exit "$rc"
}
