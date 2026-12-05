#!/bin/bash
# The operations in Table 6, tried one at a time, and the checks around them.
# Every result is one JSON line in $RES/probes.jsonl:
#   {ts, label, cluster, op, code, ok, expect, body}
# "expect" is what Table 6 (or the HLD's OPS-B paragraph) says should happen
# for that label; ok is whether the call succeeded (2xx).
#
#   checks.sh probe <cluster> <label> <expect: all|reads>
#       KV read, leaf signing, AppRole login, token renewal, KV write, PKI role
#       change, CA configuration change. expect=reads: the reads, signing,
#       login and renewal should succeed and the writes fail (a PR secondary
#       during a PR cut); expect=all: everything should succeed.
#   checks.sh revoke-setup          two stored leafs on the primary (control, cut)
#   checks.sh revoke <cluster> <control|cut> <label> <expect: ok|fail>
#   checks.sh revoke-confirm <control|cut>   wait until the primary shows it revoked
#   checks.sh opsb-setup            log in once with consul-sim and limited-use
#                                   on the PR secondary, so their entities exist
#   checks.sh opsb <label> [fail|ok] the three OPS-B logins on the PR secondary;
#                                   the last two should fail during a PR cut
#   checks.sh marker-write | marker-read <label>   stale data, shown directly
#   checks.sh tokens <label>        renew the periodic load tokens and the PR
#                                   secondary's admin token (24-hour period), so
#                                   a PR hold past 24 h keeps its load and probes
#
# During a PR secondary's catch-up (issue #32: 503s during Merkle diff and sync):
#   checks.sh node-probes <cluster> <label> <stop file>
#       every NODE_PROBE_EVERY (5 s) until the stop file exists, on each node
#       directly (not through the NLB), with its own loop and a 5 s timeout:
#       its role (sys/health), then an AppRole login, renewal and revoke of
#       that token, a leaf signing and a KV write, one line each in
#       $RES/node-probes.jsonl with the code and time taken
#   checks.sh dump <cluster> <label>
#       the active node's goroutines (sys/pprof/goroutine?debug=2, 60 s limit)
#       to $RES/dumps/, and SIGUSR2 to its Vault, which writes them to the
#       Vault log too (in case the API call hangs). If no node answers as
#       active: the node the probes last saw as active, else every node.
#   checks.sh dumps-during <cluster> <label> <stop file>
#       a dump 15 s into each Merkle diff and Merkle sync, until the stop file exists
#   checks.sh node-logs <cluster> <label> <since epoch s>
#       from each node, to $RES/node-logs/: the audit entries with an error
#       (audit.log and its rotated copies, which rotate within about 30 min
#       under load, so this runs straight after catch-up), and the Vault log
#       since <since>, which has the SIGUSR2 dumps
. /opt/perf/scripts/repl/lib.sh

PROBES="$RES/probes.jsonl"

record() { # record <label> <cluster> <op> <expect ok|fail> <"code body">
  local code=${5%% *} body=${5#* }
  jq -cn --arg ts "$(now)" --arg label "$1" --arg cluster "$2" --arg op "$3" --arg expect "$4" \
    --arg code "$code" --arg body "$body" \
    '{ts: $ts, label: $label, cluster: $cluster, op: $op, code: ($code | tonumber? // 0),
      ok: ($code | test("^2")), expect: $expect, body: ($body | .[0:300])}
     | .as_expected = ((.ok and .expect == "ok") or ((.ok | not) and .expect == "fail"))' >> "$PROBES"
  log "probe $1 $2 $3: ${code} (expect $4)"
}

csr() {
  local d="$STATE_DIR/probe-csr"
  [ -s "$d.csr" ] || openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$d.key" -out "$d.csr" -subj "/CN=probe" -addext "subjectAltName=URI:spiffe://perf.consul/svc/probe" 2>/dev/null
  jq -Rs . "$d.csr"
}

approle() { jq -c '{role_id, secret_id}' "$STATE_DIR/approle-$1.json"; }

