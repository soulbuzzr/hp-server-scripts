# File sharing over Tailscale Serve, Funnel, Caddy and Authelia

This guide documents the HP EliteBook 8460p server's current file-sharing and remote-access configuration. It is based on the repository's `Tailscale serve and funnel with caddy.conf` command notes and the Caddyfile embedded in that file.

It describes the existing setup; it is **not** an installer. Paths, hostnames, ports and service state must be checked on the live server before making changes.

> **Important security distinction:** Tailscale Serve on port `1000` is private to the tailnet, but it does not pass through Caddy or Authelia. Funnel on port `8443` is public-facing and is routed through Authelia. Funnel on port `443` currently exposes the monitoring dashboard without an Authelia check in the supplied Caddyfile. Do not assume that every public endpoint has the same authentication protection.

## 1. Architecture at a glance

The server uses two different ways to share files:

1. **Tailscale Serve (`:1000`)** serves directories directly to devices on the tailnet. It is the simple, private route for the owner's devices. It bypasses Caddy and Authelia.
2. **Tailscale Funnel (`:8443`)** makes a Caddy listener reachable from the public internet. Caddy checks requests with Authelia before serving the camera recordings, live recordings or data drive. Requests outside those three share paths are proxied to Immich.

There are also two other Funnel endpoints: the monitoring dashboard on `:443` and the Authelia portal on `:10000`.

### Port and service map

| Public or tailnet URL | Tailscale mode | Local target | Purpose and authentication in this configuration |
|---|---|---|---|
| `https://hpelitebook8460p.billfish-emperor.ts.net:1000` | Serve; tailnet only | Local directory targets configured under `/camera/`, `/live/` and `/drive/` | Direct directory sharing. No Caddy or Authelia layer; access is governed by tailnet membership and Tailscale access-control policy. |
| `https://hpelitebook8460p.billfish-emperor.ts.net:8443` | Funnel; public internet | `http://127.0.0.1:9081` | Caddy file shares protected by `forward_auth` to Authelia; all other paths fall through to Immich, also after the authentication check. |
| `https://hpelitebook8460p.billfish-emperor.ts.net:10000` | Funnel; public internet | `http://127.0.0.1:9091` | Authelia portal / login endpoint. |
| `https://hpelitebook8460p.billfish-emperor.ts.net` (port `443`) | Funnel; public internet | `http://127.0.0.1:8080` | Monitoring dashboard: Caddy proxies to Gunicorn at `127.0.0.1:5000`. The supplied Caddy block does not add Authelia authentication here. |

Tailscale Funnel currently supports only ports `443`, `8443` and `10000`; the configured public ports match that restriction. Tailscale Serve is a different feature: it restricts access to the tailnet and applies the tailnet's access-control rules.

## 2. File-share URL mapping

### Tailnet-only share on port 1000

The current Tailscale Serve configuration maps these URL paths directly to local directories:

| URL path | Local directory |
|---|---|
| `/camera/` | `/mnt/camera` |
| `/live/` | `/home/hpserver/Ramdisk/Camera_Recording` |
| `/drive/` | `/mnt/data` |

The configured commands are:

```bash
sudo tailscale serve --bg --https=1000 --set-path=/camera /mnt/camera
sudo tailscale serve --bg --https=1000 --set-path=/live   /home/hpserver/Ramdisk/Camera_Recording
sudo tailscale serve --bg --https=1000 --set-path=/drive  /mnt/data
```

These are directory-serving rules, not reverse proxies to Caddy. A client must be connected to the same tailnet and permitted by the tailnet's access-control rules. The Tailscale file server presents directory listings and files; no upload or delete handler is configured.

**Important:** the direct `:1000` share serves the full directory roots. In particular, `/drive/` does not apply Caddy's `hide` rules. The `immich_master_backup` and `lost+found` directories that are hidden on the Caddy route may still be visible through `/drive/` on port `1000`. Treat the whole `/mnt/data` tree as visible to everyone who is allowed to reach this Serve endpoint, or change the share root / access policy accordingly.

### Public, Authelia-protected shares on port 8443

The public route uses these mappings:

| Public URL path | Caddy filesystem root | Notes |
|---|---|---|
| `/camera/` | `/mnt/camera` | Hides `lost+found`. |
| `/live/` | `/home/hpserver/Ramdisk/Camera_Recording` | No explicit hidden path is configured. |
| `/drive/` | `/mnt/data` | Hides `immich_master_backup` and `lost+found`. |
| Any other path | Immich at `127.0.0.1:2283` | Reached only after the Authelia check succeeds. |

The Caddy `handle_path` directive strips the matching URL prefix before the static file server resolves the requested path. For example, `/camera/2026/December/clip.mp4` maps to `/mnt/camera/2026/December/clip.mp4`. The explicit redirects from `/camera`, `/live` and `/drive` to their trailing-slash versions keep the share links canonical and prevent those bare paths from falling through to Immich.

The Caddy `file_server browse` handler provides directory browsing and file downloads. This configuration does not define an upload or write endpoint.

## 3. How the Caddyfile works

The active Caddyfile is expected at:

```text
/etc/caddy/Caddyfile
```

The configuration recorded in the repository's `.conf` notes is:

```caddyfile
:8080 {
        bind 127.0.0.1
        encode gzip zstd
        reverse_proxy 127.0.0.1:5000
}

http://:9081 {
        bind 127.0.0.1

        route {
                # 1. Authelia login runs first for EVERYTHING below
                forward_auth 127.0.0.1:9091 {
                        uri /api/authz/forward-auth
                        header_up X-Forwarded-Proto https
                }

                # 2. Add trailing slash so these never fall through to Immich
                redir /camera /camera/
                redir /live /live/
                redir /drive /drive/

                # 3. Shared folders (read-only browse)
                handle_path /camera/* {
                        root * /mnt/camera
                        file_server browse {
                                hide lost+found
                        }
                }
                handle_path /live/* {
                        root * /home/hpserver/Ramdisk/Camera_Recording
                        file_server browse
                }
                handle_path /drive/* {
                        root * /mnt/data
                        file_server browse {
                                hide immich_master_backup lost+found
                        }
                }

                # 4. Everything else -> Immich
                handle {
                        reverse_proxy 127.0.0.1:2283 {
                                header_up X-Forwarded-Proto https
                        }
                }
        }
}
```

### Listener `:8080` — monitoring dashboard

- Caddy binds this listener to `127.0.0.1`, not to every network interface.
- It compresses responses with gzip or zstd and proxies requests to the Gunicorn service at `127.0.0.1:5000`.
- Tailscale Funnel port `443` forwards to this listener.
- There is no `forward_auth` directive in this site block. Therefore the Caddy configuration shown here does not put Authelia in front of the dashboard. Confirm that the dashboard has its own authentication or is intentionally public before leaving this Funnel active.

### Listener `http://:9081` — file shares and Immich

- The explicit `http://` address means this is a local HTTP listener. `bind 127.0.0.1` prevents direct LAN binding; Funnel forwards to it from the same server.
- The external Funnel URL uses HTTPS. The local Funnel-to-Caddy target in the recorded command is HTTP over loopback.
- The entire request handling sequence is inside a `route` block. `route` preserves the written order, so the Authelia `forward_auth` check runs before redirects, file serving or the Immich proxy.
- The authentication endpoint is `http://127.0.0.1:9091/api/authz/forward-auth`. A successful 2xx response allows request handling to continue; a non-2xx response is returned to the client, normally as a login redirect or denial response.
- The configured `header_up X-Forwarded-Proto https` tells the authentication service and the Immich upstream that the original external request used HTTPS, even though the local proxy hop is HTTP.
- The `forward_auth` block does not define a `copy_headers` list. Do not assume that Authelia identity headers such as the authenticated username or groups are being passed to Immich by this configuration; the shown setup uses the authentication decision as the gate.

### Important meaning of `hide`

The `hide` options make the named paths unavailable through those specific Caddy file-server handlers. They are not a general filesystem access-control mechanism and they do not apply to the separate Tailscale Serve route on port `1000`. Do not rely on `hide` to protect sensitive data from the tailnet-only `/drive/` share. Keep sensitive files outside a shared root or apply filesystem and network access controls that actually prevent access.

## 4. Tailscale configuration and safe changes

The command notes in this repository configure the three public Funnel endpoints as follows:

```bash
sudo tailscale funnel --bg --https=443   http://127.0.0.1:8080  # monitoring dashboard
sudo tailscale funnel --bg --https=8443  http://127.0.0.1:9081  # Authelia-protected shares / Immich
sudo tailscale funnel --bg --https=10000 http://127.0.0.1:9091  # Authelia portal
```

The tailnet-only Serve rules are listed in [Tailnet-only share on port 1000](#tailnet-only-share-on-port-1000).

### Do not reset all Serve or Funnel configuration

**Never run `tailscale serve reset` or `tailscale funnel reset` as a routine troubleshooting step on this server.** A global reset can remove the existing handlers for the monitoring dashboard, Immich/file sharing and Authelia portal, not just the route currently being investigated.

The setup notes include this command before recreating the port-1000 directory handlers:

```bash
sudo tailscale serve --https=1000 off
```

That command clears the handlers on port `1000` before the three paths are added again. It is not a harmless status or refresh command. Use it only when deliberately rebuilding the port-1000 Serve configuration, and then re-add all three directory mappings. Do not use it to troubleshoot the public Funnel endpoints.

Before copying old commands, check the installed Tailscale version and its current CLI help. Tailscale changed the Serve/Funnel CLI in version 1.52; the configuration commands here are the syntax recorded for this server.

## 5. Filesystem access and mount requirements

Caddy runs as the `caddy` service account. The three share roots must be mounted (where applicable) and traversable/readable by that account.

The command notes record this ACL adjustment:

```bash
sudo setfacl -m u:caddy:x /home/hpserver
```

It grants the `caddy` user execute/traverse permission on `/home/hpserver`, allowing it to reach the RAM-disk path below that directory without granting directory listing permission on the home directory itself. This single ACL does **not** grant read access to every child directory or file. The target directories and their contents must separately provide the required read and directory-traverse permissions.

Check mounts and access before relying on the shares:

```bash
mountpoint -q /mnt/camera && echo "/mnt/camera is mounted" || echo "WARNING: /mnt/camera is not mounted"
mountpoint -q /mnt/data && echo "/mnt/data is mounted" || echo "WARNING: /mnt/data is not mounted"

sudo -u caddy ls -la /mnt/camera
sudo -u caddy ls -la /mnt/data
sudo -u caddy ls -la /home/hpserver/Ramdisk/Camera_Recording

namei -l /home/hpserver/Ramdisk/Camera_Recording
getfacl /home/hpserver
getfacl /home/hpserver/Ramdisk/Camera_Recording
```

A mount-point directory existing does not prove the backing disk is mounted. Check the mount before exposing a share, especially `/mnt/camera` and `/mnt/data`. Otherwise Caddy or Tailscale may see the underlying mount-point directory rather than the intended disk contents.

## 6. Validate and reload Caddy safely

First inspect the actual live file and make a backup before editing it:

```bash
sudo cp -a /etc/caddy/Caddyfile "/etc/caddy/Caddyfile.bak.$(date +%F-%H%M%S)"
sudoedit /etc/caddy/Caddyfile
```

Format and validate the file before reloading:

```bash
sudo caddy fmt --overwrite /etc/caddy/Caddyfile
sudo caddy validate --config /etc/caddy/Caddyfile
```

Only reload if validation succeeds:

```bash
sudo systemctl reload caddy
sudo systemctl status caddy --no-pager
sudo journalctl -u caddy -n 100 --no-pager
```

The repository's command notes record a successful `caddy validate` result for the Caddyfile at the time those notes were captured. That historical result does not prove the current live file is unchanged or that all upstream services and mounts are healthy.

## 7. Verification checklist

### Inspect Tailscale state

```bash
sudo tailscale funnel status
sudo tailscale serve status
```

Expected public Funnel targets:

- port `443` → `http://127.0.0.1:8080`
- port `8443` → `http://127.0.0.1:9081`
- port `10000` → `http://127.0.0.1:9091`

Expected tailnet-only Serve paths on port `1000`:

- `/camera/` → `/mnt/camera`
- `/live/` → `/home/hpserver/Ramdisk/Camera_Recording`
- `/drive/` → `/mnt/data`

### Check local upstream listeners

```bash
sudo ss -ltnp | grep -E ':(5000|8080|9081|9091|2283)\b'

curl -sS -I http://127.0.0.1:8080/
curl -sS -I http://127.0.0.1:9081/camera/
```

The response from port `9081` depends on the Authelia session and policy. An unauthenticated response may be a redirect or denial rather than a successful file listing; that is expected for the protected public path.

### Test the access boundaries

1. From a device connected to the tailnet, open `https://hpelitebook8460p.billfish-emperor.ts.net:1000/camera/`. It should reach the private Serve endpoint.
2. From a device that is **not** connected to the tailnet, confirm that the same port-1000 URL is not reachable.
3. Open `https://hpelitebook8460p.billfish-emperor.ts.net:8443/camera/` in a fresh browser session. It should pass through Authelia before showing the share.
4. Test `/live/` and `/drive/` in the same way. Verify that the hidden names are absent from the Caddy directory listings.
5. Test the Immich route through `:8443` and confirm that it also requires the Authelia check.
6. Test the monitoring dashboard on port `443` from a non-tailnet connection. Treat it as public unless its own application-level authentication is confirmed.
7. Check that `/drive/` on port `1000` does not expose data that should be hidden. The Caddy `hide` directives do not protect this route.

## 8. Troubleshooting

| Symptom | Checks |
|---|---|
| Funnel URL does not respond | Check `sudo tailscale funnel status`, Tailscale connectivity, the local target listener and the Caddy journal. Confirm the port is one of `443`, `8443` or `10000`. |
| Port `1000` does not respond | Check `sudo tailscale serve status`, confirm the client is on the tailnet, review tailnet access-control rules, and verify the directory targets exist. |
| Authelia login or redirect loop | Check that Authelia is healthy on `127.0.0.1:9091`, that port `10000` reaches the portal, and that the Authelia external URL/session-cookie and access-control settings match the hostname and HTTPS deployment. These Authelia settings are outside the Caddy `.conf` file. |
| Caddy returns `403` or cannot list a directory | Check each parent directory's execute/traverse permission and the target directory's read/execute permissions as the `caddy` user. Use `namei -l`, `getfacl` and `sudo -u caddy ls`. |
| A share is empty or shows unexpected content | Confirm the expected disk is mounted with `mountpoint -q`; verify that the mount is the intended filesystem and contains the expected folders. |
| Caddy fails to start or reload | Run `sudo caddy validate --config /etc/caddy/Caddyfile`, inspect `sudo journalctl -u caddy -n 100 --no-pager`, and check whether the ports are already in use. |
| A hidden folder is still visible | Determine which route is being used. Caddy `hide` rules apply to port `8443` only; the Tailscale Serve `/drive/` path on port `1000` exposes its configured root directly. |

## 9. What this guide does not verify

The repository's `.conf` file contains the Tailscale commands and a copy of the Caddyfile, but it does not include the full Authelia deployment/configuration. Therefore this guide does not claim to verify:

- which users or groups are allowed by Authelia;
- whether the policy requires one-factor or two-factor authentication for every resource;
- Authelia session-cookie domain, lifetime or same-site settings;
- the authentication settings built into the monitoring dashboard itself;
- the current live Caddyfile, Tailscale state, mount state or filesystem ACLs.

Check the actual Authelia configuration and live service state before treating the security review as complete. In particular, confirm whether the public monitoring dashboard on port `443` is intentionally unauthenticated.

## 10. References

Repository configuration and related notes:

- [`Tailscale serve and funnel with caddy.conf`](./Tailscale%20serve%20and%20funnel%20with%20caddy.conf) — source commands and the recorded Caddyfile.
- [`README.md`](./README.md) — server path conventions and the overview of remote-access ports.

Official documentation:

- [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve)
- [Tailscale Serve CLI](https://tailscale.com/docs/reference/tailscale-cli/serve)
- [Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel)
- [Tailscale Funnel CLI](https://tailscale.com/docs/reference/tailscale-cli/funnel)
- [Caddy `forward_auth`](https://caddyserver.com/docs/caddyfile/directives/forward_auth)
- [Caddy `handle_path`](https://caddyserver.com/docs/caddyfile/directives/handle_path)
- [Caddy `file_server`](https://caddyserver.com/docs/caddyfile/directives/file_server)
