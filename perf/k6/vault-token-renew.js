// T17 (repl-1): token renewals at a low steady rate. setup() logs in POOL
// times with the consul-sim AppRole role (renewable tokens, 1 h TTL), then
// each iteration renews one of them in turn. Tokens and leases are local to
// each PR cluster, so on the PR secondary this should keep working during a
// PR link cut (Table 6).
//
// The role's token_max_ttl is 24 h: near it a renewal is capped (the lease
// comes back shorter than the increment) and the token then expires. So a
// token is replaced with a fresh login when that happens, as Consul would,
// and the load keeps renewing however long it runs. Replacements are kept per
// VU; the login is tagged relogin, apart from token_renew.
//
// Each VU also tracks when its copy of each token expires (issue #29). k6
// sometimes brings in another VU for a while; one that sat idle for over an
// hour held tokens whose 1 h TTL had lapsed, because no one renewed its copy,
// and its first renewal of each was a 403. Now a VU logs in again before
// renewing a token it knows has expired (or will within EXPIRY_MARGIN), so
// that expected re-login isn't counted as a token_renew failure. A VU can't
// see another VU's renewals, so it may log in again for a token that was
// still valid: harmless, and counted as relogin.
import http from 'k6/http';
import { check, fail } from 'k6';
import exec from 'k6/execution';
import { arrivalScenarios, commonOptions, env, logFailure, summary, targetThresholds } from './lib/common.js';

const VAULT_ADDR = env('VAULT_ADDR', 'https://primary.vault.repl.internal:8200');
const POOL = Number(env('POOL', 50));
const MARGIN_MS = 1000 * Number(env('EXPIRY_MARGIN_S', 120));

export const options = {
  ...commonOptions,
  scenarios: arrivalScenarios(),
  thresholds: targetThresholds('token_renew', 1000),
  setupTimeout: '5m',
};

export function setup() {
  const tokens = [];
  const expires = [];
  for (let i = 0; i < POOL; i++) {
    const res = http.post(
      `${VAULT_ADDR}/v1/auth/${env('APPROLE_MOUNT', 'approle')}/login`,
      JSON.stringify({ role_id: env('ROLE_ID', ''), secret_id: env('SECRET_ID', '') }),
      { headers: { 'Content-Type': 'application/json' }, tags: { name: 'setup_login' } },
    );
    if (res.status !== 200) fail(`setup login failed: ${res.status} ${res.body}`);
    tokens.push(res.json('auth.client_token'));
    expires.push(Date.now() + 1000 * Number(res.json('auth.lease_duration')));
  }
  return { tokens, expires };
}

const fresh = {}; // per VU: pool index -> token from a re-login
const expiry = {}; // per VU: pool index -> when this VU's token expires (ms), as far as it knows

function relogin(i, why) {
  const res = http.post(
    `${VAULT_ADDR}/v1/auth/${env('APPROLE_MOUNT', 'approle')}/login`,
    JSON.stringify({ role_id: env('ROLE_ID', ''), secret_id: env('SECRET_ID', '') }),
    { headers: { 'Content-Type': 'application/json' }, tags: { name: 'relogin', why }, timeout: env('REQ_TIMEOUT', '10s') },
  );
  logFailure(res, 'relogin');
  if (res.status !== 200) return false;
  fresh[i] = res.json('auth.client_token');
  expiry[i] = Date.now() + 1000 * Number(res.json('auth.lease_duration'));
  return true;
}

export default function (data) {
  const i = exec.scenario.iterationInTest % data.tokens.length;
  if (expiry[i] === undefined) expiry[i] = data.expires[i];
  // Expired as far as this VU knows (it was idle): log in first. If that
  // fails, renew the old token anyway, so the result is recorded.
  if (Date.now() > expiry[i] - MARGIN_MS) relogin(i, 'expired');
  const token = fresh[i] || data.tokens[i];
  const res = http.post(`${VAULT_ADDR}/v1/auth/token/renew-self`, JSON.stringify({ increment: '1h' }), {
    headers: { 'X-Vault-Token': token, 'Content-Type': 'application/json' },
    tags: { name: 'token_renew' },
    timeout: env('REQ_TIMEOUT', '10s'),
  });
  logFailure(res, 'token_renew');
  check(res, { 'status 200': (r) => r.status === 200 });
  if (res.status === 200) expiry[i] = Date.now() + 1000 * Number(res.json('auth.lease_duration'));
  // Capped at the max TTL (under 30 min left), or already expired (403).
  if (res.status === 200 && Number(res.json('auth.lease_duration')) < 1800) relogin(i, 'max_ttl');
  else if (res.status === 403) relogin(i, '403');
}

export function handleSummary(data) {
  return summary(data);
}
