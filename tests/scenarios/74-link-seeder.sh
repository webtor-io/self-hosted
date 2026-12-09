#!/usr/bin/env bash
# A link to a media file (link-seeder, the torrent-http-proxy edge for the link
# class), with the built-in S3 and no abuse-store. The source is the compose
# container `webseed` (a private address, hence LINK_SOURCES_ALLOW_PRIVATE).
# LINK_MEDIA_DOORS is not set: the door is derived from DOMAIN.
#   1. link-seeder is up, rest-api derived LINK_MEDIA_DOORS=localhost and
#      LINK_OWN_HOSTS=localhost.
#   2. POST /resource with the address -> an id of the link class.
#   3. The file is listed and its download url is /link/<id>/<name>.
#   4. A range and the whole file come back byte-exact.
#   5. The legacy path /<id>/<name> serves the same bytes.
#   6. The stats stream (?stats) frames the file: its length, one 4 MiB piece,
#      complete once read, and the source's host.
#   7. The log has no address of the source; rest-api and link-seeder say clips are off (no link-resolver in the image).
#   8. Vault copies of links are off in this image: Vault, rest-api and
#      web-ui say so at startup (README, "Links to media files"). The
#      VAULT_URL and VAULT_TORRENTS set below never reach rest-api, and its
#      log says they were dropped.
# Needs its own container: everything above is read at startup.
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

name=webtor-smoke-link-seeder
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" --network "${COMPOSE_PROJECT}_default" \
  -e DOMAIN=http://localhost:18104 -e LINKS=true -e LINK_SOURCES_ALLOW_PRIVATE=true \
  -e VAULT_URL=http://127.0.0.1:8100 -e VAULT_TORRENTS=true \
  -p 18104:8080 "$WEBTOR_IMAGE" >/dev/null
BASE_URL=http://localhost:18104
rm -f "$_API_KEY_CACHE_FILE"

wait_for 240 "link-seeder instance to boot" curl -fsS -o /dev/null "$BASE_URL/"
x() { docker exec "$name" "$@" </dev/null; }
wait_for 60 "link-seeder up" sh -c "docker exec $name /command/s6-svstat /run/service/link-seeder | grep -q '^up'"
x sh -c 'pid=$(pgrep -o -f "/app/rest-api serve") && tr "\0" "\n" </proc/$pid/environ | grep -qx "LINK_MEDIA_DOORS=localhost"' \
  || fail "LINK_MEDIA_DOORS is not derived from DOMAIN in rest-api's environment"
wait_for 30 "link media line" sh -c "docker logs $name 2>&1 | grep -q 'link media: on, LINK_MEDIA_DOORS=localhost'"
wait_for 30 "link own hosts line" sh -c "docker logs $name 2>&1 | grep -q 'link own hosts: localhost'"

fixture="$FIXTURE_DIR/content/webtor-smoke/video.mp4"
src='http://webseed/webtor-smoke/video.mp4'
json_get() { # <json> <python expression over d>
  printf '%s' "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"
}

resource="$(apiv1 POST /resource --data-binary "$src")" || fail "POST /resource with an address failed"
id="$(json_get "$resource" 'd["id"]')"
case "$id" in a71016d62482*) ;; *) fail "the resource id is not of the link class: $id" ;; esac

listing="$(apiv1 GET "/resource/$id/list?path=/")" || fail "listing the link failed"
file_id="$(printf '%s' "$listing" | python3 -c '
import json,sys
def walk(d):
    for i in d.get("items", []) or []:
        yield i
        yield from walk(i)
for i in walk(json.load(sys.stdin)):
    if i.get("name") == "video.mp4":
        print(i["id"]); break
else:
    sys.exit(1)')" || fail "video.mp4 is not in the listing: $listing"

export_json="$(apiv1 GET "/resource/$id/export/$file_id")" || fail "export failed"
url="$(json_get "$export_json" 'd["exports"]["download"]["url"]')"
case "$url" in */link/"$id"/video.mp4*) ;; *) fail "the download url does not carry /link/$id/video.mp4" ;; esac

size="$(wc -c <"$fixture" | tr -d ' ')"
hdr="$(mktemp)"; body="$(mktemp)"
trap 'rm -f "$hdr" "$body"; cleanup' EXIT
code="$(curl -sS -r 0-0 -D "$hdr" -o "$body" -w '%{http_code}' "$url")" || fail "range request failed"
assert_eq "$code" "206" "range status"
tr -d '\r' <"$hdr" | grep -qi "^content-range: bytes 0-0/$size\$" || fail "Content-Range is not bytes 0-0/$size: $(cat "$hdr")"
assert_eq "$(od -An -tx1 <"$body" | tr -d ' \n')" "$(head -c1 "$fixture" | od -An -tx1 | tr -d ' \n')" "first byte"

