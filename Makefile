SHELL := /bin/bash

.PHONY: deploy logs site reload

# Deploy the proxy to the server (VPS_TARGET from .env; override: make deploy -- root@<ip> [remote-dir])
DEPLOY_ARGS := $(wordlist 2,$(words $(MAKECMDGOALS)),$(MAKECMDGOALS))

deploy:
	@chmod +x ./scripts/deploy.sh
	./scripts/deploy.sh $(DEPLOY_ARGS)

# Show the proxy's recent logs on the server
logs:
	ssh "$$(sed -n 's/^VPS_TARGET=//p' .env)" "cd caddy-front && docker compose logs --tail 50"

# Install or update a static site, checked first with the other site files (see the script).
# FROM_LABELS=1 when the file replaces a label site of the same project
site:
	@test -n "$(FILE)" || { echo "Usage: make site FILE=path/to/app.caddy"; exit 1; }
	./scripts/site.sh $(if $(filter 1,$(FROM_LABELS)),--from-labels) "$(FILE)"

# Reload the proxy without downtime, also when its config text is unchanged (a replaced
# certificate file of a static site). A config that does not load is refused for this
# reload, but caddy-docker-proxy then drops the failing block at its next poll: install
# site files with `make site`, never by hand
reload:
	ssh "$$(sed -n 's/^VPS_TARGET=//p' .env)" "docker exec caddy-front-caddy-1 \
	  caddy reload --force --config /config/caddy/Caddyfile.autosave --adapter caddyfile"

# Turn trailing CLI arguments passed to deploy into dummy rules
ifneq ($(filter deploy,$(firstword $(MAKECMDGOALS))),)
  $(eval $(DEPLOY_ARGS):;@:)
endif
