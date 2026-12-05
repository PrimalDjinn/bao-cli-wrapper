#!/usr/bin/env bash
# Behavioural tests for bao-setup-vault.sh against a fake bao CLI. No server is needed.
set -u
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0 total=0

new_case() {
  FAKE_BAO_DIR="$(mktemp -d)"
  export FAKE_BAO_DIR
  mkdir -p "$FAKE_BAO_DIR/bin"
  cp "$ROOT/tests/fake-bao" "$FAKE_BAO_DIR/bin/bao"
  : > "$FAKE_BAO_DIR/calls.log"
  out="$FAKE_BAO_DIR/out.txt"
}

# run_script <stdin> <args...>: runs the script with a clean FAKE_* and BAO_* environment.
run_script() {
  local input="$1"; shift
  printf '%b' "$input" | env -i HOME="$FAKE_BAO_DIR" PATH="$FAKE_BAO_DIR/bin:/usr/bin:/bin" \
    FAKE_BAO_DIR="$FAKE_BAO_DIR" BAO_ADDR=https://bao.example "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}" \
    bash "$ROOT/bao-setup-vault.sh" "$@" > "$out" 2>&1
  rc=$?
}

check() { # name, condition result (0 = pass)
  total=$((total + 1))
  if [[ "$2" == 0 ]]; then echo "ok   - $1"; else echo "FAIL - $1"; failures=$((failures + 1)); fi
}
calls() { cat "$FAKE_BAO_DIR/calls.log"; }
has_call() { calls | grep -q -- "$1"; }
count_calls() { calls | grep -c -- "$1" || true; }
output_has() { grep -q -- "$1" "$out"; }

EXTRA_ENV=()

# --- client bounds -------------------------------------------------------------
new_case; run_script "" list
check "defaults bound each request to 40 seconds with no retries" "$(has_call 'TIMEOUT=40 RETRIES=0' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(BAO_CLIENT_TIMEOUT=7 BAO_MAX_RETRIES=1); run_script "" list
check "an explicit timeout and retry count are kept" "$(has_call 'TIMEOUT=7 RETRIES=1' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(VAULT_CLIENT_TIMEOUT=9 VAULT_MAX_RETRIES=3); run_script "" list
check "the VAULT_* spellings are not overridden" "$(has_call 'TIMEOUT= RETRIES=' && echo 0 || echo 1)"
EXTRA_ENV=()

# --- preflight -----------------------------------------------------------------
new_case; EXTRA_ENV=(FAKE_STATUS_RC=2); run_script "" setup
check "a sealed server stops setup before any question" "$([[ $rc -ne 0 ]] && output_has 'sealed' && ! output_has 'App name' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_STATUS_RC=1); run_script "" list
check "an unreachable server stops the command with guidance" "$([[ $rc -ne 0 ]] && output_has 'did not answer' && [[ $(count_calls 'ARGS=policies') -eq 0 ]] && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_STATUS_RC=1 BAO_SETUP_SKIP_PREFLIGHT=1); run_script "" list
check "the preflight can be skipped" "$([[ $rc -eq 0 ]] && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_STATUS_RC=1); run_script "" help
check "help needs no server" "$([[ $rc -eq 0 ]] && output_has 'COMMANDS' && echo 0 || echo 1)"
EXTRA_ENV=()

# --- private policy lets a token inspect and revoke itself ---------------------
for keys in "" "api-key"; do
  new_case; run_script "demo\nstaging\n2\n${keys}\n\n\ny\n" setup
  policy="$FAKE_BAO_DIR/policy-demo-staging-private.hcl"
  check "private policy (keys='${keys}') grants revoke-self and lookup-self" \
    "$([[ $rc -eq 0 && -f $policy ]] && grep -q 'path "auth/token/revoke-self"' "$policy" && grep -q 'path "auth/token/lookup-self"' "$policy" && echo 0 || echo 1)"
done

check_self_capabilities() { # policy file: exactly lookup-self (read) and revoke-self (update)
  local policy="$1"
  grep -A1 'path "auth/token/revoke-self"' "$policy" | grep -q 'capabilities = \["update"\]' &&
    grep -A1 'path "auth/token/lookup-self"' "$policy" | grep -q 'capabilities = \["read"\]' &&
    [[ $(grep -c 'auth/token/' "$policy") -eq 2 ]]
}
for keys in "" "api-key"; do
  new_case; run_script "demo\nstaging\n2\n${keys}\n\n\ny\n" setup
  check "private policy (keys='${keys}') grants revoke-self update, lookup-self read and nothing else under auth/token" \
    "$(check_self_capabilities "$FAKE_BAO_DIR/policy-demo-staging-private.hcl" && echo 0 || echo 1)"
done

new_case; run_script "demo\nstaging\n1\n\n\n\ny\n" setup
check "the public policy never grants token self-service" \
  "$([[ -f $FAKE_BAO_DIR/policy-demo-staging-public.hcl ]] && ! grep -q 'auth/token' "$FAKE_BAO_DIR/policy-demo-staging-public.hcl" && echo 0 || echo 1)"