wait_for 180 "the whole file" curl -fsS -o "$body" "$url"
assert_eq "$(shasum -a 256 <"$body" | cut -d' ' -f1)" "$(shasum -a 256 <"$fixture" | cut -d' ' -f1)" "downloaded video.mp4 checksum"

# The stats stream the resource page draws its panel from: an SSE frame of the
# link (link-seeder answers ?stats itself, always 200). The file was read
# whole above, so its one piece is in the cache.
stats_url="$(json_get "$export_json" 'd["exports"]["torrent_client_stat"]["url"]')" || fail "no torrent_client_stat export: $export_json"
stats_frame() {
  # The stream never ends (a ping every 10 s): curl stops at --max-time with 28,
  # and a pipe into python would trip pipefail, hence the variable.
  local out
  out="$(curl -sS -N --max-time 3 "$stats_url" 2>/dev/null || true)"
  python3 -c '
import json,sys
size=int(sys.argv[1])
for line in sys.stdin:
    if line.startswith("data:"):
        f=json.loads(line[5:])
        p=f.get("pieces") or []
        ok=(f.get("total")==size and len(p)==1 and p[0].get("complete") is True
            and f.get("completed")==size and (f.get("source") or {}).get("host")=="webseed")
        print(json.dumps(f)); sys.exit(0 if ok else 1)
sys.exit(1)' "$size" <<<"$out"
}
wait_for 30 "a stats frame of the link with its piece complete" stats_frame

# Legacy form: the id straight after the host, no /link/.
legacy="${url/\/link\/$id\//\/$id\/}"
[ "$legacy" != "$url" ] || fail "could not build the legacy url from $url"
code="$(curl -sS -r 0-0 -o "$body" -w '%{http_code}' "$legacy")" || fail "legacy range request failed"
assert_eq "$code" "206" "legacy range status"
assert_eq "$(od -An -tx1 <"$body" | tr -d ' \n')" "$(head -c1 "$fixture" | od -An -tx1 | tr -d ' \n')" "legacy first byte"

logs="$(docker logs "$name" 2>&1 | grep -F '[link-seeder]')"
grep -q 'link deny hosts: off, LINK_DENY_HOSTS_FILE is not set' <<<"$logs" || fail "no 'link deny hosts: off' line in the link-seeder log"
grep -q 'clips: off, LINK_RESOLVER_LOCAL_SERVICE_HOST is not set' <<<"$logs" || fail "no 'clips: off' line in the link-seeder log"
grep -Eq 'clips: off, (LINK_RESOLVER_SERVICE_HOST|LINK_PLATFORMS_FILE) is not set' <<<"$(docker logs "$name" 2>&1 | grep -F '[rest-api]')" \
  || fail "no 'clips: off' line in the rest-api log"
x sh -c 'pid=$(pgrep -o -f "/app/rest-api serve") || exit 2; ! tr "\0" "\n" </proc/$pid/environ | grep -Eq "^VAULT_(URL|TORRENTS)="' \
  || fail "VAULT_URL or VAULT_TORRENTS reached rest-api's environment"
grep -q 'VAULT_URL and VAULT_TORRENTS are not supported in this image' <<<"$(docker logs "$name" 2>&1 | grep -F '[rest-api]')" \
  || fail "no line in the rest-api log that VAULT_URL and VAULT_TORRENTS were dropped"
wait_for 120 "vault mod off line" sh -c "docker logs $name 2>&1 | grep -F '[vault]' | grep -q 'vault mod: off, MOD_PORT is not set'"
grep -q 'vault copies: off, VAULT_URL is not set' <<<"$(docker logs "$name" 2>&1 | grep -F '[rest-api]')" \
  || fail "no 'vault copies: off' line in the rest-api log"
grep -q 'link vault: off, LINK_VAULT is not set' <<<"$(docker logs "$name" 2>&1 | grep -F '[web-ui]')" \
  || fail "no 'link vault: off' line in the web-ui log"
if grep -q 'webseed/webtor-smoke' <<<"$logs"; then fail "the source address is in the link-seeder log"; fi

echo "PASS: link-seeder"
