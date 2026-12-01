#!/usr/bin/env bash
set -euo pipefail

# Entrypoint: mirror upstream UID/GID handling for 'vscodeuser', then ensure docker socket
# supplementary group membership and finally start code-server as the runtime user.

USERNAME="vscodeuser"

# Get current UID/GID from image
CURRENT_UID=$(id -u "$USERNAME")
CURRENT_GID=$(id -g "$USERNAME")

# Target values come from env or default to current
TARGET_UID=${PUID:-$CURRENT_UID}
TARGET_GID=${PGID:-$CURRENT_GID}

# Rewrite the numeric IDs in /etc/passwd and /etc/group directly instead of
# using usermod/groupmod. `usermod -u` also walks the user's entire home
# directory to re-own every file -- here that is the NFS-mounted
# /home/$USERNAME, so it took ~6.5 minutes on every container start even
# though the files were already correctly owned. Ownership of the mount is
# still fixed below, but only when its top-level owner is actually wrong.
# `cat >` (not mv) keeps the files' own inode, owner and permissions.
set_user_ids() {  # <user> <uid> <gid>
  awk -F: -v OFS=: -v u="$1" -v uid="$2" -v gid="$3" '$1 == u { $3 = uid; $4 = gid } 1' /etc/passwd > /etc/passwd.new \
    && cat /etc/passwd.new > /etc/passwd && rm -f /etc/passwd.new
}
set_group_id() {  # <group> <gid>
  awk -F: -v OFS=: -v g="$1" -v gid="$2" '$1 == g { $3 = gid } 1' /etc/group > /etc/group.new \
    && cat /etc/group.new > /etc/group && rm -f /etc/group.new
}

if [ "$CURRENT_UID" != "$TARGET_UID" ] || [ "$CURRENT_GID" != "$TARGET_GID" ]; then
  echo "Changing $USERNAME UID:GID from $CURRENT_UID:$CURRENT_GID to $TARGET_UID:$TARGET_GID"

  # Remove conflicting user if UID already taken by another account
  EXISTING_USER=$(getent passwd "$TARGET_UID" | cut -d: -f1 || true)
  if [ -n "$EXISTING_USER" ] && [ "$EXISTING_USER" != "$USERNAME" ]; then
    echo "WARNING: UID $TARGET_UID already exists for user '$EXISTING_USER'"
    echo "Removing conflicting user '$EXISTING_USER'"
    userdel "$EXISTING_USER" || true
  fi

  # If GID exists for another group, reuse it; otherwise adjust groupid
  EXISTING_GROUP=$(getent group "$TARGET_GID" | cut -d: -f1 || true)
  if [ -n "$EXISTING_GROUP" ] && [ "$EXISTING_GROUP" != "$USERNAME" ]; then
    echo "GID $TARGET_GID already exists as group '$EXISTING_GROUP', using it"
  elif [ "$CURRENT_GID" != "$TARGET_GID" ]; then
    set_group_id "$USERNAME" "$TARGET_GID" || true
  fi
  set_user_ids "$USERNAME" "$TARGET_UID" "$TARGET_GID" || true

  # The container's embedded account always starts at its image-default UID
  # (e.g. 1000), so this branch runs on every freshly-created container
  # regardless of whether the mounted /home/$USERNAME data is already
  # correctly owned (it will be, on every redeploy after the first). Only
  # pay for the recursive walk when the mount's own ownership disagrees.
  MOUNT_OWNER_UID="$(stat -c '%u' "/home/$USERNAME" 2>/dev/null || echo -1)"
  MOUNT_OWNER_GID="$(stat -c '%g' "/home/$USERNAME" 2>/dev/null || echo -1)"
  if [[ "$MOUNT_OWNER_UID" != "$TARGET_UID" || "$MOUNT_OWNER_GID" != "$TARGET_GID" ]]; then
    chown -R "$TARGET_UID":"$TARGET_GID" "/home/$USERNAME" || true
  fi
  echo "UID/GID changed successfully to $(id -u "$USERNAME"):$(id -g "$USERNAME")"
else
  echo "Using default UID:GID $CURRENT_UID:$CURRENT_GID"
fi