probe() {
  local c=$1 label=$2 expect=$3 w r tok res
  w=fail
  [ "$expect" = all ] && w=ok
  record "$label" "$c" kv_read ok "$(api "$c" GET kv_perf/data/probe)"
  record "$label" "$c" leaf_sign ok "$(api "$c" POST pki_perf/sign/leaf-nostore "{\"csr\": $(csr), \"ttl\": \"1h\"}")"
  res=$(TOKEN_OVERRIDE=none api "$c" POST auth/approle/login "$(approle consul-sim)")
  record "$label" "$c" approle_login ok "$res"
  tok=$(jq -r '.auth.client_token // empty' <<<"${res#* }" 2>/dev/null || true)
  if [ -n "$tok" ]; then
    record "$label" "$c" token_renew ok "$(TOKEN_OVERRIDE=$tok api "$c" POST auth/token/renew-self '{"increment": "1h"}')"
    TOKEN_OVERRIDE=$tok api "$c" POST auth/token/revoke-self >/dev/null
  else
    record "$label" "$c" token_renew ok "000 no token from the login"
  fi
  record "$label" "$c" kv_write "$w" "$(api "$c" POST "kv_perf/data/probe-$c" "{\"data\": {\"label\": \"$label\"}}")"
  record "$label" "$c" pki_role_change "$w" "$(api "$c" POST pki_perf/roles/probe-role '{"allow_any_name": true, "ttl": "1h", "no_store": true}')"
  record "$label" "$c" ca_config_change "$w" "$(api "$c" POST pki_perf/intermediate/generate/internal '{"common_name": "probe", "key_type": "ec", "key_bits": 256}')"
}

NODE_PROBES="$RES/node-probes.jsonl"

