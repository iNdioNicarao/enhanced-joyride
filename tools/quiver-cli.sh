#!/usr/bin/env bash
# quiver-cli.sh - Developer API CLI helper for Enhanced Joyride for Mac on Quiver Launcher
#
# Resolves the API token automatically from:
#   1. $QUIVER_TOKEN environment variable (CI / GitHub Actions / manual override)
#   2. macOS Login Keychain service "quiver-launcher-api"
#
# Never hardcodes or prints the token.

set -euo pipefail

QUIVER_API_BASE="${QUIVER_API_BASE:-https://api.quiverlauncher.com/api/v1}"
QUIVER_APP_SLUG="${QUIVER_APP_SLUG:-grand-theft-auto-enhanced-joyride-for-mac}"
QUIVER_KEYCHAIN_SERVICE="${QUIVER_KEYCHAIN_SERVICE:-quiver-launcher-api}"
RAW_JSON=0

usage() {
    cat <<'EOF'
Usage: tools/quiver-cli.sh [options] <command> [args...]

Options:
  --slug <app-slug>     Override app slug (default: grand-theft-auto-enhanced-joyride-for-mac)
  --json                Print raw formatted JSON response
  -h, --help            Show this help

Commands:
  me                                     Show token account, scopes, and linked apps
  status                                 Show live catalog status, verified release, and save paths
  feedback [--poll]                      Read player compatibility/bug reports (--poll saves cursor)
  reviews                                Show public visible compatibility reports
  check <version_tag>                    Queue an immediate Quiver release scan for <version_tag>
  fix <report_id> <version_tag>          Mark a player problem report fixed in <version_tag>
  unfix <report_id>                      Remove the fixed mark from a player problem report
  release-notify <version_tag> [--notes-file <path>]
                                         Run 'check <version_tag>' and mark any 'quiver:<id>'
                                         report IDs found in release notes / $QUIVER_RELEASE_BODY
  submissions                            List your catalog submissions and review states
  precheck <repo_url> [kind] [game...]   Pre-check a repo before submitting (kind: port|tool|emulator|game)
  keychain-set                           Store or rotate the token in macOS Keychain safely

Environment:
  QUIVER_TOKEN              Overrides macOS Keychain lookup (used in GitHub Actions)
  QUIVER_APP_SLUG           Default catalog slug
  QUIVER_KEYCHAIN_SERVICE   macOS Keychain service name (default: quiver-launcher-api)
  QUIVER_RELEASE_BODY       Optional release body text scanned by 'release-notify'
EOF
}

resolve_token() {
    if [ -n "${QUIVER_TOKEN:-}" ]; then
        printf '%s' "$QUIVER_TOKEN"
        return 0
    fi
    if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
        local tok=""
        if [ -n "${USER:-}" ]; then
            tok="$(security find-generic-password -a "$USER" -s "$QUIVER_KEYCHAIN_SERVICE" -w 2>/dev/null || true)"
        fi
        if [ -z "$tok" ]; then
            tok="$(security find-generic-password -s "$QUIVER_KEYCHAIN_SERVICE" -w 2>/dev/null || true)"
        fi
        if [ -n "$tok" ]; then
            printf '%s' "$tok"
            return 0
        fi
    fi
    echo "Error: Quiver API token not found. Set QUIVER_TOKEN or run '$0 keychain-set' on macOS." >&2
    return 1
}

cursor_file_path() {
    if [ "$(uname -s)" = "Darwin" ]; then
        printf '%s/Library/Application Support/EnhancedJoyride/quiver-feedback-cursor.txt' "$HOME"
    else
        printf '%s/enhanced-joyride/quiver-feedback-cursor.txt' "${XDG_STATE_HOME:-$HOME/.local/state}"
    fi
}