# If docker socket present, ensure group for its GID exists and add runtime user to it
if [[ -S /var/run/docker.sock ]]; then
  DOCKER_GID=$(stat -c '%g' /var/run/docker.sock || true)
  if [[ -n "$DOCKER_GID" ]]; then
    DOCKER_GNAME=$(getent group "$DOCKER_GID" | cut -d: -f1 || true)
    if [[ -z "$DOCKER_GNAME" ]]; then
      DOCKER_GNAME="docker_${DOCKER_GID}"
      groupadd -g "$DOCKER_GID" "$DOCKER_GNAME" || true
    fi
    usermod -aG "$DOCKER_GNAME" "$USERNAME" || true
  fi
fi

# Fix ownership of common mounts. These are large, slow-to-walk trees on
# every boot (extension caches, CLI binaries, etc.), so skip the recursive
# chown when the mount's top-level ownership is already correct -- it only
# needs to run again after a fresh/empty volume mount or a genuine UID/GID
# change, both already handled above.
#
# /home itself is deliberately chowned non-recursively: it's a plain
# directory from the base image (not a volume), so its own ownership
# reverts to the image default on every fresh container even though
# /home/$USERNAME beneath it (a real mount) is already correct. A
# recursive chown on /home walks straight back down through that mount
# and re-chowns the whole tree anyway, defeating this optimization
# entirely -- nothing runs "as" /home, only as /home/$USERNAME, so the
# directory entry itself is all that needs fixing here.
#
# .vscode and .vscode-server/extensions are listed separately even though
# they're nested under /home/$USERNAME: on Swarm they're their own local
# (per-node, not NFS-shared) volumes, so a node that has never run this
# service before gets a fresh, root-owned copy of each even when the
# parent /home/$USERNAME mount is already correctly owned. Checking only
# the parent previously let a node it had never scheduled onto silently
# get an unwritable cache dir, which crashed the CLI on startup.
TARGET_UID_NOW="$(id -u "$USERNAME")"
TARGET_GID_NOW="$(id -g "$USERNAME")"
for d in "/home/$USERNAME" /config "/home/$USERNAME/.vscode" "/home/$USERNAME/.vscode-server/extensions"; do
  if [[ -d "$d" ]]; then
    OWNER_UID="$(stat -c '%u' "$d" 2>/dev/null || echo -1)"
    OWNER_GID="$(stat -c '%g' "$d" 2>/dev/null || echo -1)"
    if [[ "$OWNER_UID" != "$TARGET_UID_NOW" || "$OWNER_GID" != "$TARGET_GID_NOW" ]]; then
      chown -R "$TARGET_UID_NOW":"$TARGET_GID_NOW" "$d" || true
    fi
  fi
done
if [[ -d /home ]]; then
  chown "$TARGET_UID_NOW":"$TARGET_GID_NOW" /home || true
fi

# Ensure user config dir exists and is writable (some mounts may be root-owned)
# This avoids permission errors when code-server tries to create ~/.config
if [[ -d "/home/$USERNAME" ]]; then
  mkdir -p "/home/$USERNAME/.config" || true
  chown -R "$(id -u "$USERNAME")":"$(id -g "$USERNAME")" "/home/$USERNAME/.config" || true
fi

# Docker extension is installed at image build time; runtime installation
# is no longer required. Keep this block removed to avoid first-boot
# network/install activity and to ensure deterministic container start.