node_record() { # node_record <label> <cluster> <ip> <role> <op> <"code ms body">
  local code ms body
  read -r code ms body <<<"$6"
  jq -cn --arg ts "$(now)" --arg label "$1" --arg cluster "$2" --arg node "$3" --arg role "$4" --arg op "$5" \
    --arg code "$code" --arg ms "$ms" --arg body "$body" \
    '{ts: $ts, label: $label, cluster: $cluster, node: $node, role: $role, op: $op,
      code: ($code | tonumber? // 0), ms: ($ms | tonumber? // 0), body: ($body | .[0:300])}' >> "$NODE_PROBES"
}

node_probe() { # node_probe <cluster> <label> <ip>: one round on one node
  local c=$1 label=$2 ip=$3 role res tok
  role=$(node_role "$c" "$ip")
  res=$(TOKEN_OVERRIDE=none node_api "$c" "$ip" POST auth/approle/login "$(approle consul-sim)")
  node_record "$label" "$c" "$ip" "$role" approle_login "$res"
  tok=$(jq -r '.auth.client_token // empty' <<<"${res#* * }" 2>/dev/null || true)
  if [ -n "$tok" ]; then
    node_record "$label" "$c" "$ip" "$role" token_renew "$(TOKEN_OVERRIDE=$tok node_api "$c" "$ip" POST auth/token/renew-self '{"increment": "1h"}')"
    node_record "$label" "$c" "$ip" "$role" token_revoke "$(TOKEN_OVERRIDE=$tok node_api "$c" "$ip" POST auth/token/revoke-self)"
  fi
  node_record "$label" "$c" "$ip" "$role" leaf_sign "$(node_api "$c" "$ip" POST pki_perf/sign/leaf-nostore "{\"csr\": $(csr), \"ttl\": \"1h\"}")"
  node_record "$label" "$c" "$ip" "$role" kv_write "$(node_api "$c" "$ip" POST "kv_perf/data/node-probe-$ip" "{\"data\": {\"label\": \"$label\"}}")"
}

dump() { # dump <cluster> <label>
  local c=$1 label=$2 d ip ips="" st stamp fqdn
  d="$RES/dumps"
  mkdir -p "$d"
  st=$(repl_state "$c" performance 2>/dev/null || echo unknown)
  stamp=$(date -u +%H%M%S)
  fqdn=$(cl "$c" fqdn)
  for ip in $(node_ips "$c"); do [ "$(node_role "$c" "$ip")" = active ] && { ips=$ip; break; }; done
  # sys/health can hang on a stuck active node too: then the node the probes
  # last saw as active, and failing that, every node.
  if [ -z "$ips" ] && [ -s "$NODE_PROBES" ]; then
    ips=$(tail -n 1000 "$NODE_PROBES" | jq -r --arg c "$c" 'select(.cluster == $c and .role == "active") | .node' | tail -1)
  fi
  [ -n "$ips" ] || ips=$(node_ips "$c")
  for ip in $ips; do
    (
      # A hang (code 000 after 60 s) is itself a result: the node isn't completing requests.
      res=$(curl -s --max-time 60 --cacert "$VAULT_CACERT" --resolve "$fqdn:8200:$ip" -H "X-Vault-Token: $(token "$c")" \
        -w '%{http_code} %{time_total}' -o "$d/$label-$stamp-$ip-goroutine.txt" "https://$fqdn:8200/v1/sys/pprof/goroutine?debug=2" || true)
      id=$(nodes "$c" | awk -v ip="$ip" '$2 == ip {print $1}')
      sig=$(ssm_run "$(cl "$c" region)" 30 'kill -USR2 "$(pidof vault)" && echo sent' "$id" | sed -E 's/^i-[0-9a-f]+ //' || true)
      event dump cluster "$c" label "$label" state "$st" vault_node "$ip" pprof_code "${res%% *}" pprof_secs "${res#* }" sigusr2 "$sig"
      log "dump $label: $c $ip ($st), pprof ${res%% *}, SIGUSR2 $sig"
    ) &
  done
  wait
}

# presign <key>: a presigned S3 PUT URL from this load generator's role (the
# Vault nodes have no S3 access). SigV4 on the regional endpoint: a new
# bucket answers the global endpoint with a redirect for a while.
presign() {
  python3 -c '
import sys, boto3
from botocore.config import Config
r, b, k = sys.argv[1:4]
s3 = boto3.client("s3", region_name=r, endpoint_url=f"https://s3.{r}.amazonaws.com", config=Config(signature_version="s3v4"))
print(s3.generate_presigned_url("put_object", Params={"Bucket": b, "Key": k}, ExpiresIn=3600))' \
    "$PERF_BUCKET_REGION" "$PERF_BUCKET" "$1"
}

# node_file <cluster> <id> <ip> <label> <name> <shell producing the content on the node>
# Gzips the output on the node, PUTs it to S3, and copies it into $RES/node-logs/.
node_file() {
  local c=$1 id=$2 ip=$3 label=$4 name=$5 cmd=$6 key f url out ok=false
  f="$label-$c-$ip-$name.gz"
  key="results/$(basename "$RES")/node-logs/$f"
  if url=$(presign "$key"); then
    out=$(ssm_run "$(cl "$c" region)" 900 "($cmd) | gzip > /tmp/perf-$name.gz; echo \$(stat -c %s /tmp/perf-$name.gz) bytes, PUT \$(curl -s -o /dev/null -w '%{http_code}' -T /tmp/perf-$name.gz '$url'); rm -f /tmp/perf-$name.gz" "$id" |
      sed -E 's/^i-[0-9a-f]+ //')
    aws s3 cp --only-show-errors --region "$PERF_BUCKET_REGION" "s3://$PERF_BUCKET/$key" "$RES/node-logs/$f" && ok=true
  else
    out="no presigned URL (boto3 missing?)"
  fi
  event node_log cluster "$c" label "$label" vault_node "$ip" file "$name" ok "$ok" result "$out"
  $ok || log "node-logs: $f not collected: $out"
}

case "${1:-}" in
node-probes)
  c=${2:?cluster}
  label=${3:?label}
  stop=${4:?stop file}
  # Short timeouts, and a loop per node, so a stuck node doesn't slow the others' probes.
  export API_TIMEOUT=${NODE_PROBE_TIMEOUT:-5}
  ips=$(node_ips "$c")
  event node_probes_start cluster "$c" label "$label" nodes "$ips"
  for ip in $ips; do
    (
      until [ -e "$stop" ]; do
        node_probe "$c" "$label" "$ip" || true
        sleep "$(to_secs "${NODE_PROBE_EVERY:-5s}")"
      done
    ) &
  done
  wait
  event node_probes_stop cluster "$c" label "$label"
  ;;
dump)
  dump "${2:?cluster}" "${3:?label}"
  ;;
dumps-during)
  c=${2:?cluster}
  label=${3:?label}
  stop=${4:?stop file}
  last=
  until [ -e "$stop" ]; do
    st=$(repl_state "$c" performance 2>/dev/null || echo unknown)
    if [ "$st" != "$last" ] && { [ "$st" = merkle-diff ] || [ "$st" = merkle-sync ]; }; then
      sleep 15
      dump "$c" "$label-$st" || true
    fi
    last=$st
    sleep 2
  done
  ;;