# api_request <METHOD> <PATH> <AUTH:0|1> [JSON_BODY]
# Sets global API_STATUS and API_BODY.
API_STATUS=""
API_BODY=""
api_request() {
    local method="$1"
    local path="$2"
    local use_auth="$3"
    local body="${4:-}"
    local url="${QUIVER_API_BASE}${path}"
    local out=""
    local cfg=""

    if [ "$use_auth" = "1" ]; then
        local tok
        tok="$(resolve_token)" || return 1
        cfg="header = \"Authorization: Bearer ${tok}\""
    fi

    if [ -n "$body" ]; then
        if [ -n "$cfg" ]; then
            out="$(printf '%s\n' "$cfg" | curl -sS -K - -X "$method" \
                -H "Content-Type: application/json" \
                -H "Accept: application/json" \
                --data-raw "$body" \
                -w '\n%{http_code}' \
                "$url")"
        else
            out="$(curl -sS -X "$method" \
                -H "Content-Type: application/json" \
                -H "Accept: application/json" \
                --data-raw "$body" \
                -w '\n%{http_code}' \
                "$url")"
        fi
    else
        if [ -n "$cfg" ]; then
            out="$(printf '%s\n' "$cfg" | curl -sS -K - -X "$method" \
                -H "Accept: application/json" \
                -w '\n%{http_code}' \
                "$url")"
        else
            out="$(curl -sS -X "$method" \
                -H "Accept: application/json" \
                -w '\n%{http_code}' \
                "$url")"
        fi
    fi

    API_STATUS="${out##*$'\n'}"
    API_BODY="${out%$'\n'*}"
    if [ "$API_STATUS" = "$out" ]; then
        API_BODY=""
    fi

    case "$API_STATUS" in
        2??) return 0 ;;
        *)
            echo "HTTP ${API_STATUS} ${method} ${path}" >&2
            if [ -n "$API_BODY" ]; then
                printf '%s\n' "$API_BODY" | python3 -m json.tool >&2 2>/dev/null || printf '%s\n' "$API_BODY" >&2
            fi
            return 1
            ;;
    esac
}

print_json() {
    printf '%s\n' "$1" | python3 -m json.tool
}

cmd_me() {
    api_request GET "/me" 1
    if [ "$RAW_JSON" = "1" ]; then
        print_json "$API_BODY"
        return 0
    fi
    printf '%s' "$API_BODY" | python3 -c '
import sys, json
d = json.load(sys.stdin)
acc = d.get("account", {})
tok = d.get("token", {})
print("Account : {} ({}, id={})".format(acc.get("name"), acc.get("role"), acc.get("id")))
print("Token   : {} (qvr_{}...)".format(tok.get("name"), tok.get("prefix")))
print("Scopes  : {}".format(", ".join(tok.get("scopes", []))))
apps = d.get("developer", {}).get("apps", [])
if apps:
    print("Apps    :")
    for a in apps:
        st = "published" if a.get("published") else "draft"
        print("  - {} [{}] ({})".format(a.get("name"), st, a.get("slug")))
'
}

cmd_status() {
    local slug="$QUIVER_APP_SLUG"
    api_request GET "/apps/${slug}" 0
    local app_json="$API_BODY"
    api_request GET "/apps/${slug}/release-history?limit=5" 0
    local rel_json="$API_BODY"

    if [ "$RAW_JSON" = "1" ]; then
        python3 -c '
import sys, json
print(json.dumps({"app": json.loads(sys.argv[1]), "releases": json.loads(sys.argv[2])}, indent=2))
' "$app_json" "$rel_json"
        return 0
    fi

    python3 -c '
import sys, json
app = json.loads(sys.argv[1])
rels = json.loads(sys.argv[2])
entry = app.get("entry", {})
badges = app.get("developerBadges", {})
saves = entry.get("launcher", {}).get("saves", {}).get("locations", [])
app_name = entry.get("name") or entry.get("projectName") or "Enhanced Joyride for Mac"
dev_name = entry.get("developer", {}).get("name")
print("App          : {}".format(app_name))
print("Catalog ID   : {}".format(entry.get("catalogId")))
print("URL          : https://quiverlauncher.com/apps/{}".format(sys.argv[3]))
print("Developer    : {} (verified={})".format(dev_name, badges.get("verified")))
print("Live Release : {}".format(entry.get("lastReleaseVersion")))
print("Save Paths   : {} configured".format(len(saves)))
print("Discussions  : {}".format(app.get("discussionCount", 0)))
print("Recent Releases:")
for r in rels.get("items", []):
    ver = r.get("version")
    st = r.get("state")
    assets = ", ".join(a.get("filename", "") for a in r.get("assets", []))
    print("  - {} [{}] {}".format(ver, st, assets))
' "$app_json" "$rel_json" "$slug"
}

