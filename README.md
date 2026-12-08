# stack-gitea

[Gitea](https://gitea.com), a self-hosted Git service, as a stack for
[homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

Everything is built from nixpkgs: Gitea with Git LFS and its built-in SSH
server, backed by PostgreSQL 17. Repositories, LFS objects, attachments,
packages and SSH host keys live in `DATA_DIR` (`/pool/gitea` inside the stack).
The `git.<your domain>` route accepts uploads up to 1 GB.

Gitea Actions is turned off in this version because a CI runner needs
containers. Local self-registration is off; an admin adds local accounts under
Site Administration, or people sign in through your OIDC provider.

## Getting started

1. Add the stack: `homelab stacks add github:homelab-ngx/stack-gitea`, or Add
   stack on the dashboard's Stacks page.
2. Set `DATA_DIR` to a folder on your storage pool for repositories and data.
3. Optionally set `SSH_CLIENTS`, `ADMIN_PASSWORD` and the three OIDC variables
   (see below).
4. Approve the grants and start the stack.
5. Open `https://git.<your domain>` and sign in as `admin`.

If `ADMIN_PASSWORD` is unset at the first start, the stack creates `admin` with
a random password and writes it to `/var/lib/gitea/first-admin-password` in the
stack. On the host, that file is
`/var/lib/homelab/appdata/stacks/gitea/root/var/lib/gitea/first-admin-password`.
Change the password in Gitea and delete that file.

## Git over SSH

Port 22 belongs to the host, so the host forwards TCP port 222 to Gitea's
built-in SSH server on port 2222 inside the stack. Add your public key under
Settings > SSH / GPG Keys, then clone over SSH as user `git`:

```bash
git clone ssh://git@git.<your domain>:222/<owner>/<repo>.git
```

The port grant accepts connections from your LAN by default. To reach Git over
SSH from the tailnet, the VPN or other addresses, set `SSH_CLIENTS` on the
stack's page or with `homelab stacks var set gitea SSH_CLIENTS --value-stdin`
(for example `tailnet`), then restart the stack.

## Sign in through your OIDC provider

Any provider that serves `/.well-known/openid-configuration` works.

1. In your provider, add a confidential client with a secret and redirect URL
   `https://git.<your domain>/user/oauth2/OIDC/callback`.
2. Set `OIDC_ISSUER_URL` to the issuer URL from its discovery document, such as
   `https://auth.example.com`.
3. Set `OIDC_CLIENT_ID` and `OIDC_CLIENT_SECRET` on the stack's page, or with
   `homelab stacks var set gitea <NAME> --value-stdin`.
4. Restart `gitea.service` on the stack's page, or run
   `homelab services restart gitea-gitea`.

Pass `--secret` when setting `OIDC_CLIENT_SECRET` from the CLI. All three
variables must be set, or Gitea starts without the stack-managed `OIDC` source.
Removing any of the three and restarting removes that source if no users are
still linked to it. You can also manage authentication sources under Site
Administration > Identity & Access > Authentication Sources.

Gitea asks for the scopes `openid email profile`. It takes the username from
`preferred_username`, the address from `email`, and the external account ID from
`sub`.

Every account your provider lets through gets a Gitea account on first sign-in,
so restrict who may use the client in your provider. New OIDC accounts are
regular users until an admin promotes them under Site Administration. An
existing local account with the same username or email asks you to sign in once
to link it.

A provider served by the same host, or on the internet, needs no grant. One
elsewhere on your network needs an egress grant:
`homelab stacks egress add gitea <address> 443/tcp`.

## Backup and restore

The stack recommends three folders: `/var/backup/postgresql` (a zstd dump made
by `postgresqlBackup-gitea.service`), `DATA_DIR` (repositories, LFS objects,
attachments, packages and SSH host keys), and `/var/lib/gitea/custom/conf`
(the signing and encryption keys Gitea uses for stored secrets and tokens). Keep
`custom/conf` with the database dump.

To restore:

1. Stop `gitea.service` on the stack's page, or run
   `homelab services stop gitea-gitea`.
2. Restore the three folders from your backup.
3. Replace the `gitea` database from the dump in `/var/backup/postgresql`.
4. Start `gitea.service` again.

To replace the database from the host, run:

```bash
systemd-run -M gitea --wait --pipe --setenv=PATH=/run/current-system/sw/bin -- /bin/sh -c \
  'runuser -u postgres -- dropdb --if-exists gitea && \
   zstdcat /var/backup/postgresql/gitea.sql.zstd | runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q postgres'
```

<!-- manifest:start -->
<!-- Made from homelab-stack.json. Change the manifest, not these lines. -->

Gitea self-hosted Git server with HTTP and SSH access.

## Services

- [Gitea](https://gitea.com) (`gitea.service`): Self-hosted Git service with code review, team collaboration and package registry.
- [PostgreSQL](https://www.postgresql.org) (`postgresql.service`)

## Grants

You approve each of these before the stack starts.

- Route: `git.<your domain>` to port 3000 in the stack, with requests up to 1GB. Gitea web interface, Git over HTTPS, Git LFS and package uploads.
- Storage: the folder in `DATA_DIR`, at `/pool/gitea` in the stack, read-write.
- Port: 222/tcp on the host to port 2222 in the stack, from the LAN of the host, the addresses you give in `SSH_CLIENTS`. Git over SSH via Gitea's built-in SSH server.

## Variables

| Name | Kind | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `DATA_DIR` | path | yes |  | Git repositories, LFS objects, attachments, packages and SSH host keys. The stack's gitea user and group take its owner and group. |
| `SSH_CLIENTS` | address | no |  | Who else may connect to Git over SSH on port 222, besides the LAN: the VPN, the tailnet or other addresses. |
| `ADMIN_PASSWORD` | secret | no |  | Password for the initial admin account. Unset, the stack makes a random one at the first start and writes it to /var/lib/gitea/first-admin-password. |
| `OIDC_ISSUER_URL` | env | no |  | Your OIDC provider's issuer URL, such as https://auth.example.com. Set it with the two below to sign in through the provider. |
| `OIDC_CLIENT_ID` | env | no |  | The client ID the provider gave Gitea. |
| `OIDC_CLIENT_SECRET` | secret | no |  | The client secret the provider gave Gitea. |

## Backup

The stack recommends these folders. None is backed up until you add it to a backup.

- Database dump: `/var/backup/postgresql` in the stack.
- Gitea data: the folder in `DATA_DIR`.
  - Without `/data/indexers/**`. Search indexes. Gitea rebuilds them.
  - Without `/data/queues/**`. Transient background queues.
  - Without `/data/sessions/**`. Active browser sessions.
  - Without `/data/tmp/**`. Temporary files.
  - Without `/data/repo-archive/**`. Cached repository archives. Gitea builds them again.
- Gitea secrets: `/var/lib/gitea/custom/conf` in the stack.
  - Without `/app.ini`. Generated from the stack at every start.

A backup run starts `postgresqlBackup-gitea.service` in the stack and waits for it before it copies.

## Health

An update is kept when all of this holds, and rolled back when it does not.

- `gitea.service` is active.
- `postgresql.service` is active.
- Port 3000 answers at `/api/healthz`.

Manifest version 1.1, built with nixpkgs `nixos-unstable`. Runs on [homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

<!-- manifest:end -->

## License

MIT, see [LICENSE](LICENSE).
