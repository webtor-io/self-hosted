#!/usr/bin/env bash
# A web address in POST /resource (rest-api, magnet2torrent Probe).
#   1. The shared container has no LINKS: links are off, an address is parsed
#      as a torrent as before (400), and rest-api says so at startup.
#   2. With LINKS=true, rest-api's LINK_DOORS and LINK_MEDIA_DOORS are the host
#      of DOMAIN, and an explicit LINK_MEDIA_DOORS=off keeps media files off
#      (torrent links only). Two containers, since both are read at startup.
#
# Asked of rest-api itself (127.0.0.1:8096 inside the container) with an
# X-Token signed like web-ui signs it (HS256, API_SECRET, claim domain = host
# of DOMAIN), not through web-ui: the web-ui side of links is a separate
# change. An address that reaches Probe and is refused there as a private one
# (webseed is on the compose network) is the proof that the door let it in.
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

name=webtor-smoke-links
cleanup() {
  docker rm -f "$name" "$name-off" >/dev/null 2>&1 || true
}
trap cleanup EXIT

rest_post() { # <container-or-"shared"> <token-or-""> -- prints "<status> <body>"
  local c="$1" token="$2" args=(curl -sS -X POST -w ' %{http_code}' --data-binary 'http://webseed/')
  [ -z "$token" ] || args+=(-H "X-Token: $token")
  args+=(-H 'Content-Type: text/plain' http://127.0.0.1:8096/resource/)
  if [ "$c" = shared ]; then
    webtor_exec "${args[@]}" </dev/null
  else
    docker exec "$c" "${args[@]}" </dev/null
  fi
}
# split "<body> <status>" from rest_post
status_of() { printf '%s' "${1##* }"; }
body_of() { printf '%s' "${1% *}"; }
json_field() { printf '%s' "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$2"; }

# --- 1. off by default ---
out="$(rest_post shared "")" || fail "POST /resource/ on the shared container failed"
assert_eq "$(status_of "$out")" "400" "an address with links off ($(body_of "$out"))"
case "$(body_of "$out")" in *"failed to parse torrent"*) ;; *) fail "an address with links off is not parsed as a torrent: $(body_of "$out")" ;; esac
# A here-string, not a pipe: grep -q exits at the first match, and under
# pipefail the writer's EPIPE would turn a found line into a failure.
grep -q 'links: off, LINK_DOORS is empty' <<<"$(docker compose -f "$TESTS_DIR/docker-compose.yml" -p "$COMPOSE_PROJECT" logs webtor)" \
  || fail "no 'links: off, LINK_DOORS is empty' line in the log"

# --- 2. LINKS=true: the door is the host of DOMAIN ---
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" --network "${COMPOSE_PROJECT}_default" \
  -e LINKS=true -e DOMAIN=https://Media.Example.lan:8443 -p 18098:8080 "$WEBTOR_IMAGE" >/dev/null
BASE_URL=http://localhost:18098
rm -f "$_API_KEY_CACHE_FILE"

wait_for 240 "links instance to boot" curl -fsS -o /dev/null "$BASE_URL/"
x() { docker exec "$name" "$@" </dev/null; }
wait_for 60 "rest-api up" sh -c "docker exec $name /command/s6-svstat /run/service/rest-api | grep -q '^up'"
x sh -c 'pid=$(pgrep -o -f "/app/rest-api serve") && tr "\0" "\n" </proc/$pid/environ | grep -qx "LINK_DOORS=media.example.lan"' \
  || fail "LINK_DOORS is not the lower-case host of DOMAIN in rest-api's environment"
wait_for 30 "rest-api log line" sh -c "docker logs $name 2>&1 | grep -q 'links: on, LINK_DOORS=media.example.lan'"
x sh -c 'pid=$(pgrep -o -f "/app/rest-api serve") && tr "\0" "\n" </proc/$pid/environ | grep -qx "LINK_MEDIA_DOORS=media.example.lan"' \
  || fail "LINK_MEDIA_DOORS is not the lower-case host of DOMAIN in rest-api's environment"
wait_for 30 "rest-api link media line" sh -c "docker logs $name 2>&1 | grep -q 'link media: on, LINK_MEDIA_DOORS=media.example.lan'"

# An explicit LINK_MEDIA_DOORS=off keeps media files off while LINK_DOORS is still derived.
docker run -d --name "$name-off" --network "${COMPOSE_PROJECT}_default" \
  -e LINKS=true -e LINK_MEDIA_DOORS=off -e DOMAIN=https://Media.Example.lan:8443 "$WEBTOR_IMAGE" >/dev/null
wait_for 240 "links off instance rest-api" sh -c "docker exec $name-off /command/s6-svstat /run/service/rest-api | grep -q '^up'"
wait_for 60 "rest-api link media off line" sh -c "docker logs $name-off 2>&1 | grep -q 'link media: off, LINK_MEDIA_DOORS is empty'"
docker exec "$name-off" sh -c 'pid=$(pgrep -o -f "/app/rest-api serve") && tr "\0" "\n" </proc/$pid/environ | grep -qx "LINK_DOORS=media.example.lan"' </dev/null \
  || fail "LINK_DOORS was not derived next to LINK_MEDIA_DOORS=off"

# The secret is read into a variable and signed here; it is never printed.
secret="$(x sh -c '. /etc/webtor/secrets/api.env; printf %s "$API_SECRET"')" || fail "no API_SECRET in the container"
sign() { # <domain>
  SECRET="$secret" python3 -c '
import base64, hashlib, hmac, json, os, sys, time
b = lambda d: base64.urlsafe_b64encode(d).rstrip(b"=")
h = b(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
p = b(json.dumps({"domain": sys.argv[1], "exp": int(time.time()) + 600}).encode())
s = b(hmac.new(os.environ["SECRET"].encode(), h + b"." + p, hashlib.sha256).digest())
print((h + b"." + p + b"." + s).decode())' "$1"
}

out="$(rest_post "$name" "$(sign media.example.lan)")" || fail "POST /resource/ with the door's token failed"
assert_eq "$(status_of "$out")" "422" "an address through the door ($(body_of "$out"))"
assert_eq "$(json_field "$(body_of "$out")" code)" "link_local" "an address through the door: code"

out="$(rest_post "$name" "$(sign other.example.lan)")" || fail "POST /resource/ with another door's token failed"
assert_eq "$(status_of "$out")" "403" "an address through another door ($(body_of "$out"))"
assert_eq "$(json_field "$(body_of "$out")" code)" "link_door" "an address through another door: code"

echo "PASS: links"