# Pre-seed the Claude Code extension's MCP connector config from env vars,
# so a connector selected in docker-compose is ready as soon as the editor
# opens instead of requiring manual `claude mcp add` inside the container.
# Add a new "name)" case below for each additional supported connector.
configure_mcp_connectors() {
  local claude_json="/home/$USERNAME/.claude.json"
  local uid gid
  uid=$(id -u "$USERNAME")
  gid=$(id -g "$USERNAME")

  [[ -f "$claude_json" ]] || echo '{}' > "$claude_json"
  jq 'if has("mcpServers") then . else . + {"mcpServers": {}} end' "$claude_json" > "${claude_json}.tmp" \
    && mv "${claude_json}.tmp" "$claude_json"

  # Claude Code spawns MCP servers with a minimal environment -- no HOME, no
  # PATH -- rather than inheriting the extension host's own environment. For
  # a connector like `uvx ... ha-mcp` that matters a lot: without HOME, uv
  # can't find this user's warm ~/.cache/uv (Python interpreter + packages
  # already fetched at image/first-run time) and instead cold-downloads
  # everything from scratch under /root, which alone can exceed the MCP
  # client's connection timeout on this hardware; without PATH it then fails
  # outright (`realpath`/`dirname`/`exec` not found). Every connector here
  # gets an explicit HOME and PATH so it works regardless of the spawn
  # environment Claude Code happens to provide.
  local user_home="/home/$USERNAME"
  local user_path="$user_home/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/games:/usr/games"

  IFS=',' read -ra requested <<< "${MCP_CONNECTORS}"
  for raw_name in "${requested[@]}"; do
    local name server
    name=$(echo "$raw_name" | xargs)
    [[ -z "$name" ]] && continue

    case "$name" in
      home-assistant)
        if [[ -z "${HOMEASSISTANT_URL:-}" || -z "${HOMEASSISTANT_TOKEN:-}" ]]; then
          echo "WARNING: MCP connector 'home-assistant' requested but HOMEASSISTANT_URL/HOMEASSISTANT_TOKEN are not set; skipping"
          continue
        fi
        # ha-mcp@latest tracks upstream, which raises its minimum Python
        # over time (9.3.0 requires >=3.14,<3.15). A stale pin here makes
        # uvx fail dependency resolution instantly and Claude Code only
        # reports "Connection closed". Override with HA_MCP_PYTHON in
        # docker-compose when upstream moves again.
        local ha_mcp_python="${HA_MCP_PYTHON:-3.14}"
        server=$(jq -n --arg url "$HOMEASSISTANT_URL" --arg token "$HOMEASSISTANT_TOKEN" \
          --arg home "$user_home" --arg path "$user_path" --arg py "$ha_mcp_python" '{
          type: "stdio",
          command: "uvx",
          args: ["--python", $py, "ha-mcp@latest"],
          env: {HOMEASSISTANT_URL: $url, HOMEASSISTANT_TOKEN: $token, HOME: $home, PATH: $path}
        }')
        ;;
      github)
        if [[ -z "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]]; then
          echo "WARNING: MCP connector 'github' requested but GITHUB_PERSONAL_ACCESS_TOKEN is not set; skipping"
          continue
        fi
        server=$(jq -n --arg token "$GITHUB_PERSONAL_ACCESS_TOKEN" \
          --arg home "$user_home" --arg path "$user_path" '{
          type: "stdio",
          command: "docker",
          args: ["run", "-i", "--rm", "-e", "GITHUB_PERSONAL_ACCESS_TOKEN", "ghcr.io/github/github-mcp-server"],
          env: {GITHUB_PERSONAL_ACCESS_TOKEN: $token, HOME: $home, PATH: $path}
        }')
        ;;
      *)
        echo "WARNING: unknown MCP connector '$name' requested; skipping"
        continue
        ;;
    esac

    # Merge into any existing entry rather than replacing it: the keys built
    # above (command, args, and the env values from docker-compose) are still
    # refreshed on every start, but anything else added to the entry by hand
    # -- e.g. extra env vars such as ha-mcp's ENABLE_BETA_FEATURES /
    # HAMCP_* screenshot settings -- now survives container restarts instead
    # of being silently wiped.
    jq --arg name "$name" --argjson server "$server" \
      '.mcpServers[$name] = ((.mcpServers[$name] // {}) * $server)' "$claude_json" > "${claude_json}.tmp" \
      && mv "${claude_json}.tmp" "$claude_json"
    echo "Configured MCP connector '$name'"
  done

  chown "$uid":"$gid" "$claude_json" || true
  chmod 600 "$claude_json" || true
}

if [[ -n "${MCP_CONNECTORS:-}" ]]; then
  configure_mcp_connectors
fi

# Build the same CMD as upstream start.sh
if [ -z "${PORT:-}" ]; then
  PORT=8585
fi
if [ -z "${HOST:-}" ]; then
  HOST=0.0.0.0
fi

if command -v code >/dev/null 2>&1; then
  CODE_BIN=$(command -v code)
else
  CODE_BIN="/usr/bin/code"
fi

