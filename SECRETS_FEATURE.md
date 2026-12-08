# Secrets Management Feature

Status: **Proposed — not implemented**

Scope: all four NixOS hosts (`nixos`, `nixos-ripper`, `framework-13`, `framework-16`) and the `jay` Home Manager configuration.

## Summary

Adopt **`sops-nix` + `age`** as the declarative source of truth for machine and user secrets.

Secrets will be committed only in encrypted form, decrypted on the target host during activation, and exposed through runtime files under `/run/secrets` or generated runtime configuration files. Services should consume those files directly or through systemd credentials rather than embedding values in Nix expressions or environment variables where avoidable.

**1Password remains the human-facing password manager and the recovery/bootstrap store for administrative age keys.** Vault/OpenBao is not part of this feature.

## Goals

- Keep plaintext secrets out of Git, the Nix store, shell history, and world-readable files.
- Make secret deployment reproducible from the flake, subject only to possession of the appropriate private key.
- Give each host access only to the secrets it needs.
- Preserve unattended boot: no 1Password, network secret service, or interactive unlock required by system services.
- Make rotation, host onboarding, and host removal routine operations.
- Fit the existing service-module interface, which already prefers `environmentFile`, `passwordFile`, `tokenFile`, and similar file options.
- Separate system secrets from user-session secrets.

## Non-goals

- Replacing 1Password/Vaultwarden for human passwords, TOTP codes, SSH agent use, or browser credentials.
- Deploying Vault, OpenBao, or another online secrets service.
- Making secrets safe from a malicious root user on a running target host.
- Encrypting non-secret application configuration merely because it lives beside a secret.
- Migrating every desktop integration in the same change as the first server-secret pilot.

## Current state

There is no `sops`, `sops-nix`, `agenix`, or equivalent secrets input/module in `flake.nix`. Secrets are principally provisioned out-of-band as files below `/home/jay/.secrets`.

Current consumers include:

| Area | Current secret source |
|---|---|
| GNOME Remote Desktop | `/home/jay/.secrets/grd-rdp.env` |
| Gitea MCP | `/home/jay/.secrets/gitea-mcp-token` |
| pi-chat | `/home/jay/.secrets/pi-chat.env` |
| Wallabag TTS | `/home/jay/.secrets/wallabag-tts.env` |
| Paperless admin | `/home/jay/.secrets/paperless-admin-password` |
| Paperless AI / Paperless GPT | `/home/jay/.secrets/paperless-ai.env`, `paperless-gpt.env` |
| RomM | `/home/jay/.secrets/romm.env` |
| Backrest | `/home/jay/.secrets/backrest-password.bcrypt` |
| Vaultwarden | `/home/jay/.secrets/vaultwarden.env` |
| Vikunja | `/home/jay/.secrets/vikunja.env` |
| Grayboard OIDC | `/home/jay/.secrets/grayboard.env` |
| tsidp | `/home/jay/.secrets/tsidp.env` |
| Show Friends previews | `/home/jay/.secrets/show-friends-preview.env` |
| Optional/default service modules | `aixle-flow`, `restic-backup`, and `rclone-s3` secret paths |
| Clawdbot | A separate setup script creates `~/.secrets/clawdbot/*` |
| User shell/API integrations | `~/.config/google-*` and `~/.config/gogcli/keyring-password` |

This works operationally, but it makes host rebuilds incomplete, leaves no declarative access policy, and provides no consistent rotation workflow.

### Known high-priority issue

`hosts/nixos/default.nix` sets `gitea.runner.token` inline. In `modules/services/gitea.nix`, the fallback writes that value using `pkgs.writeText`, which places the plaintext token in the Nix store.

The runner should use `gitea.runner.tokenFile`. Because the token has already been materialized in the store, **rotate it during migration**; deleting the expression or scrubbing Git history alone does not invalidate exposed copies.

## Options considered

| Option | Decision |
|---|---|
| **`sops-nix` + age** | **Selected.** Best fit for four hosts, structured secrets, multi-value environment templates, and declarative NixOS/Home Manager integration. |
| `agenix` | Good simpler alternative for one-file-per-secret workflows, but less convenient for the existing multi-variable env files and templates. |
| `systemd-creds` / `LoadCredentialEncrypted=` | Useful complement for runtime delivery and host-bound encryption, not a complete multi-host source-of-truth workflow by itself. |
| 1Password runtime integration | Keep for administration and user secrets. Requiring it for every system service would add authentication, availability, and bootstrap-token dependencies. |
| Vault/OpenBao | Reconsider only if dynamic short-lived credentials or a larger multi-user deployment become requirements. |

