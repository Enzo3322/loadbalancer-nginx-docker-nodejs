# Nginx Load Balancer Demo

A small, local demonstration of Nginx distributing HTTP requests across three
Node.js replicas with Docker Compose. The public endpoint remains
`http://localhost:3000/`; the API replicas are not published directly.

## Architecture

```text
host :3000 -> Nginx :80 -> api1/api2/api3 :9000
                     \____ isolated Docker bridge network (backend)
```

Compose publishes only Nginx's port. Nginx and the APIs share an internal
Docker bridge network, which has no external route. Each API has a `/health`
readiness check, runs as the unprivileged `node` user, and returns its replica
name at `/`. Nginx starts after the API containers have been started, but does
not wait for every health check to pass.

## Decisions and behavior

- Nginx uses its default round-robin upstream algorithm. It is suitable for
  this demo's identical, stateless replicas; it is not session-aware.
- The Docker embedded DNS resolver is queried every five seconds. The
  `resolve` upstream option lets Nginx follow container IP changes after
  recreation. This requires Nginx 1.27.3 or newer; Compose uses the
  `nginx:1.28-alpine` image line, which supports this option. The tag can still
  move between patch releases; pin an exact digest for reproducible production
  deployments.
- Passive failure handling marks a peer unavailable after two failed attempts
  within five seconds. A failed request can be sent to another peer, and the
  peer is eligible again after its failure window. This is not active
  monitoring; if every peer is unavailable, clients receive an error (normally
  `502`).
- Connection, request-send, and response-read timeouts are 2, 30, and 30
  seconds. They limit hangs; tune them for the real service's workload.
- Nginx forwards `Host`, the immediate client address, and the original
  protocol. It **replaces** incoming `X-Forwarded-For` rather than trusting or
  appending it, because this demo has no configured trusted proxy. If deployed
  behind a trusted proxy, explicitly configure trusted addresses before
  preserving a forwarded chain.
- Retries are limited to transport errors and upstream `502`, `503`, or `504`
  responses, with at most three tries. The `non_idempotent` option is not
  enabled: Nginx does not retry a non-idempotent request after it has been
  sent upstream. Applications still need idempotency controls for operations
  whose outcome is uncertain after a network failure.
- The Nginx image tag can move between patch releases, so this is not a
  reproducible production image pin. For production, select and maintain an
  explicit Nginx version/digest, review its support for dynamic upstream DNS,
  and add deployment-specific TLS, resource limits, monitoring, and
  trusted-proxy settings.

## Run locally

Requirements: Docker Engine with Docker Compose v2, `curl`, and Bash. No npm
dependencies are required; Docker may download the referenced container
images on the first run.

```sh
docker compose up --build -d
curl http://localhost:3000/
docker compose logs -f nginx api1 api2 api3
docker compose down
```

To run the reproducible local smoke checks (the script starts/rebuilds the
Compose stack and leaves it running):

```sh
./scripts/verify-load-balancer.sh
```

The script waits for all replicas before checking round-robin distribution,
then starts Nginx while one replica is stopped and validates every response
through the remaining replicas. It checks recovery, then starts a temporary
container on the same isolated network with a dynamically allocated address
before recreating api1. It verifies the actual new api1 IP differs from the
old one and that Nginx routes to it; no fixed subnet or static-IP configuration
is needed. It also checks the configured
`X-Forwarded-For` overwrite rule. These are local Docker tests only; they do
not change host firewall/routing or deploy anything.

## Limits

The demo has no TLS, authentication, rate limiting, sticky sessions, active
health probes from Nginx, or persistent application state. The published
`3000:80` mapping binds to all host interfaces (`0.0.0.0`) by default.
`localhost` is only the address used to access it locally; it does not limit
the binding. To restrict access to the host, use `127.0.0.1:3000:80`. The
internal bridge isolates only container-to-external networking, not the
published Nginx port. The Nginx tag tracks a patch-release line rather than a
fixed digest, and Docker's network implementation is environment-dependent.
