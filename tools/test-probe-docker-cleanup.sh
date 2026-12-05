#!/usr/bin/env bash
# No actual Docker calls in fault injection; real Docker follows in CI.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/probe-docker-cleanup.sh"
root="$(mktemp -d)"
trap 'rm -rf -- "$root"' EXIT
owner_label=org.20i.synthetic-run=test
wp=wp; wp_restore=restored; db=db
wpvol=wpvol; dbvol=dbvol; restorevol=restorevol; net=net
stage=fault-test
docker() {
  local kind op
  case "$1 $2" in
    'ps -aq') kind=container; op=list ;;
    'ps -a') kind=container; op=names ;;
    'volume ls') kind=volume; op=list ;;
    'network ls') kind=network; op=list ;;
    'rm -fv') kind=container; op=remove ;;
    'volume rm') kind=volume; op=remove ;;
    'network rm') kind=network; op=remove ;;
    'port wp')
      case "$mode" in port-error) return 1 ;; port-open) echo '80/tcp -> 0.0.0.0:1234' ;; esac
      return 0 ;;
    *) return 99 ;;
  esac
  case "$op" in
    list|names)
      if [[ "$mode" == query-error && "$kind" == container ]]; then return 1; fi
      if [[ "$mode" == final-query-error && -f "$root/removed-container" && "$kind" == container ]]; then return 1; fi
      if [[ -f "$root/$kind" ]]; then cat "$root/$kind"; fi
      if [[ "$mode" == foreign-name && "$op" == names && "$kind" == container ]]; then echo wp; fi
      return 0 ;;
    remove)
      if [[ "$mode" == removal-error && "$kind" == container ]]; then return 1; fi
      if [[ "$mode" != residual || "$kind" != container ]]; then
        awk -v id="$3" '$0 != id' "$root/$kind" > "$root/$kind.next"
        mv "$root/$kind.next" "$root/$kind"
      fi
      touch "$root/removed-$kind" ;;
  esac
}
setup_case() {
  rm -f "$root"/{container,volume,network,removed-container,removed-volume,removed-network}
  mode="$1"
  scratch="$(mktemp -d "$root/scratch.XXXXXX")"
  printf 'container-id\nhelper-id\n' > "$root/container"
  printf 'volume-id\n' > "$root/volume"
  printf 'network-id\n' > "$root/network"
}
run_case() {
  local expected="$2" rc=0
  setup_case "$1"
  (trap cleanup EXIT
   trap 'exit 143' TERM
   if [[ "$mode" == interrupted ]]; then
     kill -TERM "$BASHPID"
     exit 99
   fi
   exit "$expected") > "$root/log" 2>&1 || rc=$?
  case "$1" in
    healthy|interrupted)
      [[ "$rc" == "$expected" ]]
      grep -Fq 'PASS cleanup:' "$root/log" ;;
    *)
      [[ "$rc" == 1 ]]
      grep -Fxq 'FAIL cleanup' "$root/log"
      if grep -Fq 'PASS cleanup:' "$root/log"; then return 1; fi ;;
  esac
  [[ ! -e "$scratch" ]]
  printf 'PASS fault case %s\n' "$1"
}
run_case healthy 0
run_case query-error 0
run_case removal-error 0
run_case residual 0
run_case final-query-error 0
run_case foreign-name 0
run_case interrupted 143
mode=port-error
if assert_no_ports wp; then exit 1; fi
mode=port-open
if assert_no_ports wp; then exit 1; fi
mode=healthy
assert_no_ports wp
echo 'PASS port fault cases'
