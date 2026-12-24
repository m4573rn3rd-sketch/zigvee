# Zigvee MCP server for Linux

One address and one key for a Linux machine's Ollama models and the local music engine. Python standard library only.

1. Packages (Ubuntu): `libvulkan-dev glslc spirv-headers cmake ninja-build git g++`, plus the graphics driver.
2. Copy this folder's files to `~/zigvee`, then run `build-engine.sh` (about 4 minutes) and `get-music-models.sh` (5.6 GB).
3. As root: `(umask 077; echo "ZIGVEE_MCP_KEY=$(openssl rand -hex 24)" > /etc/zigvee-mcp.env)`
4. Install `zigvee-mcp.service`, then `systemctl enable --now zigvee-mcp`.
5. In Zigvee: Settings > MCP Servers, URL `http://<server>:8820`, API key from step 3.

Other settings in `/etc/zigvee-mcp.env`: `ZIGVEE_MCP_PORT` (8820), `ZIGVEE_MUSIC_MAX_SECONDS` (120).

The connection is plain HTTP, so use it on a trusted network or VPN only. One song is made at a time; a second
request is told to try again. Before a song, the server asks Ollama to unload its models and waits for any running answer.