cmd_feedback() {
    local poll=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --poll) poll=1 ;;
            *) echo "Unknown feedback option: $1" >&2; return 2 ;;
        esac
        shift
    done

    local slug="$QUIVER_APP_SLUG"
    local cfile
    cfile="$(cursor_file_path)"
    local cursor=""
    if [ "$poll" = "1" ] && [ -f "$cfile" ]; then
        cursor="$(tr -d '\r\n' < "$cfile")"
    fi

    local all_items="[]"
    local next_cursor="$cursor"
    while :; do
        local qs=""
        if [ -n "$next_cursor" ]; then
            local enc
            enc="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$next_cursor")"
            qs="?cursor=${enc}"
        fi
        api_request GET "/developer/apps/${slug}/feedback${qs}" 1
        local page="$API_BODY"
        local meta
        meta="$(python3 -c '
import sys, json
cur = json.loads(sys.argv[1])
page = json.loads(sys.argv[2])
cur.extend(page.get("items", []))
print(json.dumps({
    "items": cur,
    "cursor": page.get("cursor"),
    "more": bool(page.get("more"))
}))
' "$all_items" "$page")"
        all_items="$(python3 -c 'import sys, json; print(json.dumps(json.loads(sys.argv[1])["items"]))' "$meta")"
        next_cursor="$(python3 -c 'import sys, json; c = json.loads(sys.argv[1])["cursor"]; print("" if c is None else c)' "$meta")"
        local more
        more="$(python3 -c 'import sys, json; print("1" if json.loads(sys.argv[1])["more"] else "0")' "$meta")"
        if [ "$more" != "1" ] || [ -z "$next_cursor" ]; then
            break
        fi
    done

    if [ "$poll" = "1" ] && [ -n "$next_cursor" ]; then
        mkdir -p "$(dirname "$cfile")"
        printf '%s\n' "$next_cursor" > "$cfile"
    fi

    if [ "$RAW_JSON" = "1" ]; then
        python3 -c '
import sys, json
print(json.dumps({"items": json.loads(sys.argv[1]), "cursor": sys.argv[2] or None}, indent=2))
' "$all_items" "$next_cursor"
        return 0
    fi

    python3 -c '
import sys, json
items = json.loads(sys.argv[1])
if not items:
    print("No player feedback reports found.")
    sys.exit(0)
print("Found {} feedback item(s):".format(len(items)))
for it in items:
    if it.get("removed"):
        print("  - [{}] (removed)".format(it.get("id")))
        continue
    rep = it.get("report") or it
    rid = it.get("id") or rep.get("id")
    ver = rep.get("version") or rep.get("appVersion") or "?"
    os_name = rep.get("os") or "?"
    rec = rep.get("recommended")
    kind = "runs well" if rec is True else ("problem" if rec is False else rep.get("kind", "report"))
    fixed = rep.get("fixed")
    fixed_str = " fixed={}".format(fixed.get("version")) if isinstance(fixed, dict) and fixed.get("version") else ""
    disp = " DISPUTED" if rep.get("disputed") else ""
    text = (rep.get("text") or rep.get("body") or rep.get("note") or "").strip().replace("\n", " ")
    print("  - [{}] ({}, {}, {}{}{}) {}".format(rid, kind, os_name, ver, fixed_str, disp, text))
' "$all_items"
}

