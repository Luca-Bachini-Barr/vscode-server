# vscode-server

A container image for running VS Code in the browser (`code serve-web`) with
Docker tooling and the Claude Code extension preinstalled.

Published to `ghcr.io/luca-bachini-barr/vscode-server` for `linux/amd64` and
`linux/arm64` on every push to `main`.

## Image includes

- The Docker CLI, the Docker Compose v2 plugin and Docker Buildx. Mount the
  host Docker socket (`/var/run/docker.sock`) to run Docker commands from
  inside the container.
- `uv` / `uvx`, used by the MCP connectors below.
- `jq` and `git`.

## Editor extensions

Only `anthropic.claude-code` (Claude Code) is installed at build time (see
`vscode-server/Dockerfile`). This keeps the container's memory use low.
Install anything else from the Extensions view.

## Configuration

| Variable | Purpose |
|---|---|
| `PUID` / `PGID` | UID and GID that `vscodeuser` runs as. Match the owner of your mounted home directory. |
| `PORT` | Port the server listens on inside the container (default `8585`). |
| `TOKEN` / `TOKEN_FILE` | Optional connection token or password. Without one, the server runs with no authentication, so put it behind an authenticating reverse proxy. |
| `DEFAULT_FOLDER` | Folder to open when the URL has no path. |

See `docker-compose.vscode-server.yaml` for a starting point.

## MCP connectors (Claude Code)

Set `MCP_CONNECTORS` in the compose file's `environment:` block to a
comma-separated list of connectors to auto-configure for the Claude Code
extension on container start (`vscode-server/entrypoint.sh` writes them into
`~/.claude.json` before code-server launches). Each connector only needs its
own env vars set if it's enabled.

| Connector | Enable with | Required env vars |
|---|---|---|
| `home-assistant` | `MCP_CONNECTORS=home-assistant` | `HOMEASSISTANT_URL`, `HOMEASSISTANT_TOKEN` |
| `github` | `MCP_CONNECTORS=github` | `GITHUB_PERSONAL_ACCESS_TOKEN` |

Example:

```yaml
environment:
  - MCP_CONNECTORS=home-assistant,github
  - HOMEASSISTANT_URL=https://your-ha-instance
  - HOMEASSISTANT_TOKEN=your-long-lived-access-token
  - GITHUB_PERSONAL_ACCESS_TOKEN=your-fine-grained-pat
```

The `github` connector runs `github-mcp-server` via the host Docker socket
already mounted by this compose file, so no extra image dependency is
needed. The `home-assistant` connector uses `uvx` (installed in the image)
to run `ha-mcp` directly. Use a token scoped only to what each connector
needs — a fine-grained GitHub PAT limited to specific repositories, and a
Home Assistant long-lived token for the account you want it to act as.

To add support for another connector, add a matching `case` branch in
`configure_mcp_connectors()` in `vscode-server/entrypoint.sh` and document
its required env vars here.
