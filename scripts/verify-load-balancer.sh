#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

samples=$(mktemp)
api1_stopped=0
api1_removed=0
nginx_stopped=0
reservation_name=

cleanup() {
    rm -f "$samples"
    if [[ -n $reservation_name ]] && docker container inspect "$reservation_name" >/dev/null 2>&1; then
        if ! docker rm -f "$reservation_name" >/dev/null; then
            echo "Could not remove temporary IP reservation container" >&2
        fi
    fi
    if (( api1_removed )); then
        if ! docker compose up -d --no-deps api1 >/dev/null; then
            echo "Could not recreate api1 during cleanup" >&2
        fi
    elif (( api1_stopped )); then
        if ! docker compose start api1 >/dev/null; then
            echo "Could not restart api1 during cleanup" >&2
        fi
    fi
    if (( nginx_stopped )); then
        if ! docker compose start nginx >/dev/null; then
            echo "Could not restart nginx during cleanup" >&2
        fi
    fi
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

count_replica() {
    local replica=$1
    grep -cF "Hello from replica ${replica}" "$samples" || true
}

request() {
    curl --fail --silent --show-error --max-time 3 http://127.0.0.1:3000/
}

wait_for_api() {
    local replica=$1
    for _ in {1..30}; do
        if docker compose exec -T "$replica" node -e \
            "fetch('http://127.0.0.1:9000/health').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))" \
            >/dev/null 2>&1; then
            return
        fi
        sleep 1
    done
    fail "$replica did not become healthy"
}

record_degraded_response() {
    local response=$1
    printf '%s\n' "$response" >>"$samples"
    case "$response" in
        "Hello from replica api2"|"Hello from replica api3") ;;
        *) fail "unexpected response while api1 was stopped: $response" ;;
    esac
}

command -v curl >/dev/null 2>&1 || fail "curl is required"
docker compose version >/dev/null 2>&1 ||
    fail "Docker Compose v2 is required; install it before running this smoke test"

grep -Fq 'proxy_set_header X-Forwarded-For $remote_addr;' nginx.conf ||
    fail "Nginx must replace incoming X-Forwarded-For with the immediate client address"
if grep -Fq '$proxy_add_x_forwarded_for' nginx.conf; then
    fail "Nginx must not append an untrusted incoming X-Forwarded-For value"
fi

docker compose up --build -d

for replica in api1 api2 api3; do
    wait_for_api "$replica"
done

for _ in {1..30}; do
    if response=$(request 2>/dev/null); then
        break
    fi
    sleep 1
done
[[ ${response:-} == "Hello from replica "* ]] || fail "Nginx did not become ready"

: >"$samples"
for _ in {1..12}; do
    request >>"$samples"
    printf '\n' >>"$samples"
done
for replica in api1 api2 api3; do
    [[ $(count_replica "$replica") -eq 4 ]] ||
        fail "expected four round-robin responses from $replica; got $(count_replica "$replica")"
done
echo "PASS: round-robin distribution (4 responses per replica)"

nginx_stopped=1
api1_stopped=1
docker compose stop nginx api1
docker compose up -d --no-deps nginx
nginx_stopped=0

: >"$samples"
degraded_ready=0
for _ in {1..30}; do
    if response=$(request 2>/dev/null); then
        degraded_ready=1
        break
    fi
    sleep 1
done
(( degraded_ready )) || fail "Nginx did not start while api1 was stopped"
record_degraded_response "$response"
for _ in {1..7}; do
    response=$(request) || fail "request failed while api1 was stopped"
    record_degraded_response "$response"
done
[[ $(count_replica api2) -gt 0 && $(count_replica api3) -gt 0 ]] ||
    fail "both healthy replicas did not receive traffic while api1 was stopped"
echo "PASS: Nginx starts and serves traffic with api1 stopped"

docker compose start api1
api1_stopped=0
wait_for_api api1
recovered=0
for _ in {1..30}; do
    if response=$(request 2>/dev/null) && [[ $response == "Hello from replica api1" ]]; then
        recovered=1
        break
    fi
    sleep 1
done
(( recovered )) || fail "api1 did not receive traffic after recovery"
echo "PASS: traffic returns to api1 after recovery"

api1_id=$(docker compose ps -q api1)
nginx_id=$(docker compose ps -q nginx)
[[ -n $api1_id && -n $nginx_id ]] || fail "could not inspect running API/Nginx containers"
network_info=$(docker inspect -f \
    '{{range $name, $network := .NetworkSettings.Networks}}{{printf "%s %s" $name $network.IPAddress}}{{end}}' \
    "$api1_id")
read -r network_name old_ip <<<"$network_info"
[[ -n ${network_name:-} && -n ${old_ip:-} ]] || fail "could not determine api1 Docker network/IP"
nginx_image=$(docker inspect -f '{{.Image}}' "$nginx_id")
api1_stopped=1
docker compose stop api1
docker compose rm -f api1
api1_stopped=0
api1_removed=1
reservation_name="lb-ip-reservation-$$"
docker run --detach --rm --name "$reservation_name" --network "$network_name" \
    "$nginx_image" >/dev/null
reservation_ip=$(docker inspect -f \
    '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$reservation_name")
[[ -n $reservation_ip ]] || fail "temporary container did not receive a dynamic IP"

docker compose up -d --no-deps api1
api1_removed=0
new_api1_id=$(docker compose ps -q api1)
[[ -n $new_api1_id ]] || fail "could not inspect recreated api1 container"
new_ip=$(docker inspect -f \
    '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$new_api1_id")
[[ -n $new_ip ]] || fail "could not inspect recreated api1 IP"
[[ $new_ip != "$old_ip" ]] ||
    fail "could not arrange IP-change scenario: api1 reused $old_ip, so Nginx DNS behavior was not tested"
docker rm -f "$reservation_name" >/dev/null
reservation_name=
wait_for_api api1

recreated=0
for _ in {1..30}; do
    if response=$(request 2>/dev/null) && [[ $response == "Hello from replica api1" ]]; then
        recreated=1
        break
    fi
    sleep 1
done
(( recreated )) || fail "Nginx did not route to api1 after its IP changed from $old_ip to $new_ip"
echo "PASS: Nginx resolves api1 after IP change ($old_ip -> $new_ip)"