# --- short AppRole token lifetimes ---------------------------------------------
role_call() { calls | grep 'ARGS=write auth/approle/role/' || true; }
no_role_written() { [[ -z "$(role_call)" ]] && ! has_call 'policy write' && ! has_call 'secrets enable'; }

new_case; run_script "demo\nstaging\n2\n\n\n\ny\n" setup
check "a new role defaults to a 10 minute token with a 1 hour maximum" \
  "$(role_call | grep -q 'token_ttl=10m token_max_ttl=1h ' && ! has_call '8760h' && output_has 'Token TTL' && echo 0 || echo 1)"
check "short token lifetimes keep the SecretID non-expiring with unlimited logins" \
  "$(role_call | grep -q 'secret_id_num_uses=0 secret_id_ttl=0' && echo 0 || echo 1)"

new_case; run_script "demo\nstaging\n2\n\n30m\n2h\ny\n" setup
check "the prompts override both lifetimes" "$(role_call | grep -q 'token_ttl=30m token_max_ttl=2h ' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(BAO_SETUP_TOKEN_TTL=5m BAO_SETUP_TOKEN_MAX_TTL=45m); run_script "demo\nstaging\n2\n\n\n\ny\n" setup
check "the environment changes the defaults offered" "$(role_call | grep -q 'token_ttl=5m token_max_ttl=45m ' && output_has '\[5m\]' && echo 0 || echo 1)"
EXTRA_ENV=()

new_case; run_script "demo\nstaging\n2\n\n720h\n720h\ny\n" setup
check "an app that needs longer tokens can ask for them" "$(role_call | grep -q 'token_ttl=720h token_max_ttl=720h ' && echo 0 || echo 1)"

new_case; run_script "demo\nstaging\n2\n\n0\n0\ny\n" setup
check "0 leaves both lifetimes to the server" "$(role_call | grep -q 'token_renewable=true secret_id_num_uses=0' && ! role_call | grep -q 'token_ttl\|token_max_ttl' && echo 0 || echo 1)"

new_case; run_script "demo\nstaging\n2\n\n90m\n1h30m\ny\n" setup
check "a TTL equal to the maximum is accepted across units" "$([[ $rc -eq 0 ]] && role_call | grep -q 'token_ttl=90m token_max_ttl=1h30m ' && echo 0 || echo 1)"

new_case; run_script "demo\nstaging\n2\n\n91m\n1h30m\ny\n" setup
check "a TTL above the maximum is rejected before anything is written" "$([[ $rc -ne 0 ]] && output_has 'cannot exceed' && no_role_written && echo 0 || echo 1)"

new_case; run_script "demo\nstaging\n2\n\n10m token_policies=root\n1h\ny\n" setup
check "a TTL that tries to add another argument is rejected" "$([[ $rc -ne 0 ]] && output_has 'Invalid token TTL' && no_role_written && ! calls | grep -q 'token_policies=root' && echo 0 || echo 1)"

new_case; run_script "demo\nstaging\n2\n\n10m\nsoon\ny\n" setup
check "an invalid maximum is rejected" "$([[ $rc -ne 0 ]] && output_has 'Invalid token max TTL' && no_role_written && echo 0 || echo 1)"

# --- check-approle -------------------------------------------------------------
creds=(BAO_ROLE_ID=role-id-sentinel BAO_SECRET_ID=secret-id-sentinel BAO_TOKEN=admin-token-sentinel)

new_case; EXTRA_ENV=("${creds[@]}"); run_script "" check-approle --ttl 15m --read demo/staging/private --read demo/staging/other
login="$(cat "$FAKE_BAO_DIR/login.stdin" 2>/dev/null)"
check "login sends the role, secret and requested ttl as JSON on stdin" \
  "$([[ $login == '{"role_id":"role-id-sentinel","secret_id":"secret-id-sentinel","ttl":"15m"}' ]] && echo 0 || echo 1)"
check "the secret ID is never a process argument" "$(calls | grep -q 'secret-id-sentinel' && echo 1 || echo 0)"
check "the login does not send the admin token" "$(has_call 'TOKEN= TIMEOUT=40 RETRIES=0 HOME=[^ ]* ARGS=write -field=token auth/approle/login -' && echo 0 || echo 1)"
check "one login serves every read" "$([[ $(count_calls 'ARGS=write -field=token') -eq 1 && $(count_calls 'TOKEN=login-token-sentinel .*ARGS=kv get') -eq 2 ]] && echo 0 || echo 1)"
check "the token is revoked once with revoke-self after the reads" \
  "$([[ $(count_calls 'TOKEN=login-token-sentinel .*ARGS=token revoke -self') -eq 1 ]] && [[ $(calls | grep -n 'kv get' | tail -1 | cut -d: -f1) -lt $(calls | grep -n 'revoke -self' | cut -d: -f1) ]] && echo 0 || echo 1)"