## Target architecture

### Repository layout

The final layout may evolve, but the intended shape is:

```text
.sops.yaml
secrets/
  common.yaml
  nixos.yaml
  nixos-ripper.yaml
  framework-13.yaml
  framework-16.yaml
```

Use a common encrypted file only for values genuinely shared by all intended recipients. Prefer host-specific files so a laptop cannot decrypt server-only credentials.

Secret names should be stable and service-oriented, for example:

```text
paperless/admin_password
vaultwarden/admin_token
vikunja/jwt_secret
grayboard/oidc_client_secret
gitea/runner_token
```

Secret names and file paths are metadata, not a place to hide sensitive values.

### Key model

- Maintain at least one **admin age identity** capable of editing and rekeying all secret files.
- Store the admin private key in 1Password and an offline recovery copy. Do not copy it to every host.
- Give each host its own age recipient, normally derived from its SSH host public key with `ssh-to-age`.
- Configure `sops-nix` to use the corresponding private host key, normally `/etc/ssh/ssh_host_ed25519_key`.
- Commit only public recipients in `.sops.yaml`; never commit private age keys or SSH host private keys.
- Preserve a host's private key across reinstalls where practical. A new host identity requires updating recipients and re-encrypting its secrets.
- Home Manager user secrets should use a user-controlled identity rather than giving the user's session access to every host secret.

### Decryption and delivery

At activation time:

1. Nix evaluates references to encrypted SOPS files and runtime secret paths.
2. `sops-nix` decrypts secrets using the local host identity.
3. Secrets are materialized outside the Nix store, normally below `/run/secrets` or `/run/secrets.d`.
4. Ownership, group, and mode are declared per secret.
5. Services consume the generated path; supported units are restarted or reloaded when their inputs change.

The decrypted values are runtime state, not build artifacts. Encrypted SOPS source files may pass through the Nix store safely; plaintext files must not.

Illustrative Nix shape, not yet applied:

```nix
sops.secrets."paperless/admin_password" = {
  sopsFile = ../secrets/nixos.yaml;
};

paperless.passwordFile =
  config.sops.secrets."paperless/admin_password".path;
```

For multi-variable environment files, generate a runtime template rather than putting secret values in Nix:

```nix
sops.templates."vikunja.env" = {
  content = ''
    VIKUNJA_SERVICE_JWTSECRET=${config.sops.placeholder."vikunja/jwt_secret"}
  '';
};

vikunja.environmentFile = config.sops.templates."vikunja.env".path;
```

Exact options and service wiring should be verified against the pinned `sops-nix` revision during implementation.

### Consumption policy

Use the strongest delivery mechanism the application supports:

1. **Application-native secret file options**, such as `passwordFile`, `tokenFile`, or `credentialsFile`.
2. **systemd credentials**, using `LoadCredential` and `$CREDENTIALS_DIRECTORY`, especially for services that can read credentials directly.
3. **Runtime-generated environment files**, generated by SOPS templates with restrictive permissions, when the application only supports environment configuration.
4. **Inline Nix secret strings only for public/non-sensitive values.** A `token`, `password`, API key, private key, or client secret must not be assigned directly in a Nix expression.

Prefer dedicated service users or `DynamicUser` where compatible. Environment variables should be the compatibility fallback, not the default: they are more readily exposed through process diagnostics, subprocesses, container inspection, and crash reports.

## Integration plan

### Flake wiring

Add a pinned `sops-nix` flake input and pass it into the existing host-construction path in `lib/mkHost.nix`.

Import the NixOS module for all hosts and configure host-specific defaults without duplicating secret declarations across every host file. Home Manager integration should be explicit and limited to user secrets that benefit from declarative deployment.

Run `nix flake check` after the structural implementation and after each migration batch.

### Host bootstrap

For a new or reinstalled host:

1. Ensure the SSH host keypair exists and record its public age recipient.
2. Add that recipient only to the SOPS creation rules for files the host needs.
3. Run `sops updatekeys` on the affected encrypted files from an admin identity.
4. Rebuild on the host with its private host key available.
5. Verify that secrets appear with the expected owner/mode and that services become healthy.