cmd_reviews() {
    api_request GET "/apps/${QUIVER_APP_SLUG}/reviews" 0
    if [ "$RAW_JSON" = "1" ]; then
        print_json "$API_BODY"
        return 0
    fi
    printf '%s' "$API_BODY" | python3 -c '
import sys, json
d = json.load(sys.stdin)
items = d.get("items", []) if isinstance(d, dict) else d
if not items:
    print("No public reviews yet.")
    sys.exit(0)
for r in items:
    rid = r.get("id")
    author = r.get("author", {}).get("name") if isinstance(r.get("author"), dict) else r.get("author")
    ver = r.get("version") or "?"
    os_name = r.get("os") or "?"
    text = (r.get("text") or r.get("note") or "").strip().replace("\n", " ")
    print("  - [{}] {} ({}, {}): {}".format(rid, author or "player", os_name, ver, text))
'
}

cmd_check() {
    local version="${1:-}"
    if [ -z "$version" ]; then
        echo "Usage: $0 check <version_tag>" >&2
        return 2
    fi
    local payload
    payload="$(python3 -c 'import sys, json; print(json.dumps({"version": sys.argv[1]}))' "$version")"
    api_request POST "/apps/${QUIVER_APP_SLUG}/check" 0 "$payload"
    if [ "$RAW_JSON" = "1" ]; then
        print_json "$API_BODY"
        return 0
    fi
    printf '%s' "$API_BODY" | python3 -c '
import sys, json
d = json.load(sys.stdin)
st = d.get("status", "unknown")
ra = d.get("retryAfter")
extra = " (retryAfter={}s)".format(int(ra / 1000)) if isinstance(ra, (int, float)) else ""
print("Release check [{}]: {}{}".format(sys.argv[1], st, extra))
' "$version"
}

cmd_fix() {
    local rid="${1:-}"
    local version="${2:-}"
    if [ -z "$rid" ] || [ -z "$version" ]; then
        echo "Usage: $0 fix <report_id> <version_tag>" >&2
        return 2
    fi
    local payload
    payload="$(python3 -c 'import sys, json; print(json.dumps({"version": sys.argv[1]}))' "$version")"
    api_request POST "/developer/apps/${QUIVER_APP_SLUG}/feedback/${rid}/fixed" 1 "$payload"
    if [ "$RAW_JSON" = "1" ]; then
        print_json "$API_BODY"
        return 0
    fi
    printf '%s' "$API_BODY" | python3 -c '
import sys, json
d = json.load(sys.stdin)
rep = d.get("report", {})
fx = rep.get("fixed") or {}
print("Report {} marked fixed in {} (changed={})".format(rep.get("id"), fx.get("version"), d.get("changed")))
'
}

cmd_unfix() {
    local rid="${1:-}"
    if [ -z "$rid" ]; then
        echo "Usage: $0 unfix <report_id>" >&2
        return 2
    fi
    api_request DELETE "/developer/apps/${QUIVER_APP_SLUG}/feedback/${rid}/fixed" 1
    if [ "$RAW_JSON" = "1" ]; then
        print_json "$API_BODY"
        return 0
    fi
    printf '%s' "$API_BODY" | python3 -c '
import sys, json
d = json.load(sys.stdin)
rep = d.get("report", {})
print("Report {} unmarked (changed={})".format(rep.get("id"), d.get("changed")))
'
}

cmd_release_notify() {
    local version="${1:-}"
    if [ -z "$version" ]; then
        echo "Usage: $0 release-notify <version_tag> [--notes-file <path>]" >&2
        return 2
    fi
    shift
    local notes="${QUIVER_RELEASE_BODY:-}"
    while [ $# -gt 0 ]; do
        case "$1" in
            --notes-file)
                shift
                notes="$(cat "$1")"
                ;;
            *)
                echo "Unknown release-notify option: $1" >&2
                return 2
                ;;
        esac
        shift
    done

    cmd_check "$version"

    if [ -z "$notes" ]; then
        return 0
    fi

    local ids
    ids="$(python3 -c '
import sys, re
seen = []
for m in re.finditer(r"(?i)\bquiver:([A-Za-z0-9_-]{8,64})\b", sys.argv[1]):
    rid = m.group(1)
    if rid not in seen:
        seen.append(rid)