check "success exits 0 and prints no token or secret" \
  "$([[ $rc -eq 0 ]] && ! output_has 'login-token-sentinel' && ! output_has 'secret-id-sentinel' && ! output_has 'secret-value-sentinel' && output_has 'Token TTL' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" FAKE_WARN_TTL=1); run_script "" check-approle --ttl 1h
check "an ignored ttl is reported" "$([[ $rc -eq 0 ]] && output_has 'ignored the requested TTL' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}"); run_script "" check-approle
check "without --ttl no ttl is requested" "$([[ $(cat "$FAKE_BAO_DIR/login.stdin") == '{"role_id":"role-id-sentinel","secret_id":"secret-id-sentinel"}' ]] && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" BAO_LOGIN_TTL=30m); run_script "" check-approle
check "BAO_LOGIN_TTL supplies the default ttl" "$(grep -q '"ttl":"30m"' "$FAKE_BAO_DIR/login.stdin" && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" FAKE_READ_FAIL=1); run_script "" check-approle --read demo/staging/private
check "a failed read fails the check but the token is still revoked" \
  "$([[ $rc -ne 0 ]] && output_has 'Cannot read' && has_call 'ARGS=token revoke -self' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" FAKE_REVOKE_FAIL=1); run_script "" check-approle
check "a failed revoke is reported and fails the check" "$([[ $rc -ne 0 ]] && output_has 'Could not revoke' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" FAKE_LOOKUP_FAIL=1); run_script "" check-approle
check "a role that cannot look itself up still works and says why" "$([[ $rc -eq 0 ]] && output_has 'lookup-self' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" FAKE_LOGIN_FAIL=1); run_script "" check-approle
check "a failed login fails without revoking anything" "$([[ $rc -ne 0 ]] && output_has 'AppRole login failed' && ! has_call 'revoke' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}"); run_script "" check-approle --ttl 'soon'
check "an invalid ttl is rejected before any login" "$([[ $rc -ne 0 ]] && output_has 'Invalid TTL' && ! has_call 'approle/login' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(BAO_ROLE_ID=role BAO_SECRET_ID='bad"id'); run_script "" check-approle
check "credentials that could break the JSON are rejected before any login" "$([[ $rc -ne 0 ]] && output_has 'may only contain' && ! has_call 'approle/login' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "typed-role\ntyped-secret\n" check-approle
check "missing credentials are prompted for" "$([[ $rc -eq 0 ]] && grep -q '"role_id":"typed-role","secret_id":"typed-secret"' "$FAKE_BAO_DIR/login.stdin" && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}"); run_script "" check-approle --bogus
check "unknown options are rejected" "$([[ $rc -ne 0 ]] && output_has 'Unknown option' && ! has_call 'approle/login' && echo 0 || echo 1)"

# --- the login uses no ambient credential -------------------------------------
new_case; printf 'stored-login-token-sentinel' > "$FAKE_BAO_DIR/.vault-token"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel BAO_SECRET_ID=secret-id-sentinel); run_script "" check-approle --read demo/staging/private
login_line="$(calls | grep 'ARGS=write -field=token auth/approle/login' || true)"
check "a token stored by bao login is not sent with the login" \
  "$([[ $rc -eq 0 && -n $login_line && $login_line == *' TOKEN= TIMEOUT'* ]] && echo 0 || echo 1)"
check "the login runs in a throwaway HOME that is removed afterwards" \
  "$(login_home="$(sed -n 's/.* HOME=\([^ ]*\) ARGS=write -field=token.*/\1/p' <<< "$login_line")"; [[ -n $login_home && $login_home != "$FAKE_BAO_DIR" && ! -e $login_home ]] && echo 0 || echo 1)"
EXTRA_ENV=()

# --- the secret ID from a file --------------------------------------------------
new_case; printf 'file-secret-id-sentinel\n' > "$FAKE_BAO_DIR/secret"; chmod 600 "$FAKE_BAO_DIR/secret"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel); run_script "" check-approle --secret-id-file "$FAKE_BAO_DIR/secret"
check "a secret ID can come from a private file and never from an argument" \
  "$([[ $rc -eq 0 ]] && grep -q '"secret_id":"file-secret-id-sentinel"' "$FAKE_BAO_DIR/login.stdin" && ! calls | grep -q 'file-secret-id-sentinel' && echo 0 || echo 1)"

new_case; printf 'file-secret-id-sentinel\n' > "$FAKE_BAO_DIR/secret"; chmod 600 "$FAKE_BAO_DIR/secret"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel BAO_SECRET_ID_FILE="$FAKE_BAO_DIR/secret"); run_script "" check-approle
check "BAO_SECRET_ID_FILE works like the flag" "$([[ $rc -eq 0 ]] && grep -q 'file-secret-id-sentinel' "$FAKE_BAO_DIR/login.stdin" && echo 0 || echo 1)"

new_case; printf 'file-secret-id-sentinel\n' > "$FAKE_BAO_DIR/secret"; chmod 640 "$FAKE_BAO_DIR/secret"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel); run_script "" check-approle --secret-id-file "$FAKE_BAO_DIR/secret"
check "a secret ID file readable by the group is refused before any login" \
  "$([[ $rc -ne 0 ]] && output_has 'chmod 600' && ! has_call 'approle/login' && echo 0 || echo 1)"