For a fresh install, preserve or deliberately provision the host identity before expecting unattended secret decryption.

### Rotation

To rotate a value:

1. Update the encrypted SOPS document with `sops`.
2. Rebuild the affected host.
3. Restart/reload affected services if the module does not already handle it.
4. Verify the service and remove any obsolete manually provisioned copy.

To remove a host:

1. Delete its recipient from `.sops.yaml`.
2. Run `sops updatekeys` on every affected file.
3. Rotate actual secret values that the removed host could previously read. Rekeying alone does not protect old ciphertext already copied elsewhere.

## Migration phases

### Phase 0 — Inventory and backup

- Record each current secret's consumer, format, owner, mode, and host scope without copying values into documentation.
- Back up the existing manual secret files securely.
- Identify which values are shared, per-host, per-user, or safe to retire.
- Establish a clean `nix flake check` baseline.

### Phase 1 — Secrets infrastructure

- Add `sops-nix`, `.sops.yaml`, encrypted secret files, and the admin/host key model.
- Deploy one low-risk canary secret to each host.
- Validate permissions, rebuild behavior, secret updates, and recovery instructions before migrating production services.

### Phase 2 — Remove the inline Gitea runner token

- Move the runner token into the encrypted `nixos` secret set.
- Set `gitea.runner.tokenFile` to the runtime path.
- Rotate the existing token.
- Confirm no plaintext token is present in the evaluated runner configuration or newly built store paths.

### Phase 3 — Server services

Migrate in small, verifiable batches:

1. Vaultwarden, Paperless, Backrest, and other high-value credentials.
2. Vikunja, Grayboard OIDC, tsidp, Gitea MCP, and related service tokens.
3. Paperless AI/GPT, RomM, Wallabag TTS, pi-chat, Show Friends, and remaining env-file consumers.
4. Optional modules such as `restic-backup`, `rclone-s3`, and `aixle-flow` when enabled.

After each batch, verify service health, permissions, restart behavior, backups, and rollback.

### Phase 4 — User and auxiliary integrations

- Decide whether Clawdbot should join the main flake's secrets design or retain its separate lifecycle.
- Move appropriate `jay` user secrets into Home Manager-managed SOPS secrets.
- Replace ad hoc shell reads only where the user identity is available reliably at login/session start.
- Keep interactive 1Password-backed workflows where they are more convenient.

### Phase 5 — Cleanup and guardrails

- Remove obsolete references to `/home/jay/.secrets`.
- Delete manual files only after the replacement has survived a reboot and the secure backup is confirmed.
- Add a lightweight check or review rule for common plaintext-secret patterns.
- Document recovery and rotation in the main operational docs.

## Security properties and limits

- SOPS protects the Git copy and limits decryption to configured recipients. It does not protect secrets from root on a running host.
- A copied SSH host private key plus the encrypted repository can expose that host's secrets. Use full-disk encryption for powered-off devices and protect backups of host keys.
- TPM-bound age identities or `systemd-creds` may be evaluated later for stronger host binding, but recovery complexity makes them unsuitable as an implicit first-step requirement.
- Public recipients and encrypted files are safe to commit. Private admin keys, host keys, decrypted environment files, and backup exports are not.
- Secret decryption must remain local. System service startup must not depend on GitHub, 1Password, Tailscale, or another host being available.
- Use least-privilege recipients even when a single shared file would be more convenient.

## Acceptance criteria

- No plaintext application secret is committed to Git or embedded in a Nix expression.
- No plaintext service secret is materialized in a Nix store path.
- Each host can decrypt only its intended secret files.
- All active `/home/jay/.secrets` service references are replaced or explicitly documented as deferred.
- Secret ownership and modes are declared and verified.
- System services start after reboot without access to 1Password or an external secret API.
- The inline Gitea runner token is removed and rotated.
- Rotation, host onboarding, host removal, admin-key recovery, and host-key loss procedures are documented.
- Secret changes trigger the necessary service restarts/reloads.
- `nix flake check` and relevant host builds pass after implementation.

## Open decisions

- Whether host secret files should remain monolithic or be split further by service/domain.
- Whether user secrets should use a dedicated age identity, host identity, or a 1Password-backed workflow.
- Whether to adopt TPM-bound identities after the basic migration.
- How much of Clawdbot's separate flake/setup should be brought under the main host configuration.
- Whether any generated environment files can later be replaced by native credential-file support in the applications.