node-logs)
  c=${2:?cluster}
  label=${3:?label}
  since=${4:?since (epoch s)}
  mkdir -p "$RES/node-logs"
  while read -r id ip; do
    # The audit log's entries with an error (it rotates within about 30 min
    # under load), and the Vault log since the cut ended, which has the
    # SIGUSR2 goroutine dumps.
    node_file "$c" "$id" "$ip" "$label" audit-errors \
      "cd /var/log/vault && cat \$(ls -tr audit.log*) | grep -F '\"error\":\"'" &
    node_file "$c" "$id" "$ip" "$label" vault-journal "journalctl -u vault --no-pager --since @$since" &
  done < <(nodes "$c")
  wait
  ;;
probe)
  probe "${2:?cluster}" "${3:?label}" "${4:?expect all|reads}"
  ;;
revoke-setup)
  for n in control cut; do
    [ -s "$STATE_DIR/revoke-$n" ] && continue
    # 168h (the leaf-store role's max): the "cut" leaf is revoked after the PR
    # hold, and Vault doesn't put an expired certificate on the CRL. So a
    # PR_HOLD needs to stay under about 6 days.
    serial=$(v primary write -format=json pki_perf/issue/leaf-store common_name="revoke-$n" ttl=168h | jq -er .data.serial_number)
    [ -n "$serial" ] || die "revoke-setup: no serial for $n"
    echo "$serial" > "$STATE_DIR/revoke-$n.tmp" && mv "$STATE_DIR/revoke-$n.tmp" "$STATE_DIR/revoke-$n"
    event revoke_setup leaf "$n" serial "$(cat "$STATE_DIR/revoke-$n")"
  done
  ;;
revoke)
  c=${2:?cluster}
  n=${3:?control|cut}
  record "${4:?label}" "$c" "cross_cluster_revoke_$n" "${5:?ok|fail}" \
    "$(api "$c" POST pki_perf/revoke "{\"serial_number\": \"$(cat "$STATE_DIR/revoke-$n")\"}")"
  ;;
revoke-confirm)
  n=${2:?control|cut}
  s=$(now_s)
  until [ "$(v primary read -format=json "pki_perf/cert/$(cat "$STATE_DIR/revoke-$n")" | jq -r '.data.revocation_time // 0')" != "0" ]; do
    if [ $(($(now_s) - s)) -gt 900 ]; then
      event revoke_confirm leaf "$n" revoked false secs "$(($(now_s) - s))"
      log "revoke-confirm $n: not revoked on the primary after 15 min"
      exit 1
    fi
    sleep 10
  done
  event revoke_confirm leaf "$n" revoked true secs "$(($(now_s) - s))"
  ;;
opsb-setup)
  for r in consul-sim limited-use; do
    res=$(TOKEN_OVERRIDE=none api pr-sec POST auth/approle/login "$(approle "$r")")
    record opsb-setup pr-sec "login_$r" ok "$res"
  done
  ;;
opsb)
  label=${2:?label}
  w=${3:-fail} # the two logins that need the primary: fail during a PR cut, ok with the link up
  record "$label" pr-sec opsb_existing_entity_unlimited ok "$(TOKEN_OVERRIDE=none api pr-sec POST auth/approle/login "$(approle consul-sim)")"
  record "$label" pr-sec opsb_first_login_new_entity "$w" "$(TOKEN_OVERRIDE=none api pr-sec POST auth/approle/login "$(approle first-login)")"
  record "$label" pr-sec opsb_limited_use_secret_id "$w" "$(TOKEN_OVERRIDE=none api pr-sec POST auth/approle/login "$(approle limited-use)")"
  ;;
tokens)
  label=${2:?label}
  for c in primary pr-sec; do
    record "$label" "$c" renew_load_token ok \
      "$(TOKEN_OVERRIDE=$(cat "$STATE_DIR/load-token-$c") api "$c" POST auth/token/renew-self '{}')"
  done
  record "$label" pr-sec renew_admin_token ok "$(api pr-sec POST auth/token/renew-self '{}')"
  ;;
marker-write)
  val="$(now)"
  v primary kv put -mount=kv_perf marker value="$val" >/dev/null
  event marker_write value "$val"
  ;;
marker-read)
  res=$(api pr-sec GET kv_perf/data/marker)
  event marker_read label "${2:?label}" primary "$(v primary kv get -mount=kv_perf -field=value marker 2>/dev/null || echo "?")" \
    pr_sec "$(jq -r '.data.data.value // "?"' <<<"${res#* }" 2>/dev/null || echo "?")"
  ;;
*)
  sed -n '2,24p' "$0" >&2
  exit 1
  ;;
esac