new_case; printf 'file-secret-id-sentinel\n' > "$FAKE_BAO_DIR/secret"; chmod 600 "$FAKE_BAO_DIR/secret"; ln -s "$FAKE_BAO_DIR/secret" "$FAKE_BAO_DIR/link"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel); run_script "" check-approle --secret-id-file "$FAKE_BAO_DIR/link"
check "a symlinked secret ID file is refused" "$([[ $rc -ne 0 ]] && output_has 'regular file' && ! has_call 'approle/login' && echo 0 || echo 1)"

new_case; : > "$FAKE_BAO_DIR/empty"; chmod 600 "$FAKE_BAO_DIR/empty"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel); run_script "" check-approle --secret-id-file "$FAKE_BAO_DIR/empty"
check "an empty secret ID file is refused" "$([[ $rc -ne 0 ]] && output_has 'empty' && ! has_call 'approle/login' && echo 0 || echo 1)"

new_case; printf 'file-secret-id-sentinel\n' > "$FAKE_BAO_DIR/secret"; chmod 600 "$FAKE_BAO_DIR/secret"
EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel BAO_SECRET_ID=env-secret-id-sentinel); run_script "" check-approle --secret-id-file "$FAKE_BAO_DIR/secret"
check "a file and BAO_SECRET_ID together are refused" "$([[ $rc -ne 0 ]] && output_has 'not both' && ! has_call 'approle/login' && echo 0 || echo 1)"
EXTRA_ENV=()

# --- a failed or interrupted revoke is retried -----------------------------------
new_case; EXTRA_ENV=("${creds[@]}" FAKE_REVOKE_FAIL_ONCE=1); run_script "" check-approle
check "a revoke that fails is retried on exit and the failure is still reported" \
  "$([[ $rc -ne 0 && $(count_calls 'TOKEN=login-token-sentinel .*ARGS=token revoke -self') -eq 2 ]] && output_has 'Could not revoke' && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}" FAKE_REVOKE_FAIL=1); run_script "" check-approle
check "a revoke that keeps failing is tried twice, not forever" \
  "$([[ $rc -ne 0 && $(count_calls 'TOKEN=login-token-sentinel .*ARGS=token revoke -self') -eq 2 ]] && echo 0 || echo 1)"

new_case; EXTRA_ENV=("${creds[@]}"); run_script "" check-approle
check "a revoke that succeeds is not repeated on exit" \
  "$([[ $rc -eq 0 && $(count_calls 'ARGS=token revoke -self') -eq 1 ]] && echo 0 || echo 1)"

# --- no CLI config reaches the login -----------------------------------------------
new_case; EXTRA_ENV=("${creds[@]}" BAO_CONFIG_PATH=/etc/bao/admin.hcl VAULT_CONFIG_PATH=/etc/vault/admin.hcl)
run_script "" check-approle --read demo/staging/private
login_line="$(calls | grep 'ARGS=write -field=token auth/approle/login' || true)"
check "BAO_CONFIG_PATH and VAULT_CONFIG_PATH are not passed to the login" \
  "$([[ $rc -eq 0 && -n $login_line && $login_line == 'CONFIG= TOKEN='* ]] && echo 0 || echo 1)"
check "the test environment really carries the config paths to the other calls" \
  "$(calls | grep 'ARGS=status' | grep -q 'CONFIG=/etc/bao/admin.hcl/etc/vault/admin.hcl' && echo 0 || echo 1)"
EXTRA_ENV=()

# --- interrupts and termination --------------------------------------------------------
# The shell is started in its own session with default signal handling (a background job
# of this script would inherit "ignore SIGINT"). "group" signals the whole process group, as
# a terminal does for Ctrl-C; "shell" signals only the script while its call is still running.
# The blocker holds either the read or the first revoke open.
signal_check() { # signal, target (group|shell), expected exit status, blocker (read|revoke), revokes
  new_case
  local blocker="FAKE_BLOCK_READ=1" extra=(--read demo/staging/private)
  if [[ "$4" == revoke ]]; then blocker="FAKE_BLOCK_REVOKE_ONCE=1"; extra=(); fi
  EXTRA_ENV=(BAO_ROLE_ID=role-id-sentinel BAO_SECRET_ID=secret-id-sentinel "$blocker")
  env -i HOME="$FAKE_BAO_DIR" PATH="$FAKE_BAO_DIR/bin:/usr/bin:/bin" FAKE_BAO_DIR="$FAKE_BAO_DIR" \
    BAO_ADDR=https://bao.example "${EXTRA_ENV[@]}" \
    perl -MPOSIX -e 'POSIX::setsid(); $SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT"; exec @ARGV or die' -- \
    bash "$ROOT/bao-setup-vault.sh" check-approle "${extra[@]+"${extra[@]}"}" > "$out" 2>&1 &
  local pid=$! group="" waited=0
  while [[ ! -s "$FAKE_BAO_DIR/blocked" && $waited -lt 100 ]]; do sleep 0.1; waited=$((waited + 1)); done
  group="$(cat "$FAKE_BAO_DIR/blocked" 2>/dev/null)"
  if [[ -n "$group" ]]; then
    if [[ "$2" == group ]]; then kill "-$1" -- "-$group"; else kill "-$1" "$pid"; fi
  fi
  wait "$pid"; rc=$?
  [[ -z "$group" ]] || kill -KILL -- "-$group" 2> /dev/null || true
  check "SIG$1 to the $2 during a $4 still revokes the token ($5 revoke calls) and exits $3" \
    "$([[ -n $group && $rc -eq $3 && $(count_calls 'TOKEN=login-token-sentinel .*ARGS=token revoke -self') -eq $5 ]] && echo 0 || echo 1)"
  EXTRA_ENV=()
}
if command -v perl > /dev/null; then
  signal_check INT group 130 read 1
  signal_check TERM group 143 read 1
  signal_check TERM shell 143 read 1
  # The interrupted revoke never finished, so the exit trap revokes again.
  signal_check TERM group 143 revoke 2
  signal_check TERM shell 143 revoke 2
