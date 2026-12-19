#!/usr/bin/env bash
# Embeds: the SDK frames <instance>/show?id=…, which lands on /embed, and an
# unregistered site gets the placeholder (the domain check happens on its
# POST). webtor.io does not serve embeds, so this suite is the only thing that
# still exercises web-ui's embed path -- it must stay alive in the image.
#
# The embed examples play the torrent DEMO_MAGNET names. This image sets none,
# so on the shared container they are off. A second container gets a dummy
# magnet to keep their pages rendering: nothing plays it, the pages only name
# it.
#
# Read-only on the shared container, so it re-runs against a warm one.
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

# 1. /show -> /embed, keeping the query the SDK put there.
loc="$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' "$BASE_URL/show?id=smoke&mode=video")"
case "$loc" in
  "301 "*"/embed?id=smoke&mode=video") ;;
  *) fail "/show did not redirect to /embed (got '$loc')" ;;
esac

# 2. The placeholder: a play button, not the "not available" page that an
# instance with embedding off answers with.
body="$(curl -fsS "$BASE_URL/embed?id=smoke&mode=video")" || fail "GET /embed failed"
case "$body" in
  *'data-umami-event="play-embed"'*) ;;
  *) fail "GET /embed did not render the embed placeholder: $(printf '%s' "$body" | head -c 300)" ;;
esac

# 3. Other sites may frame /embed: no frame-ancestors on it (FRAME_ANCESTORS
# is unset here, and /embed is exempt from it anyway).
csp="$(curl -sS -o /dev/null -D - "$BASE_URL/embed?id=smoke&mode=video" | tr -d '\r' | grep -i '^content-security-policy:' || true)"
case "$csp" in
  *frame-ancestors*) fail "/embed refuses to be framed: $csp" ;;
esac

# 4. No DEMO_MAGNET: the examples are off, and web-ui says why at start.
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/embed/example")"
assert_eq "$code" "404" "/embed/example status without DEMO_MAGNET"
# Captured, not piped into grep -q: see csrf_from in lib.sh for what pipefail
# makes of that.
logs="$(docker compose -f "$TESTS_DIR/docker-compose.yml" -p "$COMPOSE_PROJECT" logs webtor 2>/dev/null)" \
  || fail "could not read the shared container's log"
case "$logs" in
  *'embed examples: off, DEMO_MAGNET is empty'*) ;;
  *) fail "web-ui did not say in its log why the embed examples are off" ;;
esac

# 5. With DEMO_MAGNET the examples are served and name it. One that needs a
# value this container does not set either (path: DEMO_FILE) stays off, and
# web-ui says so.
demo_hash=13579bdf02468ace13579bdf02468ace13579bdf
name=webtor-smoke-embed
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -e DEMO_MAGNET="magnet:?xt=urn:btih:$demo_hash" \
  "${WEBTOR_IMAGE:-ghcr.io/webtor-io/self-hosted:latest}" >/dev/null

demo_exec() {
  docker exec "$name" "$@"
}
wait_for 180 "second instance to boot" demo_exec curl -fsS -o /dev/null http://127.0.0.1:8080/

index="$(demo_exec curl -fsS http://127.0.0.1:8080/embed/example)" \
  || fail "GET /embed/example with DEMO_MAGNET failed"
case "$index" in
  *'href="/embed/example/basic"'*) ;;
  *) fail "/embed/example does not list the basic example: $(printf '%s' "$index" | head -c 300)" ;;
esac
basic="$(demo_exec curl -fsS http://127.0.0.1:8080/embed/example/basic)" \
  || fail "GET /embed/example/basic with DEMO_MAGNET failed"
case "$basic" in
  *"btih:$demo_hash"*) ;;
  *) fail "/embed/example/basic does not play DEMO_MAGNET: $(printf '%s' "$basic" | head -c 300)" ;;
esac
code="$(demo_exec curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/embed/example/path)"
assert_eq "$code" "404" "/embed/example/path status without DEMO_FILE"
demo_logs="$(docker logs "$name" 2>&1)" || fail "could not read the second container's log"
case "$demo_logs" in
  *'path (DEMO_FILE is empty)'*) ;;
  *) fail "web-ui did not say in its log why the path example is off" ;;
esac

echo "OK: embed path alive"