# Some upstream/nerasse images ship a 'code' binary that expects the older
# code-server / code-tunnel flags (e.g. --without-connection-token). Newer
# standalone code-server releases use `--auth none|password`. Detect which
# interface the binary exposes and choose flags accordingly.
HELP_OUTPUT=$($CODE_BIN serve-web --help 2>/dev/null || $CODE_BIN --help 2>/dev/null || true)
if echo "$HELP_OUTPUT" | grep -q -- --without-connection-token; then
  # Use upstream/nerasse-style flags
  CMD="$CODE_BIN serve-web --host $HOST --port $PORT"
  if [ -z "${TOKEN:-}" ]; then
    CMD="$CMD --without-connection-token"
  else
    CMD="$CMD --connection-token $TOKEN"
  fi
  if [ -n "${TOKEN_FILE:-}" ]; then
    CMD="$CMD --connection-token-file $TOKEN_FILE"
  fi
  CMD="$CMD --accept-server-license-terms"
  # code serve-web has no --extensions-dir flag; it only loads extensions
  # listed in ~/.vscode-server/extensions/extensions.json. The /home mount
  # hides the build-time copy there, so seed it from the stable /opt copy
  # the FIRST time this volume is used (empty extensions dir). Once VS
  # Code's own marketplace auto-update has run against this volume, it owns
  # extensions.json going forward -- re-copying the build-time /opt version
  # on every boot would silently downgrade any extension (e.g. Claude Code)
  # back to whatever was baked in at image build time and fight the
  # auto-updater on every restart.
  if [ -d "/opt/code-server-extensions" ] && [ -z "$(ls -A "/home/$USERNAME/.vscode-server/extensions" 2>/dev/null)" ]; then
    mkdir -p "/home/$USERNAME/.vscode-server/extensions" || true
    cp -a /opt/code-server-extensions/* "/home/$USERNAME/.vscode-server/extensions/" 2>/dev/null || true
    chown -R "$(id -u $USERNAME)":"$(id -g $USERNAME)" "/home/$USERNAME/.vscode-server/extensions" || true
  fi
else
  # Default to newer code-server CLI which accepts --auth
  CMD="$CODE_BIN serve-web --host $HOST --port $PORT"
  if [ -n "${TOKEN_FILE:-}" ]; then
    if [ -f "$TOKEN_FILE" ]; then
      TOKEN_FILE_VALUE=$(cat "$TOKEN_FILE" 2>/dev/null || true)
      if [ -n "$TOKEN_FILE_VALUE" ]; then
        export PASSWORD="$TOKEN_FILE_VALUE"
      fi
    fi
  fi
  if [ -n "${TOKEN:-}" ]; then
    export PASSWORD="$TOKEN"
  fi
  if [ -n "${PASSWORD:-}" ]; then
    CMD="$CMD --auth password"
  else
    CMD="$CMD --auth none"
  fi
fi
if [ -n "${SERVER_DATA_DIR:-}" ]; then
  CMD="$CMD --server-data-dir $SERVER_DATA_DIR"
fi
if [ -n "${SERVER_BASE_PATH:-}" ]; then
  CMD="$CMD --server-base-path $SERVER_BASE_PATH"
fi
if [ -n "${SOCKET_PATH:-}" ]; then
  CMD="$CMD --socket-path $SOCKET_PATH"
fi
# code-server v4 does not accept `--accept-server-license-terms`; skip it
if [ -n "${VERBOSE:-}" ] && [ "$VERBOSE" = "true" ]; then
  CMD="$CMD --verbose"
fi
if [ -n "${LOG_LEVEL:-}" ]; then
  CMD="$CMD --log $LOG_LEVEL"
fi
if [ -n "${CLI_DATA_DIR:-}" ]; then
  CMD="$CMD --cli-data-dir $CLI_DATA_DIR"
fi
# Workspace/folder to open when no path is given in the browser URL. Only
# added if this code binary's serve-web actually supports it.
if [ -n "${DEFAULT_FOLDER:-}" ] && echo "$HELP_OUTPUT" | grep -q -- --default-folder; then
  CMD="$CMD --default-folder $DEFAULT_FOLDER"
fi

  # Only add --extensions-dir if the binary's serve-web supports it
  if echo "$HELP_OUTPUT" | grep -q -- --extensions-dir; then
    if [ -d "/opt/code-server-extensions" ]; then
      CMD="$CMD --extensions-dir /opt/code-server-extensions"
    fi
  fi
echo "Executing: $CMD (as $USERNAME)"
exec su - "$USERNAME" -c "$CMD"