else
  echo "skip - signal tests need perl"
fi

# --- AppRole credentials are verified on the target server before printing -----
new_case; EXTRA_ENV=(FAKE_LOGIN_FAIL=1); run_script "demo\nstaging\n2\n\n\n\ny\n" setup
check "setup stops without printing credentials the server rejects" \
  "$([[ $rc -ne 0 ]] && output_has 'rejected the new AppRole credentials' && ! output_has 'secret-id-value' && echo 0 || echo 1)"
EXTRA_ENV=()

new_case; run_script "demo\nstaging\n2\n\n\n\ny\n" setup
check "setup test-logs-in without an admin token or the secret in arguments, then revokes" \
  "$([[ $rc -eq 0 ]] && has_call 'TOKEN= .*ARGS=write -field=token auth/approle/login -' && has_call 'TOKEN=login-token-sentinel .*ARGS=token revoke -self' && ! calls | grep -q 'ARGS=.*secret-id-value' && echo 0 || echo 1)"
check "setup never prints the test login token" "$(! output_has 'login-token-sentinel' && echo 0 || echo 1)"

new_case
sed -i 's/^  "write -f") echo secret-id-value ;;$/  "write -f") exit 2 ;;/' "$FAKE_BAO_DIR/bin/bao"
run_script "demo\nstaging\n2\n\n\n\ny\n" setup
check "a failed secret ID is reported, not printed blank" \
  "$([[ $rc -ne 0 ]] && output_has 'Could not create a secret ID' && ! output_has 'BAO_SECRET_ID' && echo 0 || echo 1)"

# --- a locked-out AppRole is unlocked before the verification login ---------------
setup_input="demo\nstaging\n2\n\n\n\ny\n"
login_index() { calls | grep -n 'ARGS=write -field=token auth/approle/login' | head -1 | cut -d: -f1; }
call_index() { calls | grep -n -- "$1" | head -1 | cut -d: -f1; }

new_case; EXTRA_ENV=(); run_script "$setup_input" setup
check "an unlocked role is not touched: nothing locked, no mount lookup, no unlock" \
  "$([[ $rc -eq 0 ]] && has_call 'ARGS=read -format=json sys/locked-users' && [[ $(count_calls 'ARGS=auth list') -eq 1 ]] && ! has_call 'unlock' && ! output_has 'locked out' && output_has 'BAO_SECRET_ID' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED=1); run_script "$setup_input" setup
check "a locked role is unlocked at the approle accessor before the login, then setup succeeds" \
  "$([[ $rc -eq 0 ]] && has_call 'ARGS=write -f sys/locked-users/auth_approle_fake01/unlock/role-id-value' && [[ $(call_index 'ARGS=write -f sys/locked-users') -lt $(login_index) ]] && echo 0 || echo 1)"
check "the unlock says what happened and tells the operator to update the app" \
  "$(output_has "Role 'demo-staging-backend' was locked out by repeated failed logins (likely an app using an old secret); unlocked." && output_has 'Update the app with the new secret promptly' && output_has 'secret-id-value' && echo 0 || echo 1)"
check "the role ID never appears in the lockout messages" \
  "$(! grep -i 'locked' "$out" | grep -q 'role-id-value' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED_OTHER=1); run_script "$setup_input" setup
check "a user locked on another mount is ignored" \
  "$([[ $rc -eq 0 ]] && ! has_call 'unlock' && ! output_has 'locked out' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED=1 FAKE_UNLOCK_FAIL=1); run_script "$setup_input" setup
check "a role that cannot be unlocked stops setup before printing any credentials" \
  "$([[ $rc -ne 0 ]] && output_has 'locked out and could not be unlocked' && output_has 'unlock-role --role demo-staging-backend' && ! output_has 'secret-id-value' && ! output_has 'BAO_SECRET_ID' && ! has_call 'approle/login' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED=1 FAKE_ACCESSOR_FAIL=1); run_script "$setup_input" setup