for rid in seen:
    print(rid)
' "$notes")"

    if [ -z "$ids" ]; then
        echo "No 'quiver:<report_id>' tags found in release notes."
        return 0
    fi

    while IFS= read -r rid; do
        [ -z "$rid" ] && continue
        if ! cmd_fix "$rid" "$version"; then
            echo "Warning: could not mark report $rid fixed yet (Quiver may still be indexing $version; re-run '$0 fix $rid $version' once indexed)." >&2
        fi
    done <<< "$ids"
}

cmd_submissions() {
    api_request GET "/developer/submissions" 1
    if [ "$RAW_JSON" = "1" ]; then
        print_json "$API_BODY"
        return 0
    fi
    printf '%s' "$API_BODY" | python3 -c '
import sys, json
d = json.load(sys.stdin)
items = d.get("items", [])
if not items:
    print("No submissions found.")
    sys.exit(0)
for s in items:
    print("  - {} [{}] slug={} repo={}".format(s.get("projectName"), s.get("status"), s.get("entrySlug"), s.get("repositoryUrl")))
'
}

cmd_precheck() {
    local repo="${1:-}"
    local kind="${2:-port}"
    if [ -z "$repo" ]; then
        echo "Usage: $0 precheck <repo_url> [port|tool|emulator|game] [game_name...]" >&2
        return 2
    fi
    shift
    if [ $# -gt 0 ]; then shift; fi
    local payload
    payload="$(python3 -c '
import sys, json
body = {"repositoryUrl": sys.argv[1], "kind": sys.argv[2]}
if len(sys.argv) > 3:
    body["gameNames"] = sys.argv[3:]
print(json.dumps(body))
' "$repo" "$kind" "$@")"
    api_request POST "/developer/submissions/precheck" 1 "$payload"
    print_json "$API_BODY"
}

cmd_keychain_set() {
    if [ "$(uname -s)" != "Darwin" ]; then
        echo "Error: keychain-set is only available on macOS." >&2
        return 1
    fi
    local tok=""
    read -rsp "Paste Quiver API token (qvr_...): " tok
    echo ""
    if [ -z "$tok" ]; then
        echo "Aborted: empty token." >&2
        return 1
    fi
    security add-generic-password -U \
        -a "${USER:-$(id -un)}" \
        -s "$QUIVER_KEYCHAIN_SERVICE" \
        -l "Quiver Launcher Developer API Token (Enhanced Joyride)" \
        -w "$tok"
    echo "Saved token (prefix ${tok:0:8}...) to macOS Keychain service '${QUIVER_KEYCHAIN_SERVICE}'."
}

# Parse global options before/around command
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --json)
            RAW_JSON=1
            ;;
        --slug)
            shift
            QUIVER_APP_SLUG="${1:?Missing value for --slug}"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            ARGS+=("$1")
            ;;
    esac
    shift
done

if [ "${#ARGS[@]}" -eq 0 ]; then
    usage
    exit 0
fi

CMD="${ARGS[0]}"
REST=()
if [ "${#ARGS[@]}" -gt 1 ]; then
    REST=("${ARGS[@]:1}")
fi

case "$CMD" in
    me)             cmd_me ;;
    status)         cmd_status ;;
    feedback)       cmd_feedback "${REST[@]+"${REST[@]}"}" ;;
    reviews)        cmd_reviews ;;
    check)          cmd_check "${REST[@]+"${REST[@]}"}" ;;
    fix)            cmd_fix "${REST[@]+"${REST[@]}"}" ;;
    unfix)          cmd_unfix "${REST[@]+"${REST[@]}"}" ;;
    release-notify) cmd_release_notify "${REST[@]+"${REST[@]}"}" ;;
    submissions)    cmd_submissions ;;
    precheck)       cmd_precheck "${REST[@]+"${REST[@]}"}" ;;
    keychain-set)   cmd_keychain_set ;;
    help)           usage ;;
    *)
        echo "Unknown command: $CMD" >&2
        usage >&2
        exit 2
        ;;
esac
