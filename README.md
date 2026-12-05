# bao-cli-wrapper

`bao-setup-vault.sh` is an interactive Bash wrapper around the [OpenBao](https://openbao.org)
`bao` CLI. It sets up one KV v2 mount per application with a public and a private area,
the policies for each, a named public token, and an AppRole for the private area. It is
meant for the OpenBao served by [cloudflare-openbao](https://github.com/PrimalDjinn/cloudflare-openbao),
but works against any OpenBao or Vault-compatible server.

It needs Bash and the `bao` CLI on `PATH`.

## Commands

| Command | Purpose |
| --- | --- |
| `setup` (alias `add-app`) | Interactive: mount, policies, public token and AppRole for an app. New AppRole credentials are printed only after a test login on the server succeeds. |
| `list` | List the policies on the server. |
| `renew-public-token [app env]` | Revoke and recreate an app's public token. |
| `revoke` | Revoke a token by ID or accessor. |
| `check-approle [--ttl 15m] [--read PATH]... [--secret-id-file FILE]` | Log in with an AppRole, read, then revoke the token. |
| `unlock-role <app> <env>` or `unlock-role --role NAME` | Unlock an AppRole locked out by repeated failed logins. |
| `locked-users` | List the AppRoles that are locked out, by name. |
| `rotate-secret-id <app> <env>` or `--role NAME` `[--credentials-dir DIR]` | Issue and verify a new SecretID for an existing AppRole; old ones keep working. |
| `prune-secret-ids <app> <env>` or `--role NAME` `--keep ACCESSOR [--yes]` | Destroy all of a role's SecretIDs except one. |
| `help` | Show usage. |

```sh
cp .env.example .env     # BAO_ADDR and an admin BAO_TOKEN
source .env
./bao-setup-vault.sh setup
```

## Environment

| Variable | Used by | Purpose |
| --- | --- | --- |
| `BAO_ADDR` | all | Server address. If neither it nor `VAULT_ADDR` is exported, the `.env` next to the script is loaded; with no address at all the command stops (there is no localhost fallback). |
| `BAO_TOKEN` | all but `check-approle` | Admin token for management commands. |
| `BAO_CLIENT_TIMEOUT` | all | Seconds to wait for each request. Defaults to 40. |
| `BAO_MAX_RETRIES` | all | Retries of 5xx responses. Defaults to 0. |
| `BAO_SETUP_SKIP_PREFLIGHT` | all | Set to `1` to skip the status check below. |
| `BAO_SETUP_TOKEN_TTL`, `BAO_SETUP_TOKEN_MAX_TTL` | `setup` | Default AppRole token TTL and max TTL offered at the prompts. Default `10m` and `1h`. |
| `BAO_ROLE_ID`, `BAO_SECRET_ID` | `check-approle` | AppRole credentials. Prompted for when unset; prefer the prompt or a file for the secret ID. |
| `BAO_SECRET_ID_FILE` | `check-approle` | Private file holding the secret ID. Same as `--secret-id-file`. |
| `BAO_LOGIN_TTL` | `check-approle` | Token TTL to request. Same as `--ttl`. |

## Timeouts and a server that does not answer

The `bao` client waits 60 seconds per attempt and retries 5xx responses twice, so a hung
server can hold a command for minutes, and a retried write whose first attempt had already
succeeded reports a misleading error. The script therefore defaults to a 40-second request
timeout and no retries. The wrapper in front of OpenBao answers `504` after 30 seconds, so a
longer timeout adds nothing. A variable you set yourself, including the `VAULT_*` spelling, is
never overridden.

Commands that talk to the server first run `bao status`. A sealed server, or one that does
not answer, stops the command before the first question instead of after the last one. A
`504` or timeout on a write does not prove the write failed: check the result (`list`, or a
token lookup) before repeating `renew-public-token` or creating credentials again.

If the server itself is wedged, see the recovery runbook in
[cloudflare-openbao](https://github.com/PrimalDjinn/cloudflare-openbao/blob/main/docs/operations/container-recovery.md).

## Tokens and TTLs

Every AppRole login creates a token that OpenBao stores and tracks until it expires. An
application that logs in per request, or per isolate, with a long `token_ttl` fills the server
with tokens: on one deployment about 28,000 logins a day, each with a one-year TTL, coincided
with steady daily memory growth in the server. So `setup` keeps token lifetimes short by
default: `token_ttl=10m` and `token_max_ttl=1h` (renewals included). Prefer:

- the short default, or a short TTL requested per login;
- one login reused for the lifetime of the token, not one per request;
- `auth/token/revoke-self` after a one-shot read, so the token does not outlive its use.

### SecretID lifetime is separate

`secret_id_ttl` controls the login credential, not the token issued after login.
This wrapper's `setup` already sets `secret_id_ttl=0` (non-expiring) and
`secret_id_num_uses=0` (unlimited logins), while keeping token lifetimes short.
Zero SecretID TTL is supported; mount limits can shorten positive SecretID
lifetimes but do not turn zero into an expiring lifetime. A role change applies
to newly issued SecretIDs, not existing ones.

This wrapper has no structured-setup validator. In bao-vault-init's structured
setup, non-expiring SecretIDs are an explicit per-role opt-in with
`"secret_id_ttl": 0`; its default remains thirty days. Token bounds are unchanged.
`rotate-secret-id` preserves the role's settings and reports zero TTL as
`Expires : never`. Non-expiring SecretIDs do not undo the short-token memory
fix; repeated issuance can still leave old credentials to manage separately.

### Choosing longer lifetimes

An app that really needs longer-lived tokens must ask for them. `setup` offers the defaults at
two prompts, so type another value (`30m`, `2h`, `720h`, or plain seconds) to override them for
that app. For scripted runs set the defaults with `BAO_SETUP_TOKEN_TTL` and
`BAO_SETUP_TOKEN_MAX_TTL`. The TTL cannot exceed the max TTL, a value that is not seconds or a
duration such as `1h30m` is rejected before anything is written, and `0` leaves that lifetime
to the server's default.

### Shorten existing roles and tidy old tokens

Roles created by an earlier version of this script keep the lifetime they were given, which
defaulted to `8760h`. Check a role, then shorten it. The write changes only the fields you
give; the role's policies and secret IDs are kept:

```sh
bao read auth/approle/role/<role-name>        # shows token_ttl and token_max_ttl
bao write auth/approle/role/<role-name> token_ttl=10m token_max_ttl=1h
```

This affects only tokens issued by later logins. Tokens that already exist keep their original
expiry, so a role that logged in thousands of times with the old lifetime leaves that many
tokens behind. In order of preference:

1. **Let them expire.** Nothing to run, and no consumer is affected, but each old token keeps
   using memory and storage until its original expiry.
2. **Tidy.** `bao write -f auth/token/tidy` removes index and accessor entries that no longer
   belong to a valid token. It runs in the background, does not revoke tokens that are still
   valid, and scans the token store, so on a very large store run it at a quiet time.
3. **Revoke by prefix, only if you must.** `bao lease revoke -prefix auth/approle/login/`
   revokes every token the AppRole mount ever issued, for all roles. Any application still
   holding one gets `403` until it logs in again, and on a large store it generates a lot of
   storage writes, so run it at a quiet time with the server's health in view. Confirm the
   prefix first with `bao list sys/leases/lookup/auth/approle/`, which lists one level only.

Avoid listing token accessors on a large store: that call enumerates all of them.

`check-approle` shows the pattern and proves a role works without leaving a token behind. It
prompts for the role ID and, without echoing it, the secret ID:

```sh
./bao-setup-vault.sh check-approle --ttl 15m --read myapp/production/private
```

Do not put the secret ID on the command line, where it lands in the shell history and the
process list. For automation, keep it in a file only you can read and pass the path:

```sh
./bao-setup-vault.sh check-approle --secret-id-file ~/.config/myapp/secret-id --read myapp/production/private
```

The file must be a regular file (not a symlink) with no group or other permissions
(`chmod 600`), and its first line is the secret ID.

The check logs in once with the role alone: it does not send `BAO_TOKEN` or `VAULT_TOKEN`, and
it runs the login in an empty temporary `HOME`, so a token stored by `bao login`
(`~/.vault-token`) and any token helper from the CLI's config file are not used either. It reads
each `--read` path with the new token without printing any value, and revokes the token with
revoke-self, also when a read fails or the script is interrupted or terminated. The exit status
is non-zero if the login, a read or the revoke fails. The secret ID is sent on stdin, never as a
command argument, and neither it nor the token is printed.

`--ttl` is sent as an optional `ttl` field of the login request. A server that does not
implement it ignores the field and answers with a warning, which the check reports; the role's
`token_ttl` then applies. The check prints the TTL the token actually received.

Roles created by `setup` have no default policy, so by default a token could neither look up
nor revoke itself. `setup` therefore adds two paths to every **private** policy:

```hcl
path "auth/token/lookup-self" { capabilities = ["read"] }
path "auth/token/revoke-self" { capabilities = ["update"] }
```

Public tokens are read-only and safe to expose, so they never get these paths: anyone holding
one could otherwise revoke it. Policies written by an earlier version of this script do not
have the two paths: add them with `bao policy read` and `bao policy write`. Do not re-run
`setup` for an app that already exists. Its folder-placeholder step writes `_created` and
`_type` to the same KV path the application reads, which replaces the current secret version
(KV v2 keeps the previous version, and `bao kv rollback` restores it).

## Lockout

OpenBao's user lockout is on by default for AppRole (also userpass and LDAP). After repeated
failed logins it locks the alias, which for AppRole is the `role_id`. With the defaults, 5
failed logins lock the role for 15 minutes (`lockout_threshold=5`, `lockout_duration=15m`; the
failure counter resets after `lockout_counter_reset=15m`). A locked role answers **every**
login with `403 permission denied`, even with brand-new valid credentials, whereas a plain
wrong secret answers `400 invalid role or secret ID`. So an app that keeps retrying with an old
secret after you re-issued credentials keeps the role locked, and the new credentials appear
not to work. An app that retries every couple of seconds trips the threshold again within
seconds of each unlock.

`setup` handles this for you. After it configures the role and issues a new SecretID, and
before the verification login, it reads `sys/locked-users`. If the role's `role_id` is locked,
it looks up the `approle` mount accessor in `sys/auth`, unlocks the role with
`sys/locked-users/<accessor>/unlock/<role_id>` and prints that the role was locked out by
repeated failed logins. **Update the app with the new secret promptly**; while it still sends
the old one, the role locks again. If verification still returns 403 after the unlock, `setup`
says so: an app may have re-locked the role. Update that app's secret first (or stop it), then
rerun. If the lockout state cannot be read, `setup` warns and carries on; the verification
login still gates printing credentials. If a locked role cannot be unlocked, `setup` stops
before printing anything.

```sh
./bao-setup-vault.sh locked-users                       # which roles are locked, by name
./bao-setup-vault.sh unlock-role heylomeet production   # unlocks heylomeet-production-backend
./bao-setup-vault.sh unlock-role --role <role-name>     # any AppRole by its exact name
```

`unlock-role` says whether the role was locked and unlocks it; `locked-users` maps locked
`role_id`s back to role names. Neither prints role IDs, SecretIDs, tokens or raw responses. The
admin token needs `read` on `sys/auth` and `sys/locked-users`, `update` on
`sys/locked-users/+/unlock/+`, and `read` on `auth/approle/role/*/role-id` (plus `list` on
`auth/approle/role` for `locked-users`). To see the raw state yourself, run
`bao read sys/locked-users`. To tune the policy, see `bao auth tune approle/` with the
`-user-lockout-*` flags and the [user lockout](https://openbao.org/docs/concepts/user-lockout/)
documentation.

Applications must back off when a login is rejected: stop or wait (exponential backoff with a
long cap, well beyond the 15-minute lock) instead of retrying on a short timer, and never retry
the same rejected secret in a loop.

## Rotating a SecretID

`rotate-secret-id` issues a new SecretID for an existing AppRole without touching anything
else: the role's settings, policies and RoleID stay as they are, and existing SecretIDs keep
working. Name the role like `unlock-role` does: `<app> <env>` means `<app>-<env>-backend`;
`--role <name>` takes any AppRole. Rotation takes two steps, so the app never loses access:

```sh
# 1. Issue, verify with one login (its token is revoked at once) and deliver:
./bao-setup-vault.sh rotate-secret-id heylomeet production
./bao-setup-vault.sh rotate-secret-id --role qrs-staging-ops --credentials-dir ~/secure/rotation-2026-11-17

# 2. After the app runs with the new SecretID, destroy all the role's other SecretIDs:
./bao-setup-vault.sh prune-secret-ids heylomeet production --keep <new accessor>
```

Without `--credentials-dir`, the RoleID and the new SecretID are printed once as
`export BAO_ROLE_ID=…` and `export BAO_SECRET_ID=…`, like `setup`. With it, `<role>.json`
(`role`, `role_id`, `secret_id`, `accessor`) is written to an owner-only directory outside Git
and no secret is printed; an existing file is never replaced, so use a new directory for each
rotation. Bind `role_id` and `secret_id`. The **accessor** only identifies the SecretID for
`prune-secret-ids`: it is not a credential and never goes into an app's configuration. The
output also shows the SecretID's expiry, how many earlier SecretIDs are still valid and the
exact prune command. The SecretID reaches the login over stdin, not the command line.

A new SecretID that fails its verification login is destroyed again and never shown; the
earlier ones are unchanged. A locked role is unlocked first, as in `setup` ([Lockout](#lockout)).

`prune-secret-ids` lists the accessors it will destroy and asks once (`--yes` skips the
question). It refuses an accessor to keep that the role does not have, so a typo destroys
nothing. Any app still using a destroyed SecretID can no longer log in, and its retries then
lock the role: update every consumer before pruning.

The admin token needs `read` on `auth/approle/role/<role>/role-id`, `list` on
`auth/approle/role/<role>/secret-id`, `update` on `auth/approle/role/<role>/secret-id` and
`auth/approle/role/<role>/secret-id-accessor/destroy`, plus the lockout permissions above.
Tokens need no rotation: each login issues a fresh short-lived token.

## Tests

```sh
bash tests/test.sh
```

The tests run the script against a fake `bao` that records every call, so they need no server.
They cover the client defaults, the status check, the generated policies, `check-approle`
(login payload, token reuse, revoke-self on success and on failure, and that no secret reaches
a process argument or the output), and the lockout handling (nothing locked, locked then
unlocked, unlock failure, unreadable state, `locked-users` and `unlock-role`).