check "a locked role whose mount accessor cannot be read warns and lets the login decide" \
  "$([[ $rc -ne 0 ]] && output_has 'Could not check' && output_has 'may be locked out again' && ! output_has 'secret-id-value' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKOUT_READ_FAIL=1); run_script "$setup_input" setup
check "an unreadable lockout state warns and continues to the verification login" \
  "$([[ $rc -eq 0 ]] && output_has "Could not check 'demo-staging-backend' for a lockout" && has_call 'approle/login' && output_has 'secret-id-value' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOGIN_403=1); run_script "$setup_input" setup
check "a 403 on the verification login explains that an app may have re-locked the role" \
  "$([[ $rc -ne 0 ]] && output_has 'rejected the new AppRole credentials' && output_has 'may be locked out again by an app still retrying with an old secret' && output_has 'unlock-role --role demo-staging-backend' && ! output_has 'secret-id-value' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOGIN_FAIL=1); run_script "$setup_input" setup
check "a plain wrong-secret rejection does not claim a lockout" "$([[ $rc -ne 0 ]] && ! output_has 'locked out again' && echo 0 || echo 1)"

# --- locked-users ----------------------------------------------------------------
new_case; EXTRA_ENV=(); run_script "" locked-users
check "locked-users reports when nobody is locked" "$([[ $rc -eq 0 ]] && output_has 'No locked users' && ! has_call 'auth list' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED=1 FAKE_LOCKED_OTHER=1); run_script "" locked-users
check "locked-users lists locked AppRoles by name and counts other mounts" \
  "$([[ $rc -eq 0 ]] && output_has 'role.*demo-staging-backend' && output_has '(unknown or deleted role)' && output_has 'AppRole mount .*: 2 locked' && output_has '(not AppRole): 1 locked' && ! output_has 'other-role' && ! output_has 'role-id-value' && ! output_has 'deleted-role-id' && ! output_has 'someone' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKOUT_READ_FAIL=1); run_script "" locked-users
check "locked-users fails clearly when the state cannot be read" "$([[ $rc -ne 0 ]] && output_has 'Could not read sys/locked-users' && echo 0 || echo 1)"

# --- unlock-role -----------------------------------------------------------------
new_case; EXTRA_ENV=(FAKE_LOCKED=1); run_script "" unlock-role demo staging
check "unlock-role <app> <env> unlocks <app>-<env>-backend" \
  "$([[ $rc -eq 0 ]] && has_call 'ARGS=read -field=role_id auth/approle/role/demo-staging-backend/role-id' && has_call 'ARGS=write -f sys/locked-users/auth_approle_fake01/unlock/role-id-value' && output_has 'was locked' && output_has 'Update the app with the new secret promptly' && ! output_has 'role-id-value' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED=1); run_script "" unlock-role --role demo-staging-backend
check "unlock-role --role unlocks that exact role" \
  "$([[ $rc -eq 0 ]] && has_call 'auth/approle/role/demo-staging-backend/role-id' && has_call 'unlock/role-id-value' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" unlock-role demo staging
check "unlock-role on an unlocked role says so and unlocks nothing" "$([[ $rc -eq 0 ]] && output_has 'is not locked' && ! has_call 'unlock/' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKED=1 FAKE_UNLOCK_FAIL=1); run_script "" unlock-role demo staging
check "unlock-role fails when the server refuses to unlock" "$([[ $rc -ne 0 ]] && output_has 'refused to unlock' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" unlock-role --role missing-role
check "unlock-role fails when the role does not exist" "$([[ $rc -ne 0 ]] && output_has 'Could not read the role ID' && ! has_call 'sys/locked-users' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LOCKOUT_READ_FAIL=1); run_script "" unlock-role demo staging
check "unlock-role fails when the lockout state cannot be read" "$([[ $rc -ne 0 ]] && output_has 'Could not check for a lockout' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" unlock-role demo
check "unlock-role needs both an app and an environment" "$([[ $rc -ne 0 ]] && output_has 'Usage: unlock-role' && ! has_call 'ARGS=read' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" unlock-role --role '../sys'
check "unlock-role rejects a role name that could change the API path" "$([[ $rc -ne 0 ]] && output_has 'Role names may only contain' && ! has_call 'ARGS=read -field' && echo 0 || echo 1)"
EXTRA_ENV=()

# --- rotate-secret-id / prune-secret-ids -----------------------------------------
old_secret() { echo accessor-old > "$FAKE_BAO_DIR/accessors"; }
accessors() { paste -sd' ' "$FAKE_BAO_DIR/accessors" 2>/dev/null; }
login_payload_has() { grep -q -- "$1" "$FAKE_BAO_DIR/login.stdin" 2>/dev/null; }

