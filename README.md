# 🚪 caddy-front

A shared HTTPS front door for running **several Docker Compose projects on one small server** (a DigitalOcean
droplet, Hetzner, any Linux VPS), each in its own repo, without tangling their setups.

One Caddy container ([caddy-docker-proxy](https://github.com/lucaslorentz/caddy-docker-proxy)) owns port 443 and
every TLS certificate. Each project registers itself with **labels** on its own containers; this repo never changes
when a project is added or removed. A site that must stay up while its containers are down can instead be a
**static site**, a Caddyfile kept on the server (section 4).

```
internet ──443──▶ caddy-front (Caddy, automatic HTTPS for every site)
                    │  docker network "proxy"   (the only thing projects share)
                    ├──▶ app1.example.com        → project-1 web:80
                    └──▶ app2.example.com, <ip>  → project-2 app:3000
```

- **HTTPS only.** Nothing listens on port 80, so no plain HTTP is ever served.
- **Certificates come from Let's Encrypt** and renew automatically. They use the 6-day `shortlived` profile, which is the only profile Let's Encrypt issues **IP-address** certificates under, so `https://<server-ip>` works too. Validation runs over port 443 (TLS-ALPN).
- **`DEFAULT_SNI`.** When a browser connects by IP it sends no server name, so this tells Caddy which certificate to use.

## 1. Server setup (once)

Any x86_64 Linux server with a public IP works. 1 GB RAM plus swap is enough for a couple of small apps.
The commands below are for Ubuntu, run as root:

```bash
# Swap: a safety net for small servers
fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile \
  && echo '/swapfile none swap sw 0 0' >> /etc/fstab

# Firewall: SSH + HTTPS only
ufw allow OpenSSH && ufw allow 443/tcp && ufw allow 443/udp && ufw --force enable

# Docker (official install script)
curl -fsSL https://get.docker.com | sh
```

> Docker's published ports bypass `ufw`. Only this proxy should publish ports; projects must not.

## 2. Deploy the proxy

On your computer, in this repo:

```bash
cp .env.example .env                       # set VPS_TARGET=root@<server-ip>
ssh root@<server-ip> "mkdir -p caddy-front && echo DEFAULT_SNI=<server-ip> > caddy-front/.env"
make deploy                                 # copies docker-compose.yml and Caddyfile, pulls, starts, waits until healthy
make logs                                   # recent proxy logs
```

`make deploy -- root@<other-ip>` overrides the target. The proxy creates the shared `proxy` Docker network.

## 3. Add a project

1. **DNS:** add an `A` record for the hostname pointing at the server. On Cloudflare, use **DNS only** (grey cloud), because the proxy has to reach Let's Encrypt directly.
2. **Compose:** on the project's container that serves HTTP, join the `proxy` network and add labels. A separate VPS-only file works well, for example a `docker-compose.vps.yml` enabled with `COMPOSE_FILE=docker-compose.yml:docker-compose.vps.yml` in the server `.env`:

   ```yaml
   services:
     web:
       networks: [default, proxy]
       labels:
         caddy: app.example.com                # site address(es), comma-separated; may include the server IP
         caddy.reverse_proxy: "{{upstreams 80}}" # the container's internal HTTP port

   networks:
     proxy:
       external: true
   ```

3. **Deploy the project** (`docker compose up -d`). The proxy picks up the labels within seconds and gets the certificate by itself, so no proxy redeploy is needed.

Rules for projects:
- **Don't publish ports** (`ports:`). The proxy reaches containers over the `proxy` network.
- **Only the public-facing container joins `proxy`.** Keep databases on the project's default network.
- **Use unique service names across projects on the `proxy` network** (for example `web`, `app`, `blog`). Docker DNS resolves service names on every network a container is attached to.
- **Serve plain HTTP inside the container.** TLS terminates at the proxy.

## 4. Static sites (served while the project is down)

A site made from labels exists only while a container with those labels runs. When the container stops
(a crash, a manual restart, a deploy that replaces it), the proxy drops the site and its certificate, and the
TLS handshake fails (behind Cloudflare: a 525). For a site that must always complete TLS and answer with a clear
error page instead, write it as a **static site**: a Caddyfile on the server, in `~/caddy-front/sites/<name>.caddy`.
The base `Caddyfile` of this repo imports every `sites/*.caddy`, and caddy-docker-proxy adds the label sites to it.
The `sites/` folder stays on the server and is not in git, so a private project keeps its config private.

1. **Stable name:** give the container a network alias on `proxy`, unique on the server, and drop its `caddy*` labels:

   ```yaml
   services:
     web:
       networks:
         default:
         proxy:
           aliases: [app-web]
   ```

2. **Site file** (`sites/app.caddy`): `reverse_proxy` by that name. Docker DNS answers with every running container
   of the alias, and each try looks the name up again, so a second container during a deploy is used at once
   and a stopped one is gone. Prefix snippet names with the project, as all site files share one config:

   ```caddyfile
   app.example.com {
   	reverse_proxy app-web:80 {
   		# A down container: keep trying for 5 s (a restart fits), then the error page
   		lb_try_duration 5s
   		lb_try_interval 100ms
   		health_uri /healthz
   		health_interval 2s
   	}
   	handle_errors 502 503 504 {
   		header Cache-Control no-store
   		header Retry-After 30
   		header Content-Type "text/html; charset=utf-8"
   		respond "<!doctype html><title>Back soon</title><p>Back in a minute.</p>" 503
   	}
   }
   ```

3. **Apply it:** `make site FILE=app.caddy` (`scripts/site.sh`). It copies the file next to its place under a name
   the import ignores, has the Caddy of the proxy check it **together with the other site files**, then moves it
   into place and reloads the proxy (graceful, no downtime). Never edit or copy a `.caddy` file in `sites/` by
   hand: caddy-docker-proxy imports the whole folder as one block, so **one file that cannot load drops every
   static site at once**, at its next poll within 30 s (a syntax error, a half-written file, a host or snippet
   name another file has too, a missing certificate file). A project script that installs its site on the server
   follows the same steps as `scripts/site.sh`.

Notes:
- **A static site wins over labels.** When labels name a host that a site file also serves, caddy-docker-proxy drops
  the label block (`Removing invalid block: ambiguous site definition` in `make logs`) and serves the static site.
  So the move from labels is: start the containers with the alias next to the labelled ones, install the site
  file with `make site FILE=app.caddy FROM_LABELS=1`, then remove the labelled containers. While labels are still
  there, the reload is refused (the same host twice): with `FROM_LABELS=1` the file stays, and caddy-docker-proxy
  switches to it at its next poll, within 30 s. Without it, a refused reload puts the previous file back, so a file
  that names the host of another project's label site by mistake never takes that site over.
- **Health checks** probe the alias, which reaches one of its containers. Point `health_uri` at a check that
  fails only when the container cannot serve at all (a static `/healthz`), or one failing container marks the
  whole name down while the others could serve.
- **Trust.** Any container on `proxy` with the alias gets traffic of the site, as a container with its labels
  would: keep the `proxy` network to projects you trust, and aliases unique.
- **Certificates.** Without a `tls` line the site gets a Let's Encrypt certificate as usual. Files the site refers
  to (an Origin Certificate, for example) go in the `caddy_data` volume, mounted at `/data`. After replacing such
  a file, `make reload`: it forces a reload, as the config text itself did not change.
- **Remove a site:** delete its file on the server, then `make reload`.

## Notes

- **Pinned image.** A release tag pinned by digest (`2.13.1-alpine`). It must bundle Caddy 2.11.4 or later, the first version that can get IP-address certificates: check a new one with `docker run --rm --entrypoint caddy <image> version` before deploying it. The proxy holds the Docker socket, so keep it current: Dependabot (`.github/dependabot.yml`) opens a pull request each week a new release is out; merge it, then `make deploy`. A deploy recreates the proxy, so every site of the server is down for a few seconds: pick a quiet hour.
- **Never delete the `caddy_data` volume.** Re-issuing certificates is rate-limited, to 5 per week for the same IP or name set.
- **Debugging.** See the generated Caddyfile with `docker exec caddy-front-caddy-1 cat /config/caddy/Caddyfile.autosave` (static sites show there as the `import` line only), and the live config, static sites included, with `docker exec caddy-front-caddy-1 cat /config/caddy/autosave.json`.
- **Moving an existing Caddy setup here.** Copy its data volume into this one before the first start, so certificates aren't re-issued:
  ```bash
  docker volume create caddy-front_caddy_data
  docker run --rm -v <old>_caddy_data:/from -v caddy-front_caddy_data:/to alpine cp -a /from/. /to/
  ```

## License

MIT
