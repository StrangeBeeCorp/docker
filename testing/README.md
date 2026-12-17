# Docker compose for TheHive and Cortex

> [!IMPORTANT]
> all files in the `testing` folder are meant for prototyping, they **MUST NOT** be used in production

Refer to the following documentation pages for installation instructions and configuration:
- [Deploy TheHive with Docker Compose](https://docs.strangebee.com/thehive/installation/docker/)
- [Run Cortex with Docker](https://docs.strangebee.com/cortex/installation-and-configuration/run-cortex-with-docker/)

## Start

Run `bash ./scripts/init.sh`, then `docker compose up -d --wait`. The stack
answers at `https://<server name>/thehive` and `https://<server name>/cortex`.
Choose `localhost` as the server name when only this workstation uses the
stack.

## Default accounts

`scripts/init.sh` initialises the applications and prints these accounts at the end:

| Application | Login | Password |
|---|---|---|
| TheHive | `admin@thehive.local` | `secret` (TheHive default) |
| TheHive, UI | `analyst@thehive.local` | `secret` |
| TheHive, MCP | `analyst-mcp@thehive.local` | none: API key only |
| Cortex | `admin` | `secret`, set by `cortex_admin_password` in `.env` before the first `init.sh` run |

Both analyst accounts have the profile `analyst` in the organisation `demo`.
`analyst-mcp@thehive.local` is a service account for MCP clients: its API key
is in `thehive-mcp/secret/analyst-mcp-api-key`.

The TheHive trial licence allows 2 users that log in. When it has no free
place, `init.sh` does not create `analyst@thehive.local`, prints a warning, and
completes. The service accounts take no place.

It also creates:
- in TheHive, the `demo` organisation and the `thehive-flow@thehive.local` service account used by TheHive Flow
- in Cortex, the `demo` organisation and its `demo_admin` orgadmin, whose API key registers Cortex in TheHive, and a few analyzers that need no API key

Cortex listens on `0.0.0.0:9001`: change these passwords before exposing the host.

## TheHive MCP server

The stack has a TheHive MCP server. An MCP client, such as Claude Code,
connects to it at `https://<server name>/mcp`, with the Streamable HTTP
transport. `init.sh` prints this address at the end.

`init.sh` writes the TheHive API key of `analyst-mcp@thehive.local` to
`thehive-mcp/secret/analyst-mcp-api-key`, with the mode 600. git ignores this
file, and `init.sh` never prints the key. A new run of `init.sh` keeps the key
while TheHive accepts it.

Each request must have the TheHive API key of a user, in the header
`X-TheHive-Api-Key: <key>` or `Authorization: Bearer <key>`. nginx refuses a
request with no key or with a key that TheHive does not accept (`401`). The
MCP server acts in TheHive with the rights and the organisation of this user.
The header `X-TheHive-Org` selects another organisation of the user.

The key `thehivemcp_permissions` of `.env` sets the permission profile of the
MCP server: `read_only` (the default) or `admin`, which also lets the MCP
client create and change data. Run `docker compose up -d --wait` after a
change.
`init.sh` keeps the value of `.env`.

For a profile of your own, put a permissions file in the folder
`thehive-mcp/config/`, and set `thehivemcp_permissions` to
`/app/config/<file name>`. The MCP server reads this folder only, and cannot
change it. On Linux, the folder must have the mode 755 and the file the mode
644: the MCP server does not start when it cannot read the file.

nginx uses a self-signed certificate by default. Make your MCP client trust
`nginx/certs/server.crt`, for example with `NODE_EXTRA_CA_CERTS` for a Node.js
client. Or put your own certificate in `certificates/` before you run
`init.sh`.

Example with Claude Code:

```bash
export NODE_EXTRA_CA_CERTS="$PWD/nginx/certs/server.crt"
claude mcp add --transport http thehive https://<server name>/mcp \
  --header "X-TheHive-Api-Key: $(cat thehive-mcp/secret/analyst-mcp-api-key)"
```

## Configuration

`dot.env.template` lists every variable of `.env`, with its default. `init.sh` writes `.env` from it, keeps the values already set in an existing `.env`, and sets the `###CHANGEME###` ones.

## Network

The stack runs on a fixed subnet, `172.30.0.0/24` by default. TheHive, Cortex and TheHive Flow have fixed addresses (`thehive_ip`, `cortex_ip`, `thehive_flow_ip`): the egress guard of TheHive Flow allows these three addresses only. The other containers get an address from `stack_ip_range`.

If the subnet overlaps an existing network or VPN route (`Pool overlaps` at startup), change `stack_subnet`, `stack_ip_range` and the three addresses together in `.env`.

After a change of these addresses, recreate the network of the stack:
`docker compose down`, then `docker compose up -d --wait`.

## Upgrade

To upgrade a stack, get the new files (for example with `git pull`), then run
`scripts/init.sh`, then `docker compose up -d --wait`. `init.sh` keeps the
values of
`.env` and the certificate of nginx, and restarts nginx when it runs.

> [!NOTE]
> A stack made before the fixed subnet (November 2026) has a network with no
> subnet. Run `docker compose down` before `scripts/init.sh`.

## Backup and restore

`scripts/backup.sh` and `scripts/restore.sh` also copy the folder
`thehive-mcp/` with the permissions files, when it is there.

`restore.sh` puts back the folder `nginx/` of the backup. A backup made before
the MCP server has an nginx template with no `/mcp`. After you restore such a
backup, run `git restore nginx/templates/`, then `scripts/init.sh`, then
`docker compose up -d --wait`. `git restore` removes the changes that you made
by
hand in the template.