new_case; old_secret; EXTRA_ENV=(); run_script "" rotate-secret-id demo staging
check "rotate-secret-id <app> <env> issues, verifies and prints both values once, keeping the old SecretID" \
  "$([[ $rc -eq 0 ]] && has_call 'ARGS=write -format=json -f auth/approle/role/demo-staging-backend/secret-id' \
    && login_payload_has '"secret_id":"new-secret-id-sentinel"' && has_call 'TOKEN=login-token-sentinel .*ARGS=token revoke -self' \
    && output_has 'export BAO_ROLE_ID=role-id-value' && output_has 'export BAO_SECRET_ID=new-secret-id-sentinel' \
    && [[ $(grep -c new-secret-id-sentinel "$out") -eq 1 ]] && [[ "$(accessors)" == "accessor-old accessor-new-2" ]] \
    && output_has 'not a credential, never bind it' && output_has '1 SecretID(s) still valid' \
    && output_has 'prune-secret-ids demo staging --keep accessor-new-2' && echo 0 || echo 1)"
check "the new SecretID never appears in a command line" "$(! calls | grep -q 'new-secret-id-sentinel' && echo 0 || echo 1)"
check "a zero SecretID TTL is reported as never expiring" \
  "$(output_has 'Expires  : never' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" rotate-secret-id --role other-role
check "rotate-secret-id --role works for a role with no SecretIDs yet" \
  "$([[ $rc -eq 0 ]] && output_has '0 SecretID(s) still valid' && output_has 'export BAO_ROLE_ID=other-role-id' \
    && output_has 'prune-secret-ids --role other-role --keep accessor-new-1' && echo 0 || echo 1)"

new_case; old_secret; outdir="$(mktemp -d)/rotation"; EXTRA_ENV=(); run_script "" rotate-secret-id demo staging --credentials-dir "$outdir"
file="$outdir/demo-staging-backend.json"
check "--credentials-dir writes role_id, secret_id and accessor to a private file and prints no secret" \
  "$([[ $rc -eq 0 && -f $file ]] && [[ $(stat -c %a "$file") == 600 && $(stat -c %a "$outdir") == 700 ]] \
    && grep -q '"role_id":"role-id-value","secret_id":"new-secret-id-sentinel","accessor":"accessor-new-2"' "$file" \
    && ! output_has 'new-secret-id-sentinel' && ! output_has 'export BAO_SECRET_ID' && output_has 'Bind role_id and secret_id' && echo 0 || echo 1)"
: > "$FAKE_BAO_DIR/calls.log"; run_script "" rotate-secret-id demo staging --credentials-dir "$outdir"
check "an existing credential file is never replaced and nothing is issued" \
  "$([[ $rc -ne 0 ]] && output_has 'already exists' && ! has_call 'secret-id' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" rotate-secret-id demo staging --credentials-dir "$ROOT/rotation-output"
check "--credentials-dir refuses a directory inside a Git work tree" \
  "$([[ $rc -ne 0 ]] && output_has 'outside Git' && [[ ! -e $ROOT/rotation-output ]] && ! has_call 'ARGS=write' && echo 0 || echo 1)"

new_case; open="$(mktemp -d)"; chmod 755 "$open"; EXTRA_ENV=(); run_script "" rotate-secret-id demo staging --credentials-dir "$open"
check "--credentials-dir refuses a directory others can read" "$([[ $rc -ne 0 ]] && output_has 'chmod 700' && ! has_call 'ARGS=write' && echo 0 || echo 1)"

new_case; old_secret; EXTRA_ENV=(FAKE_LOGIN_FAIL=1); run_script "" rotate-secret-id demo staging
check "a new SecretID that fails its login is destroyed and never shown" \
  "$([[ $rc -ne 0 ]] && output_has 'rejected at login; it was destroyed' && ! output_has 'new-secret-id-sentinel' \
    && [[ "$(accessors)" == "accessor-old" ]] && echo 0 || echo 1)"

new_case; old_secret; EXTRA_ENV=(FAKE_LOCKED=1); run_script "" rotate-secret-id demo staging
check "rotate-secret-id unlocks a locked role before verifying" \
  "$([[ $rc -eq 0 ]] && [[ $(call_index 'ARGS=write -f sys/locked-users') -lt $(login_index) ]] && output_has 'Update the app with the new secret promptly' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(); run_script "" rotate-secret-id demo missing-role
check "rotate-secret-id of a missing role issues nothing" \
  "$([[ $rc -ne 0 ]] && output_has "Could not read the role ID of 'demo-missing-role-backend'" && ! has_call 'ARGS=write' && echo 0 || echo 1)"

new_case; EXTRA_ENV=(FAKE_LIST_FAIL=1); run_script "" rotate-secret-id demo staging
check "rotate-secret-id stops when the SecretIDs cannot be listed" "$([[ $rc -ne 0 ]] && output_has 'Could not list' && ! has_call 'ARGS=write' && echo 0 || echo 1)"

for args in "demo ../sys" "demo" "--role a/b" "--role x demo staging" "" "demo staging --keep x"; do
  new_case; EXTRA_ENV=(); read -r -a argv <<< "$args"
  run_script "" rotate-secret-id "${argv[@]+"${argv[@]}"}"
  check "rotate-secret-id rejects '${args}' before calling the server" "$([[ $rc -ne 0 ]] && ! has_call 'ARGS=read -field' && ! has_call 'ARGS=write' && echo 0 || echo 1)"
done

new_case; old_secret; EXTRA_ENV=(); run_script "" rotate-secret-id demo staging; run_script "y\n" prune-secret-ids demo staging --keep accessor-new-2
check "prune-secret-ids destroys every other SecretID after confirmation" \
  "$([[ $rc -eq 0 ]] && output_has 'destroy 1' && output_has 'Destroyed accessor-old' && [[ "$(accessors)" == "accessor-new-2" ]] && echo 0 || echo 1)"
run_script "" prune-secret-ids demo staging --keep accessor-new-2
check "prune-secret-ids with only the kept SecretID does nothing" "$([[ $rc -eq 0 ]] && output_has 'nothing to destroy' && echo 0 || echo 1)"

new_case; old_secret; EXTRA_ENV=(); run_script "" rotate-secret-id demo staging; run_script "n\n" prune-secret-ids demo staging --keep accessor-new-2
check "prune-secret-ids aborts without confirmation" "$(output_has 'nothing was destroyed' && [[ "$(accessors)" == "accessor-old accessor-new-2" ]] && echo 0 || echo 1)"
run_script "" prune-secret-ids --role demo-staging-backend --keep accessor-new-2 --yes
check "prune-secret-ids --role --yes destroys without asking" "$([[ $rc -eq 0 ]] && [[ "$(accessors)" == "accessor-new-2" ]] && echo 0 || echo 1)"

new_case; old_secret; EXTRA_ENV=(); run_script "" prune-secret-ids demo staging --keep accessor-typo --yes
check "prune-secret-ids refuses an accessor the role does not have" \
  "$([[ $rc -ne 0 ]] && output_has 'nothing was destroyed' && ! has_call 'destroy' && [[ "$(accessors)" == "accessor-old" ]] && echo 0 || echo 1)"

new_case; old_secret; echo accessor-new >> "$FAKE_BAO_DIR/accessors"; EXTRA_ENV=(FAKE_DESTROY_FAIL=1); run_script "" prune-secret-ids demo staging --keep accessor-new --yes
check "prune-secret-ids reports failed destroys" "$([[ $rc -ne 0 ]] && output_has 'could not be destroyed; rerun to retry' && echo 0 || echo 1)"

for args in "demo staging" "demo staging --keep" "demo staging --keep a/b" "--role x demo staging --keep a"; do
  new_case; EXTRA_ENV=(); read -r -a argv <<< "$args"
  run_script "" prune-secret-ids "${argv[@]}"
  check "prune-secret-ids rejects '${args}' before calling the server" "$([[ $rc -ne 0 ]] && ! has_call 'ARGS=read -field' && ! has_call 'ARGS=list' && echo 0 || echo 1)"
done
EXTRA_ENV=()

new_case; run_script "" help
check "help documents SecretID rotation" "$(output_has 'rotate-secret-id' && output_has 'prune-secret-ids' && output_has '\-\-keep' && echo 0 || echo 1)"

# --- no silent localhost fallback ----------------------------------------------
new_case; copy="$FAKE_BAO_DIR/copy"; mkdir -p "$copy"; cp "$ROOT/bao-setup-vault.sh" "$copy/"
env -i HOME="$FAKE_BAO_DIR" PATH="$FAKE_BAO_DIR/bin:/usr/bin:/bin" FAKE_BAO_DIR="$FAKE_BAO_DIR" \
  bash "$copy/bao-setup-vault.sh" list > "$out" 2>&1; rc=$?
check "without BAO_ADDR or a .env the command stops before calling bao" \
  "$([[ $rc -ne 0 ]] && output_has 'BAO_ADDR is not set' && [[ $(count_calls 'ARGS=') -eq 0 ]] && echo 0 || echo 1)"
echo 'export BAO_ADDR=https://bao.example' > "$copy/.env"
env -i HOME="$FAKE_BAO_DIR" PATH="$FAKE_BAO_DIR/bin:/usr/bin:/bin" FAKE_BAO_DIR="$FAKE_BAO_DIR" \
  bash "$copy/bao-setup-vault.sh" list > "$out" 2>&1; rc=$?
check "the .env next to the script supplies BAO_ADDR" "$([[ $rc -eq 0 ]] && output_has 'Loaded' && echo 0 || echo 1)"
env -i HOME="$FAKE_BAO_DIR" PATH="$FAKE_BAO_DIR/bin:/usr/bin:/bin" FAKE_BAO_DIR="$FAKE_BAO_DIR" \
  bash "$copy/bao-setup-vault.sh" help > "$out" 2>&1; rc=$?
check "help still needs no address" "$([[ $rc -eq 0 ]] && output_has 'COMMANDS' && echo 0 || echo 1)"

echo
echo "$((total - failures))/$total passed"
exit $((failures > 0))
