#!/usr/bin/env bash
# minor-docker-update.sh - Docker base image MINOR / PATCH update across the repositories in config/repositories.csv.
#
# Stays inside the current release line and keeps the tag's precision and variant:
#   node:20.11.0-alpine   -> node:20.<newest>.<newest>-alpine
#   python:3.11.4-slim    -> python:3.11.<newest>-slim          (python/golang/php/ruby/mysql/ubuntu lines are X.Y)
#   node:20-alpine3.20    -> node:20-alpine<newest>             (Alpine release may move forward, ALLOW_VARIANT_UPGRADE)
#   node:20-alpine        -> SKIPPED: floating tag already tracks the newest 20.x
#
# Single self-contained script (run by the Jenkinsfile next to it). Steps per repository:
#   clone -> discover Dockerfiles -> query registries (authenticated Docker Hub, OCI) -> select tag -> update ->
#   validate (rollback on failure) -> ONE branch + ONE PR (GitHub / Bitbucket Cloud) -> POC e-mail (Azure SMTP)
#   -> Vulnerability-Reports/<repo>/*.txt ; after all repositories: consolidated TXT + Excel + zip -> ONE team e-mail.
#
#   bash minor-docker-update.sh 2>&1 | tee docker-image-update.log
#
# Needs: bash 4.3+, git, curl, jq, awk, sed, base64, python3 + openpyxl. All settings are environment variables
# (DOCKERHUB_USERNAME/PAT, REPO_GITHUB_TOKEN, BITBUCKET_USER/PASSWORD, GIT_USERNAME/EMAIL, FEATURE_BRANCH, BRANCH_NAME,
# SMTP_*, MAIL_TO/CC, TEST_MODE, DRY_RUN ... - see the SETTINGS section).
# Exit codes: 0 ok | 1 finished with failures (reports still written) | 2 setup / global prerequisite error
set -uo pipefail

UPDATE_TYPE=minor_patch
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ================================================================== SETTINGS (environment variables)
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/config/repositories.csv}"   # ONE file: repositories + their POC (see read_csv)
REPOS_DIR="${REPOS_DIR:-$SCRIPT_DIR/repos}"
REPORT_ROOT="${REPORT_ROOT:-${WORKSPACE:-$SCRIPT_DIR}/Vulnerability-Reports}"

DRY_RUN="${DRY_RUN:-false}"                 # true = report only, Dockerfiles never modified (no PR, no POC mail)
PUSH_CHANGES="${PUSH_CHANGES:-false}"        # false = commit on the local feature branch only: no push, no PR, no POC mail
CREATE_PR="${CREATE_PR:-true}"              # false = commit + push the feature branch only
TEST_MODE="${TEST_MODE:-false}"             # true = no push, no PR, no e-mail (e-mails are written to the outbox as .eml)
SEND_POC_EMAIL="${SEND_POC_EMAIL:-false}"
SEND_TEAM_EMAIL="${SEND_TEAM_EMAIL:-false}"
REPOSITORIES="${REPOSITORIES:-}"            # optional comma separated Repo_Name filter
BRANCH_PRIORITY="${BRANCH_PRIORITY:-dev main master}"     # used only when TARGET_BRANCH/BRANCH_NAME is empty (then: default branch)
TARGET_BRANCH="${TARGET_BRANCH:-${BRANCH_NAME:-}}"   # SOURCE branch(es), e.g. "dev,main,master": the first one that EXISTS in the
                                                     # repo is cloned, updated and is where the PR merges into. TARGET_BRANCH wins over BRANCH_NAME
                                                     # (Jenkins multibranch sets BRANCH_NAME itself)
MAX_DEPTH="${MAX_DEPTH:-10}"                # Dockerfile search depth below the repository root
MAX_TAG_PAGES="${MAX_TAG_PAGES:-20}"        # registry pages (100 tags each) read per image
DOCKER_CHECK="${DOCKER_CHECK:-false}"       # true = also `docker buildx build --check` each modified Dockerfile
CUSTOM_VALIDATE_CMD="${CUSTOM_VALIDATE_CMD:-}"   # optional extra check, run as: bash -c "$CMD" _ <dockerfile>; non-zero = rollback
ALLOW_VARIANT_UPGRADE="${ALLOW_VARIANT_UPGRADE:-true}"   # alpine3.22 -> alpine3.25 allowed (never alpine -> alpine3.x)
DEBUG="${DEBUG:-false}"
REQUIRE_EXCEL="${REQUIRE_EXCEL:-true}"      # false = skip the Excel report when python3/openpyxl are missing

GIT_USERNAME="${GIT_USERNAME:-${GIT_AUTHOR_NAME:-DevOps Automation}}"
GIT_EMAIL="${GIT_EMAIL:-${GIT_AUTHOR_EMAIL:-devops-automation@users.noreply.github.com}}"
GITHUB_API_URL="${GITHUB_API_URL:-}"        # empty = https://api.github.com (github.com) or https://<host>/api/v3 (GHE)
BITBUCKET_API_URL="${BITBUCKET_API_URL:-https://api.bitbucket.org/2.0}"
BITBUCKET_GIT_USER="${BITBUCKET_GIT_USER:-x-bitbucket-api-token-auth}"   # static git user for Bitbucket API tokens

DOCKERHUB_API_URL="${DOCKERHUB_API_URL:-https://hub.docker.com}"
DOCKERHUB_ALLOW_ANONYMOUS="${DOCKERHUB_ALLOW_ANONYMOUS:-false}"   # local experiments only
NODE_DIST_INDEX_URL="${NODE_DIST_INDEX_URL:-https://nodejs.org/dist/index.json}"
NODE_LTS_MAJORS="${NODE_LTS_MAJORS:-}"      # optional override, e.g. "20 22 24 26"

SMTP_HOST="${SMTP_HOST:-smtp.azurecomm.net}"
SMTP_PORT="${SMTP_PORT:-587}"
SMTP_TIMEOUT="${SMTP_TIMEOUT:-60}"
SMTP_CACERT="${SMTP_CACERT:-}"              # optional CA bundle (corporate TLS inspection / tests)
MAIL_TO="${MAIL_TO:-}"
MAIL_CC="${MAIL_CC:-}"

SCRIPT_TYPE="MINOR/PATCH"; UPDATE_LABEL="Minor/Patch"; REPORT_PREFIX="Docker-Minor-Patch-Update-Report"
PR_TITLE="${PR_TITLE:-Security Fix: Automated Docker Base Image Minor/Patch Updates}"
FEATURE_BRANCH="${FEATURE_BRANCH:-dockerfile-auto-patch}"   # new branch holding the changes (PR from this branch)

SEP=$'\037'
RUN_DATE="$(date -u +%Y-%m-%d)"
RUN_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ================================================================== small helpers
is_true() { case "${1,,}" in true|1|yes|y) return 0 ;; *) return 1 ;; esac; }
log() { printf '%s | %-5s | %s\n' "$(date '+%F %T')" "$1" "$2" >&2; }
dbg() { is_true "$DEBUG" && log DEBUG "$1"; return 0; }
safe_name() { printf '%s' "$1" | sed 's/[^A-Za-z0-9._-]/_/g'; }
inc() { printf -v "$1" '%d' "$(( ${!1:-0} + ${2:-1} ))"; }   # set -e safe counter increment
one_line() { printf '%s' "$1" | tr '\r\n\037\t' '    ' | sed -E 's/ +/ /g; s/^ //; s/ $//'; }
cfg_quote() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '"%s"' "$s"; }   # value for a curl --config file
EMAIL_RE='^[A-Za-z0-9._%+'"'"'-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$'
parse_emails() {   # parse_emails "a@x.com; b@y.com,c" ARRAY -> valid addresses (deduplicated) into ARRAY; invalid ones in $BAD_EMAILS
    local -n _out="$2"; local part seen=" "; _out=(); BAD_EMAILS=""
    for part in $(printf '%s' "$1" | tr ',;' '  '); do
        part="${part#<}"; part="${part%>}"
        [[ -z "$part" ]] && continue
        if [[ "$part" =~ $EMAIL_RE ]]; then
            [[ "$seen" == *" ${part,,} "* ]] && continue
            seen+="${part,,} "; _out+=("$part")
        else BAD_EMAILS+="${BAD_EMAILS:+, }$part"; fi
    done
}

# ================================================================== dependencies and setup
check_dependencies() {
    local c missing=""
    for c in git curl jq awk sed base64 mktemp sort find cksum; do command -v "$c" >/dev/null 2>&1 || missing+=" $c"; done
    [[ -z "$missing" ]] || { log ERROR "missing required command(s):$missing"; exit 2; }
    ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3))) || { log ERROR "bash 4.3+ required (found $BASH_VERSION)"; exit 2; }
    PYTHON=""
    for c in python3 python; do
        if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys; sys.exit(0 if sys.version_info[0] == 3 else 1)' >/dev/null 2>&1; then PYTHON="$c"; break; fi
    done
    EXCEL_OK=0
    if [[ -n "$PYTHON" ]] && "$PYTHON" -c 'import openpyxl' >/dev/null 2>&1; then EXCEL_OK=1
    elif is_true "$REQUIRE_EXCEL"; then
        log ERROR "python3 with openpyxl is required for the Excel report (pip install openpyxl) - or set REQUIRE_EXCEL=false"; exit 2
    else log WARN "python3/openpyxl not available - Excel report and report zip will be skipped"; fi
    [[ -f "$CONFIG_FILE" ]] || { log ERROR "repository config not found: $CONFIG_FILE"; exit 2; }
    if ! is_true "$DRY_RUN" && ! is_true "$TEST_MODE"; then
        if is_true "$SEND_POC_EMAIL" || { is_true "$SEND_TEAM_EMAIL" && [[ -n "$MAIL_TO" ]]; }; then
            [[ -n "${SMTP_USERNAME:-}" && -n "${SMTP_PASSWORD:-}" && -n "${SMTP_FROM:-}" ]] \
                || log WARN "SMTP_USERNAME / SMTP_PASSWORD / SMTP_FROM not all set - e-mails will be recorded as FAILED"
        fi
    fi
}

setup_run() {
    mkdir -p "$REPOS_DIR" "$REPORT_ROOT" || { log ERROR "cannot create $REPOS_DIR or $REPORT_ROOT"; exit 2; }
    WORK="$(mktemp -d)" || { log ERROR "mktemp failed"; exit 2; }
    chmod 700 "$WORK"
    trap 'rm -rf "$WORK"' EXIT
    RUN_DIR="$WORK/run"; mkdir -p "$RUN_DIR"
    OUTBOX="$REPORT_ROOT/outbox-$RUN_DATE"      # TEST_MODE e-mail previews
    IMAGES_TSV="$RUN_DIR/images.tsv"; REPOS_TSV="$RUN_DIR/repos.tsv"; FAILURES_TXT="$RUN_DIR/failures.txt"
    : >"$IMAGES_TSV"; : >"$REPOS_TSV"; : >"$FAILURES_TXT"
    CONSOLIDATED_TXT="$REPORT_ROOT/$REPORT_PREFIX-$RUN_DATE.txt"
    CONSOLIDATED_XLSX="$REPORT_ROOT/$REPORT_PREFIX-$RUN_DATE.xlsx"
    REPORTS_ZIP="$REPORT_ROOT/Dockerfile-update-vulnerability-Reports-$RUN_DATE.zip"   # all TXT reports, one attachment
}

init_counters() {
    TOTAL_REPOS_PROCESSED=0 TOTAL_REPOS_WITH_UPDATES=0 TOTAL_REPOS_WITHOUT_UPDATES=0 TOTAL_REPOS_FAILED=0
    TOTAL_DOCKERFILES_DISCOVERED=0 TOTAL_DOCKERFILES_UPDATED=0 TOTAL_DOCKERFILES_SKIPPED=0 TOTAL_DOCKERFILES_FAILED=0
    TOTAL_IMAGES_PROCESSED=0 TOTAL_IMAGES_UPDATED=0 TOTAL_IMAGES_SKIPPED=0 TOTAL_IMAGES_FAILED=0 TOTAL_ROLLBACKS=0
    REGISTRY_CACHE_HITS=0 REGISTRY_CACHE_MISSES=0
    TOTAL_PRS_CREATED=0 TOTAL_PRS_EXISTING=0 TOTAL_PRS_FAILED=0 TOTAL_PRS_NOT_REQUIRED=0
    TOTAL_POC_EMAILS_SENT=0 TOTAL_POC_EMAILS_FAILED=0 TOTAL_POC_EMAILS_PENDING=0
    TOTAL_TEAM_EMAILS_SENT=0 TOTAL_TEAM_EMAILS_FAILED=0
    TOTAL_REPORT_FAILURES=0
    TEAM_EMAIL_STATUS="NOT REQUIRED"; TEAM_EMAIL_DETAILS=""
}

# ================================================================== config (repositories.csv: repositories + POC)
CSV_AWK_FUNCS='
    function split_csv(line, out,   n, i, c, inq, cur) {
        n = 0; cur = ""; inq = 0
        for (i = 1; i <= length(line); i++) {
            c = substr(line, i, 1)
            if (inq) { if (c == "\"") { if (substr(line, i + 1, 1) == "\"") { cur = cur "\""; i++ } else inq = 0 } else cur = cur c }
            else if (c == "\"") inq = 1
            else if (c == ",") { out[++n] = cur; cur = "" }
            else cur = cur c
        }
        out[++n] = cur; return n
    }
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }'

# read_csv FILE -> Repo_Name US Repo_Link US POC_Name US POC_Email US Token_Name
# config/repositories.csv (columns found by header name, any order, case-insensitive):
#   Repo_Name,Repo_Link,POC_Name,POC_Email,Token_Name
#   POC_Email may hold several addresses separated by ';'. Token_Name is optional (env var name of a per-repo GitHub token).
#   Older headers POC / Email are accepted as POC_Name / POC_Email.
read_csv() {
    LC_ALL=C awk "$CSV_AWK_FUNCS"'
    function col(a, b) { return (a in idx) ? trim(f[idx[a]]) : ((b in idx) ? trim(f[idx[b]]) : "") }
    { sub(/\r$/, ""); if (NR == 1) sub(/^\357\273\277/, "") }
    /^[ \t]*$/ || /^[ \t]*#/ { next }
    !hdr { n = split_csv($0, h); for (i = 1; i <= n; i++) idx[tolower(trim(h[i]))] = i; hdr = 1; next }
    { delete f; split_csv($0, f)
      printf "%s\037%s\037%s\037%s\037%s\n", col("repo_name"), col("repo_link"), col("poc_name", "poc"), col("poc_email", "email"), col("token_name") }' "$1"
}

selected() {   # selected NAME -> true when no filter or NAME is in REPOSITORIES
    [[ -z "${REPOSITORIES// /}" ]] && return 0
    local n="${1,,}" x; local IFS=,
    for x in $REPOSITORIES; do x="${x#"${x%%[![:space:]]*}"}"; x="${x%"${x##*[![:space:]]}"}"; [[ "${x,,}" == "$n" ]] && return 0; done
    return 1
}

# ================================================================== git
# git_run AUTH_B64 LINK args... : git with "Authorization: Basic AUTH_B64" sent for that host only (never in argv or URL)
git_run() {
    local auth="$1" link="$2"; shift 2
    if [[ -n "$auth" && "$link" =~ ^(https?)://([^/@]+@)?([^/]+)/ ]]; then
        ( export GIT_CONFIG_COUNT=1 GIT_TERMINAL_PROMPT=0
          export "GIT_CONFIG_KEY_0=http.${BASH_REMATCH[1]}://${BASH_REMATCH[3]}/.extraheader"
          export "GIT_CONFIG_VALUE_0=Authorization: Basic $auth"
          git "$@" </dev/null )
    else
        GIT_TERMINAL_PROMPT=0 git "$@" </dev/null
    fi
}
basic_b64() { printf '%s:%s' "$1" "$2" | base64 | tr -d '\n'; }

git_error() {  # git_error STDERR_FILE -> short human reason
    local e; e="$(tr '\n' ' ' <"$1" | sed -E 's#(https?://)[^/@ ]+@#\1#g' | cut -c1-200)"
    case "${e,,}" in
        *"authentication failed"*|*"could not read username"*|*"invalid username or password"*|*"403"*|*"410"*) echo "authentication failed - check the token / its repository access" ;;
        *"not found"*|*"does not exist"*|*"not a git repository"*|*"404"*) echo "repository not found (or the credentials cannot see it)" ;;
        *"could not resolve"*|*"timed out"*|*"unable to access"*) echo "network error: $e" ;;
        *"rejected"*|*"non-fast-forward"*|*"stale info"*) echo "push rejected: $e" ;;
        *) echo "git error: $e" ;;
    esac
}

# detect_git_provider URL -> sets GP_KIND (github|bitbucket|unknown) GP_HOST GP_OWNER GP_REPO  (HTTPS and SSH forms)
detect_git_provider() {
    local url="$1" host="" path=""
    GP_KIND=unknown; GP_HOST=""; GP_OWNER=""; GP_REPO=""
    if [[ "$url" =~ ^(https?|ssh)://([^@/]+@)?([^/:]+)(:[0-9]+)?/(.+)$ ]]; then host="${BASH_REMATCH[3]}"; path="${BASH_REMATCH[5]}"
    elif [[ "$url" =~ ^([^@/]+@)?([^:/]+):(.+)$ && "$url" != *://* ]]; then host="${BASH_REMATCH[2]}"; path="${BASH_REMATCH[3]}"
    else return 0; fi
    path="${path%/}"; path="${path%.git}"
    [[ "$path" =~ ^([^/]+)/([^/]+)$ ]] || return 0
    GP_HOST="${host,,}"; GP_OWNER="${BASH_REMATCH[1]}"; GP_REPO="${BASH_REMATCH[2]}"
    case "$GP_HOST" in
        bitbucket.org|www.bitbucket.org) GP_KIND=bitbucket ;;
        github.com|www.github.com|*github*) GP_KIND=github ;;
    esac
}
provider_label() { case "$1" in github) echo GITHUB ;; bitbucket) echo BITBUCKET ;; *) echo "NOT APPLICABLE" ;; esac; }

# choose_branch AUTH LINK -> prints branch: TARGET_BRANCH/BRANCH_NAME when set (must exist), else BRANCH_PRIORITY, else default
choose_branch() {
    local auth="$1" link="$2" heads b def tried=""
    heads="$(git_run "$auth" "$link" ls-remote --heads "$link" 2>"$WORK/git.err")" || { git_error "$WORK/git.err" >"$WORK/git.msg"; return 1; }
    if [[ -n "${TARGET_BRANCH//[ ,]/}" ]]; then   # "dev,main" / "dev main": first branch that exists wins
        for b in ${TARGET_BRANCH//,/ }; do
            if grep -q "[[:space:]]refs/heads/$b\$" <<<"$heads"; then
                [[ -n "$tried" ]] && echo "Branch(es) ${tried% } not found; used '$b' (TARGET_BRANCH/BRANCH_NAME=$TARGET_BRANCH)" >>"$NOTES"
                printf '%s' "$b"; return 0
            fi
            tried+="$b "
        done
        echo "none of the source branches '$TARGET_BRANCH' (BRANCH_NAME/TARGET_BRANCH) exist" >"$WORK/git.msg"; return 1
    fi
    for b in ${BRANCH_PRIORITY//,/ }; do
        if grep -q "[[:space:]]refs/heads/$b\$" <<<"$heads"; then printf '%s' "$b"; return 0; fi
    done
    def="$(git_run "$auth" "$link" ls-remote --symref "$link" HEAD 2>/dev/null | sed -nE 's#^ref: refs/heads/([^[:space:]]+)[[:space:]]+HEAD.*#\1#p' | head -1)"
    [[ -n "$def" ]] || def="$(sed -nE 's#^[0-9a-f]+[[:space:]]+refs/heads/(.+)$#\1#p' <<<"$heads" | head -1)"
    [[ -n "$def" ]] || { echo "no branches found" >"$WORK/git.msg"; return 1; }
    echo "None of the branches ${BRANCH_PRIORITY// /, } exist; used the default branch '$def'" >>"$NOTES"
    printf '%s' "$def"
}

configure_git_identity() {   # repository-local identity for the automation commit
    git -C "$REPO_DIR" config user.name "$GIT_USERNAME" && git -C "$REPO_DIR" config user.email "$GIT_EMAIL"
}

# ================================================================== registry (Docker Hub + any OCI registry)
CODE=""; ERR=""; ERRKIND=""
http_get() {   # http_get URL [curl args] -> $CODE, headers in $WORK/h, body in $WORK/b
    local rc=0
    CODE="$(curl -sS -L --max-time 30 --retry 3 --retry-delay 2 -D "$WORK/h" -o "$WORK/b" -w '%{http_code}' "$@" 2>"$WORK/curl.err" </dev/null)" || rc=$?
    if ((rc != 0)); then ERRKIND=network; ERR="network error (curl exit $rc): $(head -c 120 "$WORK/curl.err" | tr '\n' ' ')"; return 1; fi
}
registry_label() {
    case "${1,,}" in
        docker.io) echo "Docker Hub" ;; ghcr.io) echo "GHCR" ;; quay.io) echo "Quay.io" ;; public.ecr.aws) echo "ECR Public" ;;
        registry.k8s.io|k8s.gcr.io) echo "Kubernetes Registry" ;;
        mcr.microsoft.com) echo "Microsoft MCR" ;; gcr.io|*.gcr.io|*.pkg.dev) echo "Google Artifact Registry" ;;
        *.azurecr.io) echo "Azure ACR" ;; *) echo "OCI Registry ($1)" ;;
    esac
}

# authenticate_dockerhub -> writes the Bearer header to $HUB_AUTH_CFG (mode 600). Token never printed or put in argv.
HUB_AUTH_CFG=""; HUB_AUTH_STATE="not attempted"
authenticate_dockerhub() {
    local code tok rc=0
    HUB_AUTH_CFG="$WORK/hub.cfg"; : >"$HUB_AUTH_CFG"; chmod 600 "$HUB_AUTH_CFG"
    if [[ -z "${DOCKERHUB_USERNAME:-}" || -z "${DOCKERHUB_PAT:-}" ]]; then
        if is_true "$DOCKERHUB_ALLOW_ANONYMOUS"; then HUB_AUTH_STATE="anonymous (DOCKERHUB_ALLOW_ANONYMOUS=true)"; log WARN "Docker Hub: no credentials - anonymous mode (low rate limits)"; return 0; fi
        log ERROR "DOCKERHUB_USERNAME and DOCKERHUB_PAT must be set (authenticated Docker Hub access is required)"; return 1
    fi
    code="$(jq -n --arg u "$DOCKERHUB_USERNAME" --arg p "$DOCKERHUB_PAT" '{username:$u,password:$p}' \
        | curl -sS --max-time 30 --retry 3 --retry-delay 3 -o "$WORK/hub_login.json" -w '%{http_code}' \
               -H 'Content-Type: application/json' --data-binary @- "$DOCKERHUB_API_URL/v2/users/login/" 2>"$WORK/curl.err")" || rc=$?
    tok="$(jq -r '.token // empty' "$WORK/hub_login.json" 2>/dev/null)"
    if ((rc != 0)) || [[ "$code" != 200 || -z "$tok" ]]; then
        dbg "Docker Hub /v2/users/login/ returned HTTP ${code:-000} (curl $rc) - trying /v2/auth/token"
        rc=0
        code="$(jq -n --arg u "$DOCKERHUB_USERNAME" --arg p "$DOCKERHUB_PAT" '{identifier:$u,secret:$p}' \
            | curl -sS --max-time 30 --retry 3 --retry-delay 3 -o "$WORK/hub_login.json" -w '%{http_code}' \
                   -H 'Content-Type: application/json' --data-binary @- "$DOCKERHUB_API_URL/v2/auth/token" 2>"$WORK/curl.err")" || rc=$?
        tok="$(jq -r '.access_token // .token // empty' "$WORK/hub_login.json" 2>/dev/null)"
    fi
    rm -f "$WORK/hub_login.json"
    if ((rc != 0)); then HUB_AUTH_STATE="FAILED (network, curl exit $rc)"; log ERROR "Docker Hub login failed: network error (curl exit $rc)"; return 1; fi
    case "$code" in
        200) [[ -n "$tok" ]] || { HUB_AUTH_STATE="FAILED (empty token)"; log ERROR "Docker Hub login returned no token"; return 1; } ;;
        401|403) HUB_AUTH_STATE="FAILED (HTTP $code)"; log ERROR "Docker Hub login rejected (HTTP $code) - check DOCKERHUB_USERNAME / DOCKERHUB_PAT"; return 1 ;;
        429) HUB_AUTH_STATE="FAILED (rate limited)"; log ERROR "Docker Hub login rate limited (HTTP 429)"; return 1 ;;
        *) HUB_AUTH_STATE="FAILED (HTTP $code)"; log ERROR "Docker Hub login failed (HTTP $code)"; return 1 ;;
    esac
    printf 'header = %s\n' "$(cfg_quote "Authorization: Bearer $tok")" >"$HUB_AUTH_CFG"
    HUB_AUTH_STATE="authenticated as $DOCKERHUB_USERNAME"
    log INFO "Docker Hub: authenticated"
}
hub_get() {   # hub_get URL -> http_get with the Docker Hub token; re-authenticates once on 401 (expired token)
    if [[ -s "$HUB_AUTH_CFG" ]]; then http_get "$1" --config "$HUB_AUTH_CFG" || return 1; else http_get "$1" || return 1; fi
    if [[ "$CODE" == 401 && -s "$HUB_AUTH_CFG" && "${HUB_REAUTHED:-0}" == 0 ]]; then
        HUB_REAUTHED=1; log WARN "Docker Hub token rejected - re-authenticating once"
        authenticate_dockerhub && http_get "$1" --config "$HUB_AUTH_CFG"
    fi
}
tags_hub() {   # tags_hub REPO FILTER OUT  (authenticated, paginated)
    local ns="${1%%/*}" nm="${1#*/}" url pages=0
    url="$DOCKERHUB_API_URL/v2/repositories/$ns/$nm/tags?page_size=100&ordering=last_updated"; [[ -n "$2" ]] && url+="&name=$(jq -rn --arg v "$2" '$v|@uri')"
    : >"$3"
    while [[ -n "$url" && $pages -lt $MAX_TAG_PAGES ]]; do
        hub_get "$url" || return 1
        case "$CODE" in 200) ;; 404) ERRKIND=notfound; ERR="repository not found on Docker Hub"; return 1 ;;
            401|403) ERRKIND=autherr; ERR="Docker Hub authentication/authorization failed (HTTP $CODE)"; return 1 ;;
            429) ERRKIND=ratelimit; ERR="Docker Hub API rate limit reached (HTTP 429)"; return 1 ;;
            *) ERRKIND=failed; ERR="Docker Hub API returned HTTP $CODE"; return 1 ;; esac
        [[ -s "$WORK/b" ]] || { ERRKIND=failed; ERR="empty response from Docker Hub"; return 1; }
        jq -r '.results[]?.name // empty' "$WORK/b" >>"$3" 2>/dev/null || { ERRKIND=failed; ERR="invalid response from Docker Hub"; return 1; }
        url="$(jq -r '.next // empty' "$WORK/b" 2>/dev/null)"; pages=$((pages + 1))
    done
    dbg "Docker Hub $1 (filter '${2:-}'): $(wc -l <"$3" | tr -d ' ') tags in $pages page(s)"
}
tags_oci() {   # tags_oci HOST REPO OUT   (anonymous Bearer token flow for GHCR, Quay, MCR, GAR ...)
    local host="$1" repo="$2" url token="" chal realm service scope pages=0 link next
    url="https://$host/v2/$repo/tags/list?n=1000"; : >"$3"
    while [[ -n "$url" && $pages -lt $MAX_TAG_PAGES ]]; do
        http_get "$url" ${token:+-H "Authorization: Bearer $token"} || return 1
        if [[ "$CODE" == 401 && -z "$token" ]]; then
            chal="$(grep -i '^www-authenticate:' "$WORK/h" | tail -1 | tr -d '\r')"
            if [[ "${chal,,}" != *bearer* ]]; then ERRKIND=auth; ERR="registry requires credentials"; return 1; fi
            realm="$(sed -nE 's/.*realm="([^"]*)".*/\1/p' <<<"$chal")"; service="$(sed -nE 's/.*service="([^"]*)".*/\1/p' <<<"$chal")"
            scope="$(sed -nE 's/.*scope="([^"]*)".*/\1/p' <<<"$chal")"; scope="${scope:-repository:$repo:pull}"
            http_get "$realm?service=$service&scope=$scope" || return 1
            token="$(jq -r '.token // .access_token // empty' "$WORK/b" 2>/dev/null)"
            [[ "$CODE" == 200 && -n "$token" ]] || { ERRKIND=auth; ERR="anonymous token refused - image is private or needs credentials"; return 1; }
            continue
        fi
        case "$CODE" in 200) ;; 401|403) ERRKIND=auth; ERR="registry requires credentials"; return 1 ;; 404) ERRKIND=notfound; ERR="repository not found (or private)"; return 1 ;;
            429) ERRKIND=ratelimit; ERR="registry rate limit reached (HTTP 429)"; return 1 ;;
            *) ERRKIND=failed; ERR="registry returned HTTP $CODE"; return 1 ;; esac
        jq -r '(.tags // [])[]' "$WORK/b" >>"$3" 2>/dev/null || { ERRKIND=failed; ERR="invalid response from registry"; return 1; }
        link="$(grep -i '^link:' "$WORK/h" | tail -1 | tr -d '\r')"; next="$(sed -nE 's/.*<([^>]+)>[[:space:]]*;[[:space:]]*rel="?next"?.*/\1/p' <<<"$link")"
        if [[ -z "$next" ]]; then url=""; elif [[ "$next" == http* ]]; then url="$next"; else url="https://$host$next"; fi
        pages=$((pages + 1))
    done
}
TAGFILE=""
get_tags() {   # get_tags REGISTRY REPO FILTER -> $TAGFILE (cached for the run; counts cache hits / misses)
    local key; key="$WORK/tags.$(printf '%s|%s|%s' "$1" "$2" "$3" | cksum | tr ' ' '_')"
    TAGFILE="$key"
    if [[ -s "$key" ]]; then inc REGISTRY_CACHE_HITS; inc R_CACHE_HITS; dbg "cache hit: $1/$2 '$3'"; return 0; fi
    if [[ -f "$key.err" ]]; then   # cached failure: do not hammer the registry for the same image again
        inc REGISTRY_CACHE_HITS; inc R_CACHE_HITS; IFS=$SEP read -r ERRKIND ERR <"$key.err"; return 1
    fi
    inc REGISTRY_CACHE_MISSES; inc R_CACHE_MISSES
    if [[ "$1" == docker.io ]]; then tags_hub "$2" "$3" "$key"; else tags_oci "$1" "$2" "$key"; fi \
        || { rm -f "$key"; [[ "$ERRKIND" == network ]] || printf '%s\037%s\n' "$ERRKIND" "$ERR" >"$key.err"; return 1; }
    [[ -s "$key" ]] || { ERRKIND=notfound; ERR="registry returned no tags"; printf '%s\037%s\n' "$ERRKIND" "$ERR" >"$key.err"; return 1; }
}

# verify_tag_exists REGISTRY REPO TAG -> 0 when the registry confirms the tag (Docker Hub: tag endpoint; OCI: tag list)
verify_tag_exists() {
    local ns="${2%%/*}" nm="${2#*/}"
    if [[ "$1" == docker.io ]]; then
        hub_get "$DOCKERHUB_API_URL/v2/namespaces/$ns/repositories/$nm/tags/$3" || { VTERR="$ERR"; return 1; }
        case "$CODE" in 200) return 0 ;; 404) VTERR="tag $3 not found on Docker Hub (verification)"; return 1 ;;
            429) VTERR="Docker Hub rate limit during tag verification"; return 1 ;; *) VTERR="tag verification failed (HTTP $CODE)"; return 1 ;; esac
    fi
    grep -qxF -- "$3" "$TAGFILE" && return 0
    VTERR="tag $3 not present in the registry tag list"; return 1
}

# ================================================================== LTS rules
NODE_LTS_LOADED=0; NODE_LTS_SOURCE=""
load_node_lts() {   # NODE_LTS_MAJORS <- majors that are (or were) LTS per nodejs.org/dist/index.json
    ((NODE_LTS_LOADED)) && return 0
    NODE_LTS_LOADED=1
    if [[ -n "$NODE_LTS_MAJORS" ]]; then NODE_LTS_SOURCE="NODE_LTS_MAJORS override ($NODE_LTS_MAJORS)"; return 0; fi
    local rc=0 code
    code="$(curl -sS --max-time 30 --retry 2 -o "$WORK/node_index.json" -w '%{http_code}' "$NODE_DIST_INDEX_URL" 2>"$WORK/curl.err")" || rc=$?
    if ((rc == 0)) && [[ "$code" == 200 ]]; then
        NODE_LTS_MAJORS="$(jq -r '.[] | select(.lts != false and .lts != null) | .version' "$WORK/node_index.json" 2>/dev/null \
            | sed -E 's/^v//; s/\..*//' | sort -un | tr '\n' ' ')"
    fi
    if [[ -n "${NODE_LTS_MAJORS// /}" ]]; then NODE_LTS_SOURCE="nodejs.org release index (LTS majors: ${NODE_LTS_MAJORS% })"
    else NODE_LTS_MAJORS=""; NODE_LTS_SOURCE="even-major rule (nodejs.org release index unavailable)"; log WARN "Node.js LTS list unavailable - using the even-major rule"; fi
}
lts_rule() {   # lts_rule REPO -> node | java | ubuntu | dotnet | ""   (only used by the Major LTS strategy)
    case "$1" in dotnet/sdk|dotnet/aspnet|dotnet/runtime|dotnet/runtime-deps) echo dotnet; return ;; esac   # .NET LTS = even majors
    case "${1##*/}" in
        node) echo node ;; ubuntu) echo ubuntu ;;
        eclipse-temurin|amazoncorretto|ibm-semeru-runtimes|sapmachine|openjdk) echo java ;;
        *) echo "" ;;
    esac
}

# ================================================================== version selection
# select_version MODE CURRENT_TAG DEPTH LTS_RULE LTS_LIST VARIANT_UPGRADE < $TAGFILE -> best tag (empty = none)
#   MODE minor : same release line (DEPTH leading numbers), newer.        MODE major : any line >= current, LTS rule applied.
#   Always: same v-prefix, same build-number style, SAME precision (22-alpine stays 1 number, 22.1.0 stays 3), stable only,
#   same variant; with VARIANT_UPGRADE=1 the Alpine release may move forward (alpine3.22 -> alpine3.25, never backwards).
select_version() {
    LC_ALL=C awk -v mode="$1" -v cur="$2" -v depth="$3" -v rule="$4" -v ltslist=" $5 " -v vup="$6" '
    function parse(t,   rest, ns, suf, n, i, tk, nt, vv, a) {
        P_ok = 0; P_pre = ""; rest = t
        if (rest ~ /^[vV]/) { P_pre = substr(rest, 1, 1); rest = substr(rest, 2) }
        if (!match(rest, /^[0-9]+(\.[0-9]+)*/)) return
        ns = substr(rest, 1, RLENGTH); suf = substr(rest, RLENGTH + 1)
        delete P_n; n = split(ns, P_n, "."); if (n > 4 || P_n[1] + 0 > 999) return
        if (suf != "" && suf !~ /^[-_+]/) return
        P_build = -1; P_var = suf
        if (match(suf, /^[_+][0-9]+/)) { P_build = substr(suf, 2, RLENGTH - 1) + 0; P_var = substr(suf, RLENGTH + 1) }
        nt = split(suf, tk, /[-_.+]/)
        for (i = 1; i <= nt; i++) if (tolower(tk[i]) ~ /^(alpha|beta|rc|nightly|dev|devel|preview|snapshot|canary|edge|test|testing|unstable|pre|ea|main|master|latest|milestone|insiders?)[0-9]*$/) return
        P_cnt = n
        P_key = sprintf("%06d.%06d.%06d.%06d.%06d", P_n[1], P_n[2], P_n[3], P_n[4], (P_build < 0 ? 0 : P_build))
        P_line = "L"; for (i = 1; i <= depth; i++) P_line = P_line sprintf("%06d.", (i <= n ? P_n[i] : 0))
        P_fam = P_var; P_vkey = ""
        if (match(P_var, /alpine[0-9]+(\.[0-9]+)*/)) {
            vv = substr(P_var, RSTART + 6, RLENGTH - 6); split(vv, a, ".")
            P_vkey = sprintf("%04d.%04d.%04d", a[1], a[2], a[3])
            P_fam = substr(P_var, 1, RSTART + 5) substr(P_var, RSTART + RLENGTH)
        }
        P_ok = 1
    }
    function lts_ok(   m) {
        m = P_n[1] + 0
        if (rule == "node") { if (ltslist ~ /[0-9]/) return index(ltslist, " " m " ") > 0; return m % 2 == 0 }
        if (rule == "java") return (m == 8 || m == 11 || m == 17 || (m >= 21 && (m - 21) % 4 == 0))
        if (rule == "ubuntu") return (m % 2 == 0 && P_n[2] + 0 == 4)
        if (rule == "dotnet") return (m >= 6 && m % 2 == 0)
        return 1
    }
    BEGIN { depth += 0; if (depth < 1) depth = 1; parse(cur); if (!P_ok) bad = 1
            C_pre = P_pre; C_var = P_var; C_fam = P_fam; C_vkey = P_vkey; C_has = (P_build >= 0); C_key = P_key; C_line = P_line; C_cnt = P_cnt }
    bad { next }
    { parse($0)
      if (!P_ok || P_pre != C_pre || (P_build >= 0) != C_has || P_cnt != C_cnt) next
      if (vup == 1) { if (P_fam != C_fam || (P_vkey == "") != (C_vkey == "") || P_vkey < C_vkey) next }
      else if (P_var != C_var) next
      k = P_key "|" P_vkey; ck = C_key "|" C_vkey
      if (k <= ck) next
      if (mode == "minor") { if (P_line != C_line) next }
      else { if (P_line < C_line) next; if (!lts_ok()) next }
      if (best == "" || k > bkey) { best = $0; bkey = k } }
    END { if (best != "") print best }' "$TAGFILE"
}
# retired_image_hint REGISTRY REPO TAG -> manual-migration advice for images whose registry path was retired
retired_image_hint() {
    local kind
    case "$1/$2" in
        mcr.microsoft.com/dotnet/core/*) echo "retired MCR path - migrate manually to mcr.microsoft.com/dotnet/${2#dotnet/core/} (current LTS e.g. :10.0)" ;;
        docker.io/microsoft/dotnet|docker.io/microsoft/aspnetcore*|docker.io/microsoft/dotnet-*)
            case "${3,,}" in *runtime-deps*) kind=runtime-deps ;; *aspnetcore*|*aspnet*) kind=aspnet ;; *sdk*|*build*) kind=sdk ;; *) kind=runtime ;; esac
            echo "retired Docker Hub image - migrate manually to mcr.microsoft.com/dotnet/$kind (current LTS e.g. :10.0)" ;;
    esac
}
line_depth() { case "${1##*/}" in python|golang|php|ruby|mysql|mariadb|ubuntu) echo 2 ;; *) echo 1 ;; esac; }

# ================================================================== Dockerfile helpers
# extract_froms FILE -> LINE US IMAGE US SKIP_REASON   (stages, scratch and earlier stage aliases are ignored)
extract_froms() {
    LC_ALL=C awk '
    { l = $0; sub(/\r$/, "", l); if (NR == 1) sub(/^\357\273\277/, "", l) }   # CRLF and UTF-8 BOM (Windows editors)
    match(l, /^[ \t]*[Ff][Rr][Oo][Mm][ \t]+/) {
        rest = substr(l, RLENGTH + 1)
        while (match(rest, /^--[^ \t]+[ \t]+/)) rest = substr(rest, RLENGTH + 1)
        n = split(rest, w, /[ \t]+/); ref = w[1]; lc = tolower(ref)
        alias = (n >= 3 && toupper(w[2]) == "AS") ? tolower(w[3]) : ""
        if (!(lc in stage) && lc != "scratch" && ref != "") {
            why = ""; last = ref; sub(/.*\//, "", last)
            if (ref ~ /\$/) why = "image reference uses ARG/variables - update manually"
            else if (ref ~ /@/) why = "image is pinned by digest"
            else if (last !~ /:/) why = "no tag (implicit latest) - nothing to upgrade"
            printf "%d\037%s\037%s\n", NR, ref, why
        }
        if (alias != "") stage[alias] = 1
    }' "$1"
}
# parse_ref IMAGE -> REG REPO IMG TAG
parse_ref() {
    local ref="$1" name="$1" last first
    last="${ref##*/}"; TAG=""
    if [[ "$last" == *:* ]]; then TAG="${last#*:}"; name="${ref%:*}"; fi
    first="${name%%/*}"
    if [[ "$name" == */* && ( "$first" == *.* || "$first" == *:* || "$first" == localhost ) ]]; then REG="${first,,}"; REPO="${name#*/}"
    else REG=docker.io; REPO="$name"; [[ "$REPO" == */* ]] || REPO="library/$REPO"; fi
    case "$REG" in index.docker.io|registry-1.docker.io) REG=docker.io ;; esac
    IMG="${REPO#library/}"
}
# replace_on_line FILE LINE OLD NEW  (literal replacement; CRLF and a missing final newline are preserved)
replace_on_line() {
    local trail=1
    [[ -s "$1" && -n "$(tail -c 1 "$1")" ]] && trail=0
    LC_ALL=C awk -v ln="$2" -v old="$3" -v new="$4" -v trail="$trail" '
        NR == ln { i = index($0, old); if (i) $0 = substr($0, 1, i - 1) new substr($0, i + length(old)) }
        { if (NR > 1) printf "\n"; printf "%s", $0 } END { if (NR > 0 && trail) printf "\n" }' "$1" >"$1.tmp" && mv "$1.tmp" "$1"
}

# ================================================================== technology detection (unchanged)
detect_technologies() {   # -> $TECHS lines: Technology US directory ("." = repository root)
    local p rel dir base
    : >"$TECHS"
    while IFS= read -r p; do
        rel="${p#"$REPO_DIR"/}"; dir="$(dirname "$rel")"; base="$(basename "$rel")"
        case "$base" in
            package.json) echo "Node.js${SEP}$dir"
                grep -q '"react"' "$p" 2>/dev/null && echo "React${SEP}$dir"
                grep -q '"@angular/core"' "$p" 2>/dev/null && echo "Angular${SEP}$dir"
                grep -q '"vue"' "$p" 2>/dev/null && echo "Vue.js${SEP}$dir" ;;
            requirements.txt|pyproject.toml|Pipfile|setup.py) echo "Python${SEP}$dir" ;;
            pom.xml) echo "Java Maven${SEP}$dir" ;;
            build.gradle|build.gradle.kts) echo "Java Gradle${SEP}$dir" ;;
            go.mod) echo "Go${SEP}$dir" ;;
            *.csproj|*.sln) echo ".NET${SEP}$dir" ;;
            Gemfile) echo "Ruby${SEP}$dir" ;;
            composer.json) echo "PHP${SEP}$dir" ;;
        esac
    done < <(find "$REPO_DIR" -maxdepth $((MAX_DEPTH + 1)) \( -name .git -o -name node_modules -o -name vendor -o -name .venv -o -name venv \) -prune -o -type f \
              \( -name package.json -o -name requirements.txt -o -name pyproject.toml -o -name Pipfile -o -name setup.py -o -name pom.xml -o -name 'build.gradle*' \
                 -o -name go.mod -o -name '*.csproj' -o -name '*.sln' -o -name Gemfile -o -name composer.json \) -print | LC_ALL=C sort) | awk '!s[$0]++' >"$TECHS.tmp"
    mv "$TECHS.tmp" "$TECHS"
}
image_tech() {   # image name -> regex of technologies that run on it
    case "${1##*/}" in
        node) echo "Node.js|React|Angular|Vue.js" ;; python) echo "Python" ;; golang) echo "Go" ;; php) echo "PHP" ;; ruby) echo "Ruby" ;;
        maven|gradle|openjdk|eclipse-temurin|amazoncorretto|temurin) echo "Java Maven|Java Gradle" ;;
        sdk|aspnet|runtime|dotnet) echo ".NET" ;; *) echo "" ;;
    esac
}
tech_present() {   # tech_present REGEX DOCKERFILE_DIR -> true when such a technology lives in/above/below that directory
    local pat="$1" fdir="$2" t d
    [[ -n "$pat" ]] || return 1
    while IFS=$SEP read -r t d; do
        [[ "$t" =~ ^($pat)$ ]] || continue
        [[ "$d" == "." || "$fdir" == "." || "$d" == "$fdir" || "$d" == "$fdir"/* || "$fdir" == "$d"/* ]] && return 0
    done <"$TECHS"
    return 1
}

# ================================================================== Dockerfile discovery
discover_dockerfiles() {   # -> relative paths, one per line (root, nested app/service/integration/widget folders ...)
    (cd "$REPO_DIR" && find . -maxdepth $((MAX_DEPTH + 1)) \
        \( -name .git -o -name node_modules -o -name vendor -o -name .venv -o -name venv -o -name .terraform -o -name target -o -name dist \) -prune -o \
        -type f \( -iname Dockerfile -o -iname 'Dockerfile.*' -o -iname '*.Dockerfile' \) \
        ! -iname '*.md' ! -iname '*.txt' ! -iname '*.bak' ! -iname '*.orig' ! -iname '*.rej' ! -iname '*.swp' -print) \
        | sed 's#^\./##' | LC_ALL=C sort -u
}

# ================================================================== validation / rollback
validate_dockerfile_update() {   # FILE ORIGINAL PLANS -> 0 ok / 1 failed (reason in VREASON)
    local f="$1" orig="$2" plans="$3" a b ln old new img
    a="$(sed '1s/^\xEF\xBB\xBF//' "$orig" | grep -ciE '^[[:space:]]*FROM[[:space:]]')"; b="$(sed '1s/^\xEF\xBB\xBF//' "$f" | grep -ciE '^[[:space:]]*FROM[[:space:]]')"
    [[ "$a" == "$b" ]] || { VREASON="FROM instruction count changed ($a -> $b)"; return 1; }
    [[ "$(wc -l <"$orig")" == "$(wc -l <"$f")" ]] || { VREASON="line count changed"; return 1; }
    while IFS=$SEP read -r ln old new img; do
        sed -n "${ln}p" "$f" | grep -qF -- "$new" || { VREASON="line $ln does not contain $new"; return 1; }
    done <"$plans"
    # every line that was not planned must be byte-identical (formatting and unrelated instructions preserved)
    LC_ALL=C awk -F'\037' 'FNR == NR { p[$1] = 1; next } FILENAME == ARGV[2] { o[FNR] = $0; next } !(FNR in p) && o[FNR] != $0 { bad = 1 } END { exit bad }' \
        "$plans" "$orig" "$f" || { VREASON="lines other than the FROM lines changed"; return 1; }
    if is_true "$DOCKER_CHECK"; then
        command -v docker >/dev/null 2>&1 || { VREASON="DOCKER_CHECK=true but docker is not installed"; return 1; }
        docker buildx build --check -f "$f" "$(dirname "$f")" >"$WORK/docker.out" 2>&1 \
            || { VREASON="docker buildx build --check failed: $(tail -n 2 "$WORK/docker.out" | tr '\n' ' ' | cut -c1-150)"; return 1; }
    fi
    if [[ -n "$CUSTOM_VALIDATE_CMD" ]]; then
        local crc=0; bash -c "$CUSTOM_VALIDATE_CMD" _ "$f" >"$WORK/custom.out" 2>&1 || crc=$?
        ((crc == 0)) || { VREASON="CUSTOM_VALIDATE_CMD failed (exit $crc)$( [[ -s "$WORK/custom.out" ]] && printf ': %s' "$(tail -n 2 "$WORK/custom.out" | tr '\n' ' ' | cut -c1-150)")"; return 1; }
    fi
    VREASON="tag verified in registry, static checks passed"
    is_true "$DOCKER_CHECK" && VREASON+=", docker buildx check passed"
    [[ -n "$CUSTOM_VALIDATE_CMD" ]] && VREASON+=", custom validation passed"
    return 0
}
rollback_dockerfile() {   # rollback_dockerfile FILE ORIGINAL -> restores and verifies the original bytes
    cp "$2" "$1" 2>/dev/null && cmp -s "$1" "$2" && return 0
    git -C "$REPO_DIR" checkout -- "${1#"$REPO_DIR"/}" 2>/dev/null && return 0
    return 1
}

# ================================================================== per-Dockerfile processing
img_row() {   # img_row DOCKERFILE IMAGE PROVIDER OLD NEW STATUS REASON  -> images.tsv (repo-level and global)
    local shown="$2"; [[ "$shown" =~ ^(.*@sha256:[0-9a-f]{12})[0-9a-f]+$ ]] && shown="${BASH_REMATCH[1]}..."
    printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$RNAME" "$1" "$shown" "$3" "$4" "$5" "$UPDATE_LABEL" "$6" "$(one_line "$7")" >>"$IMAGES_TSV"
    case "$6" in
        UPDATED) inc R_IMG_UPDATED; inc TOTAL_IMAGES_UPDATED ;;
        SKIPPED) inc R_IMG_SKIPPED; inc TOTAL_IMAGES_SKIPPED ;;
        *) inc R_IMG_FAILED; inc TOTAL_IMAGES_FAILED ;;    # FAILED and ROLLED BACK
    esac
    inc R_IMG_PROCESSED; inc TOTAL_IMAGES_PROCESSED
}

no_update_reason() {   # no_update_reason TAG DEPTH RULE -> explanation for SKIPPED
    local tag="$1" depth="$2" rule="$3" nums
    nums="$(printf '%s' "$tag" | sed -E 's/^[vV]?([0-9]+(\.[0-9]+)*).*/\1/')"
    if [[ "$UPDATE_TYPE" == minor_patch ]]; then
        if (( $(awk -F. '{print NF}' <<<"$nums") <= depth )); then
            echo "No eligible update found - floating tag '$tag' already tracks the newest release of this line"
        else echo "No eligible update found - already on the newest stable minor/patch version of this line"; fi
    else
        case "$rule" in
            node) echo "No eligible update found - already on the newest LTS release (${NODE_LTS_SOURCE:-LTS rule})" ;;
            java) echo "No eligible update found - already on the newest Java LTS release" ;;
            ubuntu) echo "No eligible update found - already on the newest Ubuntu LTS release" ;;
            *) echo "No eligible update found - already on the newest stable version" ;;
        esac
    fi
}

process_dockerfile() {   # process_dockerfile RELATIVE_PATH
    local rel="$1" f="$REPO_DIR/$1" fdir plans="$WORK/plans" ln ref why label sel sfx filter depth rule ltsl vup newref i hint
    local n=0 planned=0 applied=0 nu=0 nf=0 fstatus pat
    local -a A_REF A_LABEL A_OLD A_NEW A_STATUS A_REASON A_LN A_REG A_REPO A_TF
    fdir="$(dirname "$rel")"; : >"$plans"
    inc R_DF_DISCOVERED; inc TOTAL_DOCKERFILES_DISCOVERED
    vup=0; is_true "$ALLOW_VARIANT_UPGRADE" && vup=1
    while IFS=$SEP read -r ln ref why <&4; do
        i=$n; n=$((n + 1)); A_LN[i]="$ln"; A_REF[i]="$ref"; A_LABEL[i]="-"; A_OLD[i]="-"; A_NEW[i]="-"; A_REG[i]=""; A_REPO[i]=""; A_TF[i]=""
        if [[ -n "$why" ]]; then A_STATUS[i]=SKIPPED; A_REASON[i]="$why"; continue; fi
        parse_ref "$ref"; label="$(registry_label "$REG")"; A_LABEL[i]="$label"; A_OLD[i]="$TAG"; A_NEW[i]="$TAG"; A_REG[i]="$REG"; A_REPO[i]="$REPO"
        if ! [[ "$TAG" =~ ^[vV]?[0-9]+(\.[0-9]+)*([-_+].*)?$ ]]; then A_STATUS[i]=SKIPPED; A_REASON[i]="unsupported tag format - '$TAG' is not a version number"; continue; fi
        sfx="$(printf '%s' "$TAG" | sed -E 's/^[vV]?[0-9]+(\.[0-9]+)*//; s/^[_+][0-9]+//')"
        filter="$sfx"; ((vup)) && filter="$(printf '%s' "$sfx" | sed -E 's/alpine[0-9]+(\.[0-9]+)*/alpine/')"
        if ! get_tags "$REG" "$REPO" "$filter"; then
            if [[ "$ERRKIND" == auth || "$ERRKIND" == notfound ]]; then A_STATUS[i]=SKIPPED; else A_STATUS[i]=FAILED; fi
            A_REASON[i]="$ERR"; hint="$(retired_image_hint "$REG" "$REPO" "$TAG")"; [[ -n "$hint" ]] && A_REASON[i]+=" - $hint"; continue
        fi
        A_TF[i]="$TAGFILE"; depth="$(line_depth "$REPO")"; rule=""; ltsl=""
        if [[ "$UPDATE_TYPE" == major_lts ]]; then
            rule="$(lts_rule "$REPO")"
            [[ "$rule" == node ]] && { load_node_lts; ltsl="$NODE_LTS_MAJORS"; }
            sel="$(select_version major "$TAG" "$depth" "$rule" "$ltsl" "$vup")"
        else
            sel="$(select_version minor "$TAG" "$depth" "" "" "$vup")"
        fi
        if [[ -z "$sel" || "$sel" == "$TAG" ]]; then A_STATUS[i]=SKIPPED; A_REASON[i]="$(no_update_reason "$TAG" "$depth" "$rule")"; continue; fi
        newref="${ref%:*}:$sel"; A_NEW[i]="$sel"
        if is_true "$DRY_RUN"; then A_STATUS[i]=SKIPPED; A_REASON[i]="DRY_RUN - update to $sel available, not applied"; continue; fi
        A_STATUS[i]=PLANNED; planned=$((planned + 1))
    done 4< <(extract_froms "$f")

    if ((planned > 0)); then
        cp "$f" "$WORK/original"
        for ((i = 0; i < n; i++)); do
            [[ "${A_STATUS[i]}" == PLANNED ]] || continue
            TAGFILE="${A_TF[i]}"
            if ! verify_tag_exists "${A_REG[i]}" "${A_REPO[i]}" "${A_NEW[i]}"; then A_STATUS[i]=FAILED; A_REASON[i]="$VTERR"; continue; fi
            newref="${A_REF[i]%:*}:${A_NEW[i]}"
            replace_on_line "$f" "${A_LN[i]}" "${A_REF[i]}" "$newref"
            printf '%s\037%s\037%s\037%s\n' "${A_LN[i]}" "${A_REF[i]}" "$newref" "$i" >>"$plans"; applied=$((applied + 1))
        done
        if ((applied > 0)); then
            if validate_dockerfile_update "$f" "$WORK/original" "$plans"; then
                while IFS=$SEP read -r ln _ _ i; do
                    A_STATUS[i]=UPDATED; A_REASON[i]="Version updated and validation passed"
                    if [[ "$UPDATE_TYPE" == major_lts ]]; then
                        pat="$(image_tech "${A_REPO[i]}")"
                        if tech_present "$pat" "$fdir"; then A_REASON[i]+="; major upgrade - app code detected, run its tests before merging"
                        else A_REASON[i]+="; major upgrade - review breaking changes before merging"; fi
                    fi
                done <"$plans"
            else
                if rollback_dockerfile "$f" "$WORK/original"; then
                    inc R_ROLLBACKS; inc TOTAL_ROLLBACKS
                    while IFS=$SEP read -r ln _ _ i; do A_STATUS[i]="ROLLED BACK"; A_REASON[i]="Validation failed, original restored: $VREASON"; done <"$plans"
                    log WARN "$RNAME: $rel rolled back - $VREASON"
                else
                    R_ROLLBACK_FAILED=1
                    while IFS=$SEP read -r ln _ _ i; do A_STATUS[i]=FAILED; A_REASON[i]="Validation failed AND rollback failed - file excluded from commit: $VREASON"; done <"$plans"
                    printf '%s\037%s\n' "$RNAME" "rollback failed for $rel" >>"$FAILURES_TXT"
                    log ERROR "$RNAME: rollback of $rel FAILED"
                fi
            fi
        fi
    fi

    for ((i = 0; i < n; i++)); do
        img_row "$rel" "${A_REF[i]}" "${A_LABEL[i]}" "${A_OLD[i]}" "${A_NEW[i]}" "${A_STATUS[i]}" "${A_REASON[i]}"
        case "${A_STATUS[i]}" in UPDATED) nu=$((nu + 1)) ;; FAILED|"ROLLED BACK") nf=$((nf + 1)) ;; esac
        dbg "$rel:${A_LN[i]} ${A_REF[i]} -> ${A_NEW[i]} ${A_STATUS[i]}"
    done
    if ((nu > 0)); then fstatus=UPDATED; inc R_DF_UPDATED; inc TOTAL_DOCKERFILES_UPDATED; printf '%s\n' "$rel" >>"$CHANGED_FILES"
    elif ((nf > 0)); then fstatus=FAILED; inc R_DF_FAILED; inc TOTAL_DOCKERFILES_FAILED
    else fstatus=SKIPPED; inc R_DF_SKIPPED; inc TOTAL_DOCKERFILES_SKIPPED; fi
    ((n == 0)) && echo "$rel: no FROM instruction found - counted as a skipped Dockerfile, no image row" >>"$NOTES"
    log INFO "$RNAME: $rel -> $fstatus ($n image(s), $nu updated)"
}

# ================================================================== pull requests
API_CODE=""; API_ERR=""
api_request() {   # api_request METHOD URL AUTH_CFG [JSON_FILE] -> $API_CODE, body in $WORK/api.json
    local m="$1" url="$2" cfg="$3" data="${4:-}" rc=0 retry=2
    [[ "$m" == GET ]] || retry=0   # never blindly retry a POST (duplicate PRs)
    API_CODE="$(curl -sS --max-time 60 --retry "$retry" --retry-delay 3 -X "$m" --config "$cfg" -H 'Content-Type: application/json' \
        ${data:+--data-binary "@$data"} -o "$WORK/api.json" -w '%{http_code}' "$url" 2>"$WORK/api.err" </dev/null)" || rc=$?
    if ((rc != 0)); then API_CODE=000; API_ERR="network error (curl exit $rc): $(head -c 150 "$WORK/api.err" | tr '\n' ' ')"; return 1; fi
    API_ERR=""
}
api_message() { jq -r '(.message // .error.message // .error // empty) | tostring' "$WORK/api.json" 2>/dev/null | head -c 200; }

build_pr_body() {   # -> $WORK/pr_body.md (markdown, used by GitHub and Bitbucket)
    {
        printf '## Automated Docker base image update (%s)\n\n' "$UPDATE_LABEL"
        printf '| Item | Value |\n|---|---|\n'
        printf '| Repository | %s |\n| Provider | %s |\n| Source branch | `%s` |\n| Target branch (new feature branch) | `%s` |\n' "$RNAME" "$(provider_label "$R_PROVIDER")" "$R_BRANCH" "$FEATURE_BRANCH"
        printf '| Update strategy | %s |\n| Execution date (UTC) | %s |\n| Dockerfiles updated | %s |\n\n' "$UPDATE_LABEL" "$RUN_TS" "$R_PR_DF_COUNT"
        printf '### Updated images\n\n| Dockerfile | Original image | Updated image | Validation |\n|---|---|---|---|\n'
        LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r && $8 == "UPDATED" { ref = $3; base = ref; sub(/:[^:\/]*$/, "", base)
            printf "| `%s` | `%s` | `%s` | PASSED |\n", $2, ref, base ":" $6 }' "$IMAGES_TSV"
        if LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r && ($8 == "ROLLED BACK" || $8 == "FAILED") { f = 1 } END { exit !f }' "$IMAGES_TSV"; then
            printf '\n### Not included (failed or rolled back)\n\n| Dockerfile | Image | Status | Reason |\n|---|---|---|---|\n'
            LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r && ($8 == "ROLLED BACK" || $8 == "FAILED") { printf "| `%s` | `%s` | %s | %s |\n", $2, $3, $8, $9 }' "$IMAGES_TSV"
        fi
        printf '\nValidation: registry tag verification, FROM-count and unchanged-lines checks'
        is_true "$DOCKER_CHECK" && printf ', docker buildx --check'
        [[ -n "$CUSTOM_VALIDATE_CMD" ]] && printf ', custom validation command'
        printf '.\n\nPlease review, build, test and merge according to the normal process.\n\n_Generated by %s._\n' "$( [[ "$UPDATE_TYPE" == major_lts ]] && echo major-docker-update.sh || echo minor-docker-update.sh )"
    } >"$WORK/pr_body.md"
}

github_api_base() {
    if [[ -n "$GITHUB_API_URL" ]]; then printf '%s' "${GITHUB_API_URL%/}"
    elif [[ "$GP_HOST" == github.com || "$GP_HOST" == www.github.com ]]; then printf 'https://api.github.com'
    else printf 'https://%s/api/v3' "$GP_HOST"; fi
}
set_pr_from_json() {   # set_pr_from_json JQ_PREFIX KIND
    if [[ "$2" == github ]]; then
        R_PR_ID="$(jq -r "$1.number // empty" "$WORK/api.json")"; R_PR_URL="$(jq -r "$1.html_url // empty" "$WORK/api.json")"
        R_PR_STATE="$(jq -r "$1.state // empty" "$WORK/api.json")"; R_PR_TITLE="$(jq -r "$1.title // empty" "$WORK/api.json")"
    else
        R_PR_ID="$(jq -r "$1.id // empty" "$WORK/api.json")"; R_PR_URL="$(jq -r "$1.links.html.href // empty" "$WORK/api.json")"
        R_PR_STATE="$(jq -r "$1.state // empty" "$WORK/api.json")"; R_PR_TITLE="$(jq -r "$1.title // empty" "$WORK/api.json")"
    fi
    [[ -n "$R_PR_ID" && -n "$R_PR_URL" ]]
}

create_github_pr() {   # -> R_PR_STATUS CREATED | EXISTING | FAILED
    local api cfg="$WORK/gh.cfg" q
    [[ -n "$R_TOKEN" ]] || { R_PR_STATUS=FAILED; R_PR_DETAIL="no GitHub token (REPO_GITHUB_TOKEN or Token_Name column)"; return 1; }
    api="$(github_api_base)"
    { printf 'header = %s\n' "$(cfg_quote "Authorization: Bearer $R_TOKEN")"
      printf 'header = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2022-11-28"\n'; } >"$cfg"; chmod 600 "$cfg"
    q="head=$(jq -rn --arg v "$GP_OWNER:$FEATURE_BRANCH" '$v|@uri')&base=$(jq -rn --arg v "$R_BRANCH" '$v|@uri')&state=open"
    find_existing() {
        api_request GET "$api/repos/$GP_OWNER/$GP_REPO/pulls?$q" "$cfg" || return 1
        [[ "$API_CODE" == 200 ]] && [[ "$(jq -r 'if type == "array" then length else 0 end' "$WORK/api.json" 2>/dev/null)" -gt 0 ]] && set_pr_from_json '.[0]' github
    }
    if find_existing; then R_PR_STATUS=EXISTING; R_PR_DETAIL="open PR already existed for $FEATURE_BRANCH -> $R_BRANCH; branch updated"; return 0; fi
    jq -n --arg t "$PR_TITLE" --arg h "$FEATURE_BRANCH" --arg b "$R_BRANCH" --rawfile body "$WORK/pr_body.md" \
        '{title:$t, head:$h, base:$b, body:$body, maintainer_can_modify:true}' >"$WORK/pr.json"
    api_request POST "$api/repos/$GP_OWNER/$GP_REPO/pulls" "$cfg" "$WORK/pr.json" || { R_PR_STATUS=FAILED; R_PR_DETAIL="$API_ERR"; return 1; }
    case "$API_CODE" in
        201) if set_pr_from_json '' github; then R_PR_STATUS=CREATED; R_PR_DETAIL="created via GitHub API (HTTP 201)"; return 0; fi
             R_PR_STATUS=FAILED; R_PR_DETAIL="HTTP 201 but the response had no PR number/URL"; return 1 ;;
        422) if grep -qi 'already exists' "$WORK/api.json" && find_existing; then R_PR_STATUS=EXISTING; R_PR_DETAIL="PR already existed (HTTP 422); branch updated"; return 0; fi
             R_PR_STATUS=FAILED; R_PR_DETAIL="GitHub rejected the PR (HTTP 422): $(api_message) $(jq -r '[.errors[]?.message // empty] | join("; ")' "$WORK/api.json" 2>/dev/null)" ;;
        401) R_PR_STATUS=FAILED; R_PR_DETAIL="GitHub authentication failed (HTTP 401) - check REPO_GITHUB_TOKEN" ;;
        403) R_PR_STATUS=FAILED; R_PR_DETAIL="GitHub denied the request (HTTP 403): $(api_message)" ;;
        404) R_PR_STATUS=FAILED; R_PR_DETAIL="GitHub repository or branch not found (HTTP 404) - token may lack access" ;;
        *)   R_PR_STATUS=FAILED; R_PR_DETAIL="GitHub API returned HTTP $API_CODE: $(api_message)" ;;
    esac
    return 1
}

create_bitbucket_pr() {   # Bitbucket Cloud REST 2.0 -> R_PR_STATUS CREATED | EXISTING | FAILED
    local api="${BITBUCKET_API_URL%/}" cfg="$WORK/bb.cfg" q base
    [[ -n "${BITBUCKET_USER:-}" && -n "${BITBUCKET_PASSWORD:-}" ]] || { R_PR_STATUS=FAILED; R_PR_DETAIL="BITBUCKET_USER / BITBUCKET_PASSWORD not set"; return 1; }
    { printf 'user = %s\n' "$(cfg_quote "$BITBUCKET_USER:$BITBUCKET_PASSWORD")"; printf 'header = "Accept: application/json"\n'; } >"$cfg"; chmod 600 "$cfg"
    base="$api/repositories/$GP_OWNER/$GP_REPO/pullrequests"
    q="$(jq -rn --arg s "$FEATURE_BRANCH" --arg d "$R_BRANCH" '"source.branch.name=\"\($s)\" AND destination.branch.name=\"\($d)\" AND state=\"OPEN\"" | @uri')"
    find_existing_bb() {
        api_request GET "$base?q=$q" "$cfg" || return 1
        [[ "$API_CODE" == 200 ]] && [[ "$(jq -r '(.values // []) | length' "$WORK/api.json" 2>/dev/null)" -gt 0 ]] && set_pr_from_json '.values[0]' bitbucket
    }
    if find_existing_bb; then R_PR_STATUS=EXISTING; R_PR_DETAIL="open PR already existed for $FEATURE_BRANCH -> $R_BRANCH; branch updated"; return 0; fi
    jq -n --arg t "$PR_TITLE" --arg s "$FEATURE_BRANCH" --arg d "$R_BRANCH" --rawfile body "$WORK/pr_body.md" \
        '{title:$t, description:$body, source:{branch:{name:$s}}, destination:{branch:{name:$d}}, close_source_branch:false}' >"$WORK/pr.json"
    api_request POST "$base" "$cfg" "$WORK/pr.json" || { R_PR_STATUS=FAILED; R_PR_DETAIL="$API_ERR"; return 1; }
    case "$API_CODE" in
        201|200) if set_pr_from_json '' bitbucket; then R_PR_STATUS=CREATED; R_PR_DETAIL="created via Bitbucket API (HTTP $API_CODE)"; return 0; fi
                 R_PR_STATUS=FAILED; R_PR_DETAIL="HTTP $API_CODE but the response had no PR id/URL"; return 1 ;;
        400|409) if find_existing_bb; then R_PR_STATUS=EXISTING; R_PR_DETAIL="PR already existed (HTTP $API_CODE); branch updated"; return 0; fi
                 R_PR_STATUS=FAILED; R_PR_DETAIL="Bitbucket rejected the PR (HTTP $API_CODE): $(api_message)" ;;
        401) R_PR_STATUS=FAILED; R_PR_DETAIL="Bitbucket authentication failed (HTTP 401) - BITBUCKET_USER must be the Atlassian e-mail, BITBUCKET_PASSWORD an API token" ;;
        403) R_PR_STATUS=FAILED; R_PR_DETAIL="Bitbucket denied the request (HTTP 403) - token needs pullrequest:write scope: $(api_message)" ;;
        404) R_PR_STATUS=FAILED; R_PR_DETAIL="Bitbucket workspace/repository not found (HTTP 404)" ;;
        *)   R_PR_STATUS=FAILED; R_PR_DETAIL="Bitbucket API returned HTTP $API_CODE: $(api_message)" ;;
    esac
    return 1
}

# push_changes -> pushes HEAD to FEATURE_BRANCH. An existing remote branch is reused only when every commit on it
# (relative to the target branch) was made by the automation identity; otherwise nothing is overwritten.
push_changes() {
    local remote_sha authors other
    remote_sha="$(git_run "$R_AUTH" "$R_LINK" -C "$REPO_DIR" ls-remote --heads origin "refs/heads/$FEATURE_BRANCH" 2>"$WORK/git.err" | awk '{print $1}' | head -1)"
    if [[ -z "$remote_sha" ]]; then
        git_run "$R_AUTH" "$R_LINK" -C "$REPO_DIR" push -q origin "HEAD:refs/heads/$FEATURE_BRANCH" 2>"$WORK/git.err" \
            || { R_PUSH_DETAIL="push failed: $(git_error "$WORK/git.err")"; return 1; }
        R_PUSH_DETAIL="new branch $FEATURE_BRANCH pushed"; return 0
    fi
    git_run "$R_AUTH" "$R_LINK" -C "$REPO_DIR" fetch -q --shallow-exclude="refs/heads/$R_BRANCH" origin "+refs/heads/$FEATURE_BRANCH:refs/remotes/origin/$FEATURE_BRANCH" 2>/dev/null \
      || git_run "$R_AUTH" "$R_LINK" -C "$REPO_DIR" fetch -q --depth=100 origin "+refs/heads/$FEATURE_BRANCH:refs/remotes/origin/$FEATURE_BRANCH" "+refs/heads/$R_BRANCH:refs/remotes/origin/$R_BRANCH" 2>"$WORK/git.err" \
      || { R_PUSH_DETAIL="cannot fetch existing branch $FEATURE_BRANCH: $(git_error "$WORK/git.err")"; return 1; }
    if git -C "$REPO_DIR" diff --quiet "refs/remotes/origin/$FEATURE_BRANCH" HEAD -- 2>/dev/null; then
        R_PUSH_DETAIL="remote branch $FEATURE_BRANCH already contains identical changes - reused"; return 0
    fi
    authors="$(git -C "$REPO_DIR" log --format='%ae' "refs/remotes/origin/$FEATURE_BRANCH" --not "HEAD~1" 2>/dev/null | sort -u)"
    other="$(grep -vxiF -- "$GIT_EMAIL" <<<"$authors" | grep -v '^$' || true)"
    if [[ -n "$other" ]]; then
        R_PUSH_DETAIL="remote branch $FEATURE_BRANCH has commits by other authors ($(paste -sd, - <<<"$other")) - not overwritten; merge/delete it or use another FEATURE_BRANCH"
        return 1
    fi
    # same branch name for both scripts: never let a Minor/Patch run overwrite a Major LTS branch (or the reverse)
    other="$(git -C "$REPO_DIR" log --format='%s' "refs/remotes/origin/$FEATURE_BRANCH" --not "HEAD~1" 2>/dev/null | grep -vxF -- "$PR_TITLE" | grep -v '^$' | sort -u | head -3 || true)"
    if [[ -n "$other" ]]; then
        R_PUSH_DETAIL="remote branch $FEATURE_BRANCH already holds other automation changes ('$(paste -sd';' - <<<"$other")') - not overwritten; merge that PR first or use another FEATURE_BRANCH"
        return 1
    fi
    git_run "$R_AUTH" "$R_LINK" -C "$REPO_DIR" push -q --force-with-lease="refs/heads/$FEATURE_BRANCH:$remote_sha" origin "HEAD:refs/heads/$FEATURE_BRANCH" 2>"$WORK/git.err" \
        || { R_PUSH_DETAIL="push failed: $(git_error "$WORK/git.err")"; return 1; }
    R_PUSH_DETAIL="existing automation branch $FEATURE_BRANCH refreshed (force-with-lease)"; return 0
}

publish_changes() {   # one branch + one PR per repository with all validated Dockerfiles
    local f
    R_PR_DF_COUNT="$(sort -u "$CHANGED_FILES" | grep -c . || true)"
    if ((R_PR_DF_COUNT == 0)); then R_PR_STATUS="NOT REQUIRED"; R_PR_DETAIL="no validated Dockerfile changes"; inc TOTAL_PRS_NOT_REQUIRED; return 0; fi
    if is_true "$TEST_MODE"; then R_PR_STATUS="NOT CREATED - TEST_MODE"; R_PR_DETAIL="TEST_MODE: changes left in repos/$SAFE, nothing pushed"; return 0; fi
    configure_git_identity || { R_PR_STATUS=FAILED; R_PR_DETAIL="git identity configuration failed"; inc TOTAL_PRS_FAILED; return 1; }
    git -C "$REPO_DIR" checkout -q -B "$FEATURE_BRANCH" 2>"$WORK/git.err" || { R_PR_STATUS=FAILED; R_PR_DETAIL="cannot create local branch: $(git_error "$WORK/git.err")"; inc TOTAL_PRS_FAILED; return 1; }
    while IFS= read -r f; do git -C "$REPO_DIR" add -- "$f"; done < <(sort -u "$CHANGED_FILES")
    if git -C "$REPO_DIR" diff --cached --quiet; then
        R_PR_STATUS="NOT REQUIRED"; R_PR_DETAIL="staged diff is empty"; inc TOTAL_PRS_NOT_REQUIRED; return 0
    fi
    git -C "$REPO_DIR" commit -q -m "$PR_TITLE" -m "Automated $UPDATE_LABEL Docker base image update of $R_PR_DF_COUNT Dockerfile(s) by $( [[ "$UPDATE_TYPE" == major_lts ]] && echo major-docker-update.sh || echo minor-docker-update.sh )." 2>"$WORK/git.err" \
        || { R_PR_STATUS=FAILED; R_PR_DETAIL="commit failed: $(git_error "$WORK/git.err")"; inc TOTAL_PRS_FAILED; return 1; }
    if ! is_true "$PUSH_CHANGES"; then   # temporary switch: keep the commit local, do not push / open PR / mail the POC
        R_PR_STATUS="NOT CREATED - PUSH_CHANGES=false"; R_PR_DETAIL="committed locally in repos/$SAFE on branch $FEATURE_BRANCH, not pushed"
        log INFO "$RNAME: PUSH_CHANGES=false - commit kept local (git -C repos/$SAFE show)"; return 0
    fi
    if ! push_changes; then R_PR_STATUS=FAILED; R_PR_DETAIL="$R_PUSH_DETAIL"; inc TOTAL_PRS_FAILED; log ERROR "$RNAME: $R_PUSH_DETAIL"; return 1; fi
    log INFO "$RNAME: $R_PUSH_DETAIL"
    if ! is_true "$CREATE_PR"; then R_PR_STATUS="NOT CREATED - CREATE_PR=false"; R_PR_DETAIL="$R_PUSH_DETAIL"; return 0; fi
    build_pr_body
    case "$R_PROVIDER" in
        github) create_github_pr ;;
        bitbucket) create_bitbucket_pr ;;
        *) R_PR_STATUS=FAILED; R_PR_DETAIL="unsupported git provider for remote '$(one_line "$R_REMOTE_URL")' (GitHub and Bitbucket Cloud only)"; false ;;
    esac
    case "$R_PR_STATUS" in
        CREATED) inc TOTAL_PRS_CREATED; log INFO "$RNAME: PR #$R_PR_ID created - $R_PR_URL" ;;
        EXISTING) inc TOTAL_PRS_EXISTING; log INFO "$RNAME: existing PR #$R_PR_ID reused - $R_PR_URL" ;;
        *) inc TOTAL_PRS_FAILED; log ERROR "$RNAME: PR creation failed - $R_PR_DETAIL"; return 1 ;;
    esac
}

# ================================================================== e-mail (Azure Communication Services SMTP via curl)
mime_type() { case "${1,,}" in *.xlsx) echo application/vnd.openxmlformats-officedocument.spreadsheetml.sheet ;; *.zip) echo application/zip ;;
    *.txt|*.log) echo "text/plain; charset=UTF-8" ;; *.csv) echo text/csv ;; *.pdf) echo application/pdf ;; *) echo application/octet-stream ;; esac; }
b64_wrap() { base64 <"$1" | tr -d '\n' | fold -w 76; echo; }
encode_header() { printf '=?UTF-8?B?%s?=' "$(printf '%s' "$1" | base64 | tr -d '\n')"; }

# send_email_azure_smtp "TO_LIST" "CC_LIST" "SUBJECT" BODY_FILE [ATTACHMENT ...]
#   -> 0 sent | 1 failed (MAIL_ERR) | 3 not sent: TEST_MODE preview written to MAIL_PREVIEW
send_email_azure_smtp() {
    local to_list="$1" cc_list="$2" subject="$3" body="$4"; shift 4
    local -a to cc rcpt; local a mime raw rc=0 out boundary name missing="" host
    MAIL_ERR=""; MAIL_PREVIEW=""
    parse_emails "$to_list" to; local bad_to="$BAD_EMAILS"
    parse_emails "$cc_list" cc; local bad_cc="$BAD_EMAILS"
    [[ -n "$bad_to$bad_cc" ]] && log WARN "e-mail: ignoring invalid address(es): ${bad_to}${bad_to:+${bad_cc:+, }}${bad_cc}"
    ((${#to[@]} > 0)) || { MAIL_ERR="no valid To recipient${bad_to:+ (invalid: $bad_to)}"; return 1; }
    [[ -f "$body" ]] || { MAIL_ERR="mail body file missing"; return 1; }
    boundary="=_dockerupdate_$(date +%s)_$RANDOM$RANDOM"
    host="$(printf '%s' "${SMTP_FROM:-automation@localhost}" | sed 's/.*@//')"
    raw="$WORK/mail.raw.$RANDOM"; mime="$WORK/mail.eml.$RANDOM"
    {
        printf 'From: %s\n' "${SMTP_FROM:-}"
        printf 'To: %s\n' "$(IFS=,; printf '%s' "${to[*]}" | sed 's/,/, /g')"
        ((${#cc[@]} > 0)) && printf 'Cc: %s\n' "$(IFS=,; printf '%s' "${cc[*]}" | sed 's/,/, /g')"
        printf 'Subject: %s\n' "$(encode_header "$subject")"
        printf 'Date: %s\n' "$(LC_ALL=C date -R 2>/dev/null || LC_ALL=C date '+%a, %d %b %Y %H:%M:%S %z')"
        printf 'Message-ID: <%s.%s@%s>\n' "$(date +%s)" "$RANDOM$RANDOM" "$host"
        printf 'MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary="%s"\n\n' "$boundary"
        printf 'This is a multi-part message in MIME format.\n\n--%s\n' "$boundary"
        if [[ -n "${MAIL_HTML_FILE:-}" && -f "$MAIL_HTML_FILE" ]]; then   # text + HTML alternatives (tables render properly)
            printf 'Content-Type: multipart/alternative; boundary="%s_alt"\n\n--%s_alt\n' "$boundary" "$boundary"
            printf 'Content-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n'; b64_wrap "$body"
            printf '\n--%s_alt\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n' "$boundary"; b64_wrap "$MAIL_HTML_FILE"
            printf '\n--%s_alt--\n' "$boundary"
        else
            printf 'Content-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n'
            b64_wrap "$body"
        fi
        for a in "$@"; do
            [[ -n "$a" ]] || continue
            if [[ ! -f "$a" ]]; then missing+="${missing:+, }$(basename "$a")"; continue; fi
            name="$(basename "$a")"
            printf '\n--%s\nContent-Type: %s; name="%s"\nContent-Transfer-Encoding: base64\nContent-Disposition: attachment; filename="%s"\n\n' "$boundary" "$(mime_type "$name")" "$name" "$name"
            b64_wrap "$a"
        done
        printf '\n--%s--\n' "$boundary"
    } >"$raw"
    sed 's/$/\r/' "$raw" >"$mime"; rm -f "$raw"
    [[ -n "$missing" ]] && { log WARN "e-mail: attachment(s) not found and skipped: $missing"; MAIL_MISSING="$missing"; } || MAIL_MISSING=""
    if is_true "$TEST_MODE"; then
        mkdir -p "$OUTBOX"; MAIL_PREVIEW="$OUTBOX/$(safe_name "$subject" | cut -c1-80)-$RANDOM.eml"
        cp "$mime" "$MAIL_PREVIEW"; rm -f "$mime"; return 3
    fi
    [[ -n "${SMTP_USERNAME:-}" && -n "${SMTP_PASSWORD:-}" && -n "${SMTP_FROM:-}" ]] || { rm -f "$mime"; MAIL_ERR="SMTP_USERNAME, SMTP_PASSWORD and SMTP_FROM must be set"; return 1; }
    [[ "$SMTP_FROM" =~ $EMAIL_RE ]] || { rm -f "$mime"; MAIL_ERR="SMTP_FROM is not a valid address"; return 1; }
    for a in "${to[@]}" "${cc[@]}"; do rcpt+=(--mail-rcpt "$a"); done
    # credentials go through a curl config on stdin - never on the command line, never in logs; no --verbose
    out="$(printf 'user = %s\n' "$(cfg_quote "$SMTP_USERNAME:$SMTP_PASSWORD")" \
        | curl -sS --config - --url "smtp://$SMTP_HOST:$SMTP_PORT" --ssl-reqd --mail-from "$SMTP_FROM" "${rcpt[@]}" \
               --upload-file "$mime" --connect-timeout 20 --max-time "$SMTP_TIMEOUT" ${SMTP_CACERT:+--cacert "$SMTP_CACERT"} 2>&1)" || rc=$?
    rm -f "$mime"
    ((rc == 0)) && return 0
    case "$rc" in
        67) MAIL_ERR="SMTP authentication failed (535) - check SMTP_USERNAME / SMTP_PASSWORD" ;;
        6)  MAIL_ERR="cannot resolve SMTP host $SMTP_HOST" ;;
        7)  MAIL_ERR="cannot connect to $SMTP_HOST:$SMTP_PORT" ;;
        28) MAIL_ERR="SMTP timeout after ${SMTP_TIMEOUT}s" ;;
        35|60|77|58) MAIL_ERR="TLS error talking to $SMTP_HOST (curl exit $rc)" ;;
        64) MAIL_ERR="server did not offer STARTTLS (required)" ;;
        55) MAIL_ERR="SMTP server rejected the message or a recipient: $(one_line "$out" | cut -c1-150)" ;;
        *)  MAIL_ERR="SMTP send failed (curl exit $rc): $(one_line "$out" | cut -c1-150)" ;;
    esac
    return 1
}

send_poc_notification() {   # repository POC only, only after a successful (or reused) PR
    local poc src="" body="$WORK/poc_body.txt" rc=0
    if [[ "$R_PR_STATUS" != CREATED && "$R_PR_STATUS" != EXISTING ]]; then
        R_POC_STATUS="NOT REQUIRED"
        case "$R_PR_STATUS" in FAILED) R_POC_DETAIL="not sent - PR creation failed" ;; "NOT REQUIRED") if [[ -n "$R_ERROR" ]]; then R_POC_DETAIL="not sent - repository processing failed"; else R_POC_DETAIL="no validated Dockerfile changes"; fi ;; *) R_POC_DETAIL="not sent - PR status: $R_PR_STATUS" ;; esac
        R_POC_EMAIL="$RPOC_EMAIL"
        return 0
    fi
    poc="$RPOC_EMAIL"; src="$(basename "$CONFIG_FILE")"
    R_POC_EMAIL="$poc"
    if [[ -z "$poc" ]]; then R_POC_STATUS=PENDING; R_POC_DETAIL="PENDING - POC mapping not configured (POC_Email empty in $src)"; inc TOTAL_POC_EMAILS_PENDING; return 0; fi
    if ! is_true "$SEND_POC_EMAIL"; then R_POC_STATUS="NOT REQUIRED"; R_POC_DETAIL="SEND_POC_EMAIL=false"; return 0; fi
    {
        printf 'Hello%s,\n\nAn automated pull request updating Docker base images (%s) was raised for %s.\n' "${RPOC_NAME:+ $RPOC_NAME}" "$UPDATE_LABEL" "$RNAME"
        printf 'Please review, build, test, approve and merge it according to the team'"'"'s normal process.\n\n'
        printf '%-28s: %s\n' "Repository" "$RNAME" "Repository provider" "$(provider_label "$R_PROVIDER")" "Source branch" "$R_BRANCH" "Target branch" "$FEATURE_BRANCH (new feature branch)" \
            "Updated Dockerfiles" "$R_PR_DF_COUNT" "PR ID" "$R_PR_ID" "PR title" "$R_PR_TITLE" "PR URL" "$R_PR_URL" "PR status" "$R_PR_STATUS (${R_PR_STATE:-open})" \
            "Validation status" "PASSED for all included Dockerfiles"
        printf '\nImage changes:\n'
        LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r && $8 == "UPDATED" { printf "  - %s\n      %s  ->  %s\n", $2, $5, $6 }' "$IMAGES_TSV"
        if LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r && ($8 == "ROLLED BACK" || $8 == "FAILED") { f = 1 } END { exit !f }' "$IMAGES_TSV"; then
            printf '\nNot included in the PR:\n'
            LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r && ($8 == "ROLLED BACK" || $8 == "FAILED") { printf "  - %s  %s  %s - %s\n", $2, $3, $8, $9 }' "$IMAGES_TSV"
        fi
        printf '\nThe detailed report is attached.\n\nRegards,\nDevOps Automation\n'
    } >"$body"
    send_email_azure_smtp "$poc" "" "Action Required: Docker Base Image Version Update PR - $RNAME" "$body" "$R_REPORT_FILE" || rc=$?
    case "$rc" in
        0) R_POC_STATUS=SENT; R_POC_DETAIL="POC email sent successfully (recipient from $src)"; inc TOTAL_POC_EMAILS_SENT; log INFO "$RNAME: POC e-mail sent" ;;
        3) R_POC_STATUS="NOT SENT - TEST_MODE"; R_POC_DETAIL="preview: $MAIL_PREVIEW" ;;
        *) R_POC_STATUS=FAILED; R_POC_DETAIL="POC email failed: $MAIL_ERR"; inc TOTAL_POC_EMAILS_FAILED; log ERROR "$RNAME: POC e-mail failed - $MAIL_ERR" ;;
    esac
    return 0
}

# ================================================================== reports
fmt_table() {   # stdin: US separated rows, first row = headers -> aligned " | " table with a dash rule under the header
    LC_ALL=C awk -F'\037' '
        { rows[NR] = $0; if (NF > nf) nf = NF; for (i = 1; i <= NF; i++) if (length($i) > w[i]) w[i] = length($i) }
        function pad(s, n) { while (length(s) < n) s = s " "; return s }
        function line(r,   i, o, c, k) { k = split(r, c, "\037"); o = ""; for (i = 1; i <= nf; i++) o = o (i > 1 ? " | " : "") pad(i <= k ? c[i] : "", w[i]); sub(/ +$/, "", o); return o }
        END { if (NR == 0) exit; print line(rows[1]); t = 0; for (i = 1; i <= nf; i++) t += w[i] + (i > 1 ? 3 : 0); s = ""; for (k = 0; k < t; k++) s = s "-"; print s
              for (r = 2; r <= NR; r++) print line(rows[r]) }'
}
RULE_EQ="=========================================================================="
RULE_DASH="--------------------------------------------------------------------------"
kv() { if ((${#1} >= 35)); then printf '%s : %s\n' "$1" "$2"; else printf '%-35s: %s\n' "$1" "$2"; fi; }

generate_repository_txt_report() {   # -> $REPORT_ROOT/<repo>/<repo>-dockerfile-update-report.txt (always written)
    local dir="$REPORT_ROOT/$SAFE"
    mkdir -p "$dir" || { log ERROR "$RNAME: cannot create $dir"; return 1; }
    R_REPORT_FILE="$dir/$SAFE-dockerfile-update-report.txt"
    {
        printf 'DOCKER IMAGE VERSION UPDATE REPORT\n%s\n' "$RULE_EQ"
        kv "Repository" "$RNAME"; kv "Script Type" "$SCRIPT_TYPE"; kv "Generated" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        [[ -n "$R_ERROR" ]] && kv "Processing status" "FAILED - $R_ERROR"
        printf '\nDETAILED IMAGE RESULTS\n%s\n' "$RULE_DASH"
        if LC_ALL=C awk -F'\037' -v r="$RNAME" '$1 == r { f = 1 } END { exit !f }' "$IMAGES_TSV"; then
            { printf 'Dockerfile Location\037Docker Image\037Docker Provider\037Old Version\037New Version\037Script Type\037Status\n'
              LC_ALL=C awk -F'\037' -v OFS='\037' -v r="$RNAME" '$1 == r { print $2, $3, $4, $5, $6, $7, $8 " - " $9 }' "$IMAGES_TSV"; } | fmt_table
        elif [[ -n "$R_ERROR" ]]; then echo "(repository could not be processed: $R_ERROR)"
        else echo "(no Dockerfile with a FROM instruction found)"; fi
        printf '\nREPOSITORY SUMMARY\n%s\n' "$RULE_DASH"
        kv "Repository name" "$RNAME"
        kv "Total Dockerfiles discovered" "$R_DF_DISCOVERED"; kv "Total Dockerfiles successfully updated" "$R_DF_UPDATED"
        kv "Total Dockerfiles failed" "$R_DF_FAILED"; kv "Total Dockerfiles skipped" "$R_DF_SKIPPED"
        printf '\n'
        kv "Total Docker images processed" "$R_IMG_PROCESSED"; kv "Total images updated" "$R_IMG_UPDATED"
        kv "Total images failed" "$R_IMG_FAILED"; kv "Total images skipped" "$R_IMG_SKIPPED"
        kv "Number of rollback operations performed" "$R_ROLLBACKS"
        printf '\nPULL REQUEST DETAILS\n%s\n' "$RULE_DASH"
        kv "Repository type" "$(provider_label "$R_PROVIDER")"; kv "Source branch" "${R_BRANCH:--}"; kv "Target branch" "$FEATURE_BRANCH"
        kv "PR title" "$PR_TITLE"; kv "PR ID" "${R_PR_ID:-NOT CREATED}"; kv "PR URL" "${R_PR_URL:-NOT CREATED}"
        kv "PR status" "$R_PR_STATUS${R_PR_DETAIL:+ - $R_PR_DETAIL}"; kv "Dockerfiles included in PR" "$( [[ "$R_PR_STATUS" == CREATED || "$R_PR_STATUS" == EXISTING ]] && echo "$R_PR_DF_COUNT" || echo 0)"
        if [[ -s "$NOTES" ]]; then printf '\nNOTES\n%s\n' "$RULE_DASH"; sed 's/^/  - /' "$NOTES"; fi
    } >"$R_REPORT_FILE" || { log ERROR "$RNAME: writing $R_REPORT_FILE failed"; return 1; }
    log INFO "$RNAME: report ${R_REPORT_FILE#"$REPORT_ROOT"/}"
}

record_repo() {   # one row per repository for the consolidated reports
    local f v=()
    for f in "$RNAME" "$(provider_label "$R_PROVIDER")" "$R_LINK_SHOWN" "${R_BRANCH:--}" "$FEATURE_BRANCH" \
             "$R_DF_DISCOVERED" "$R_DF_UPDATED" "$R_DF_SKIPPED" "$R_DF_FAILED" "$R_IMG_PROCESSED" "$R_IMG_UPDATED" "$R_IMG_SKIPPED" "$R_IMG_FAILED" \
             "$R_ROLLBACKS" "$R_CACHE_HITS" "$R_CACHE_MISSES" "$R_PR_STATUS" "${R_PR_ID:-NOT CREATED}" "${R_PR_URL:-NOT CREATED}" "$PR_TITLE" \
             "$( [[ "$R_PR_STATUS" == CREATED || "$R_PR_STATUS" == EXISTING ]] && echo "$R_PR_DF_COUNT" || echo 0)" "${R_POC_EMAIL:-NOT CONFIGURED}" "$R_POC_STATUS" \
             "${R_POC_DETAIL:--}" "$( [[ -n "$R_ERROR" ]] && echo FAILED || echo OK)" "${R_ERROR:--}" "${R_PR_DETAIL:--}" "${R_REPORT_FILE#"$REPORT_ROOT"/}"; do
        v+=("$(one_line "$f")")
    done
    (IFS=$SEP; printf '%s\n' "${v[*]}") >>"$REPOS_TSV"
}

generate_consolidated_txt_report() {
    local h
    {
        printf 'DOCKER IMAGE %s UPDATE - CONSOLIDATED REPORT\n%s\n' "$SCRIPT_TYPE" "$RULE_EQ"
        kv "Script Type" "$SCRIPT_TYPE"; kv "Generated" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; kv "Run started" "$RUN_TS"
        kv "Mode" "$(is_true "$TEST_MODE" && echo "TEST_MODE " )$(is_true "$DRY_RUN" && echo "DRY_RUN " )$( ! is_true "$TEST_MODE" && ! is_true "$DRY_RUN" && echo LIVE)"
        kv "Docker Hub" "$HUB_AUTH_STATE"
        [[ -n "$NODE_LTS_SOURCE" ]] && kv "Node.js LTS source" "$NODE_LTS_SOURCE"
        printf '\nEXECUTION SUMMARY\n%s\n' "$RULE_DASH"
        build_execution_summary; summary_text
        printf '\nDETAILED COUNTERS\n%s\n' "$RULE_DASH"
        kv "Total repositories processed" "$TOTAL_REPOS_PROCESSED"; kv "Total repositories with updates" "$TOTAL_REPOS_WITH_UPDATES"
        kv "Total repositories without updates" "$TOTAL_REPOS_WITHOUT_UPDATES"; kv "Total repositories failed" "$TOTAL_REPOS_FAILED"
        kv "Total Dockerfiles discovered" "$TOTAL_DOCKERFILES_DISCOVERED"; kv "Total Dockerfiles updated" "$TOTAL_DOCKERFILES_UPDATED"
        kv "Total Dockerfiles skipped" "$TOTAL_DOCKERFILES_SKIPPED"; kv "Total Dockerfiles failed" "$TOTAL_DOCKERFILES_FAILED"
        kv "Total Docker images processed" "$TOTAL_IMAGES_PROCESSED"; kv "Total images updated" "$TOTAL_IMAGES_UPDATED"
        kv "Total images skipped" "$TOTAL_IMAGES_SKIPPED"; kv "Total images failed (incl. rolled back)" "$TOTAL_IMAGES_FAILED"
        kv "Total rollbacks" "$TOTAL_ROLLBACKS"; kv "Registry cache hits" "$REGISTRY_CACHE_HITS"; kv "Registry cache misses" "$REGISTRY_CACHE_MISSES"
        kv "Total PRs created" "$TOTAL_PRS_CREATED"; kv "Total existing PRs reused" "$TOTAL_PRS_EXISTING"
        kv "Total PR creation failures" "$TOTAL_PRS_FAILED"; kv "Total repositories - PR not required" "$TOTAL_PRS_NOT_REQUIRED"
        kv "POC emails sent / failed / pending" "$TOTAL_POC_EMAILS_SENT / $TOTAL_POC_EMAILS_FAILED / $TOTAL_POC_EMAILS_PENDING"
        printf '\nREPOSITORY-WISE SUMMARY\n%s\n' "$RULE_DASH"
        if [[ -s "$REPOS_TSV" ]]; then
            { printf 'Repository\037Type\037Target\037DF found\037DF upd\037DF skip\037DF fail\037Img\037Img upd\037Img skip\037Img fail\037Rollbacks\037Status\n'
              LC_ALL=C awk -F'\037' -v OFS='\037' '{ print $1, $2, $4, $6, $7, $8, $9, $10, $11, $12, $13, $14, ($25 == "OK" ? "OK" : "FAILED - " $26) }' "$REPOS_TSV"; } | fmt_table
        else echo "(no repositories processed)"; fi
        printf '\nDOCKERFILE-LEVEL UPDATE DETAILS\n%s\n' "$RULE_DASH"
        if [[ -s "$IMAGES_TSV" ]]; then
            { printf 'Repository\037Dockerfile Location\037Docker Image\037Docker Provider\037Old Version\037New Version\037Script Type\037Status\n'
              LC_ALL=C awk -F'\037' -v OFS='\037' '{ print $1, $2, $3, $4, $5, $6, $7, $8 " - " $9 }' "$IMAGES_TSV"; } | fmt_table
        else echo "(no Docker images processed)"; fi
        printf '\nPULL REQUEST DETAILS\n%s\n' "$RULE_DASH"
        if [[ -s "$REPOS_TSV" ]]; then
            { printf 'Repository\037Type\037Source branch\037Target branch\037PR ID\037PR status\037Dockerfiles\037PR URL / details\n'
              LC_ALL=C awk -F'\037' -v OFS='\037' '{ print $1, $2, $4, $5, $18, $17, $21, ($19 == "NOT CREATED" ? $27 : $19) }' "$REPOS_TSV"; } | fmt_table
        fi
        printf '\nPOC EMAIL NOTIFICATION DETAILS\n%s\n' "$RULE_DASH"
        if [[ -s "$REPOS_TSV" ]]; then
            { printf 'Repository\037POC email\037Status\037Details\n'; LC_ALL=C awk -F'\037' -v OFS='\037' '{ print $1, $22, $23, $24 }' "$REPOS_TSV"; } | fmt_table
        fi
        printf '\nOVERALL EXECUTION FAILURES\n%s\n' "$RULE_DASH"
        h="$( { LC_ALL=C awk -F'\037' '$25 != "OK" { printf "  - %s: repository processing failed - %s\n", $1, $26 }
                                       $17 == "FAILED" { printf "  - %s: PR creation failed - %s\n", $1, $27 }
                                       $23 == "FAILED" { printf "  - %s: %s\n", $1, $24 }' "$REPOS_TSV"
               LC_ALL=C awk -F'\037' '$8 == "FAILED" || $8 == "ROLLED BACK" { printf "  - %s: %s %s - %s - %s\n", $1, $2, $3, $8, $9 }' "$IMAGES_TSV"
               LC_ALL=C awk -F'\037' '{ printf "  - %s: %s\n", $1, $2 }' "$FAILURES_TXT"; } )"
        if [[ -n "$h" ]]; then printf '%s\n' "$h"; else echo "  None"; fi
        printf '\nREPORT FILES\n%s\n' "$RULE_DASH"
        LC_ALL=C awk -F'\037' '{ printf "  - %s\n", $28 }' "$REPOS_TSV"
        printf '  - %s\n' "$(basename "$CONSOLIDATED_XLSX")" "$(basename "$CONSOLIDATED_TXT")"
    } >"$CONSOLIDATED_TXT" || return 1
    log INFO "consolidated TXT report: $CONSOLIDATED_TXT"
}

generate_consolidated_excel_report() {
    ((EXCEL_OK)) || { log WARN "Excel report skipped (python3/openpyxl missing)"; return 1; }
    "$PYTHON" - "$REPOS_TSV" "$IMAGES_TSV" "$CONSOLIDATED_XLSX" "$SCRIPT_TYPE" "$RUN_TS" <<'PY' || return 1
import sys
from datetime import datetime, timezone
from openpyxl import Workbook
from openpyxl.styles import Font, PatternFill, Alignment
from openpyxl.utils import get_column_letter

repos_tsv, images_tsv, out, script_type, run_ts = sys.argv[1:6]
US = "\x1f"
def rows(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return [l.rstrip("\n").split(US) for l in fh if l.strip()]
repos, images = rows(repos_tsv), rows(images_tsv)
generated = datetime.now(timezone.utc).replace(tzinfo=None)
fills = {"UPDATED": "C6EFCE", "CREATED": "C6EFCE", "EXISTING": "DDEBF7", "SENT": "C6EFCE", "OK": "C6EFCE",
         "FAILED": "FFC7CE", "ROLLED BACK": "FFEB9C", "PENDING": "FFEB9C", "SKIPPED": "EDEDED", "NOT REQUIRED": "EDEDED"}
wb = Workbook()

def sheet(ws, title, headers, data, status_cols=(), url_cols=(), int_cols=()):
    ws.title = title
    ws.cell(row=1, column=1, value=f"{title} - Docker {script_type} Update").font = Font(bold=True, size=14)
    c = ws.cell(row=2, column=1, value=generated); c.number_format = "yyyy-mm-dd hh:mm:ss \"UTC\""
    ws.cell(row=2, column=2, value=f"run started {run_ts}")
    hdr = 3
    for i, h in enumerate(headers, 1):
        cell = ws.cell(row=hdr, column=i, value=h)
        cell.font = Font(bold=True, color="FFFFFF"); cell.fill = PatternFill("solid", fgColor="305496")
        cell.alignment = Alignment(vertical="center", wrap_text=True)
    for r, row in enumerate(data, hdr + 1):
        for i, v in enumerate(row, 1):
            if i in int_cols:
                try: v = int(v)
                except ValueError: pass
            cell = ws.cell(row=r, column=i, value=v)
            if i in url_cols and isinstance(v, str) and v.startswith("http"):
                cell.hyperlink = v; cell.font = Font(color="0563C1", underline="single")
            if i in status_cols and isinstance(v, str):
                key = next((k for k in fills if v.upper().startswith(k)), None)
                if key: cell.fill = PatternFill("solid", fgColor=fills[key])
    last = hdr + max(len(data), 0)
    ws.auto_filter.ref = f"A{hdr}:{get_column_letter(len(headers))}{max(last, hdr)}"
    ws.freeze_panes = ws.cell(row=hdr + 1, column=1)
    for i, h in enumerate(headers, 1):
        width = max([len(str(h))] + [len(str(r[i - 1])) for r in data if len(r) >= i]) + 2
        ws.column_dimensions[get_column_letter(i)].width = min(max(width, 10), 80)
    ws.column_dimensions["A"].width = max(ws.column_dimensions["A"].width, 22)
    if not data:
        ws.cell(row=hdr + 1, column=1, value="(no data)")

# repos.tsv columns: 0 name 1 type 2 link 3 target 4 feature 5 df_disc 6 df_upd 7 df_skip 8 df_fail 9 img 10 img_upd 11 img_skip
# 12 img_fail 13 rollbacks 14 hits 15 misses 16 pr_status 17 pr_id 18 pr_url 19 pr_title 20 pr_dfs 21 poc 22 poc_status 23 poc_detail
# 24 repo_status 25 repo_error 26 pr_detail 27 report
sheet(wb.active, "Repository Summary",
      ["Repository", "Repository Type", "Dockerfiles Discovered", "Dockerfiles Updated", "Dockerfiles Skipped", "Dockerfiles Failed",
       "Images Processed", "Images Updated", "Images Skipped", "Images Failed", "Rollbacks", "PR ID", "PR URL", "PR Status",
       "POC Email", "POC Notification Status", "Repository Status"],
      [[r[0], r[1], r[5], r[6], r[7], r[8], r[9], r[10], r[11], r[12], r[13], r[17], r[18], r[16], r[21], r[22],
        r[24] if r[24] == "OK" else f"FAILED - {r[25]}"] for r in repos],
      status_cols=(14, 16, 17), url_cols=(13,), int_cols=(3, 4, 5, 6, 7, 8, 9, 10, 11))
sheet(wb.create_sheet(), "Detailed Docker Image Updates",
      ["Repository", "Dockerfile Location", "Docker Image", "Docker Provider", "Old Version", "New Version", "Update Type", "Status", "Remarks / Failure Reason"],
      [r[:9] for r in images], status_cols=(8,))
sheet(wb.create_sheet(), "PR Details",
      ["Repository", "Repository Type", "Source Branch", "Target Branch (feature)", "PR ID", "PR Title", "PR URL", "PR Status", "Dockerfiles Included", "Details"],
      [[r[0], r[1], r[3], r[4], r[17], r[19], r[18], r[16], r[20], r[26]] for r in repos],
      status_cols=(8,), url_cols=(7,), int_cols=(9,))
wb.save(out)
PY
    log INFO "consolidated Excel report: $CONSOLIDATED_XLSX"
}

create_reports_zip() {   # zip of the consolidated TXT + every per-repository TXT (team e-mail attachment)
    [[ -n "$PYTHON" ]] || return 1
    "$PYTHON" - "$REPORT_ROOT" "$REPORTS_ZIP" "$CONSOLIDATED_TXT" "$REPOS_TSV" <<'PY' || return 1
import os, sys, zipfile
root, out, consolidated, repos_tsv = sys.argv[1:5]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    if os.path.isfile(consolidated):
        z.write(consolidated, "Vulnerability-Reports/" + os.path.basename(consolidated))
    with open(repos_tsv, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            rel = line.rstrip("\n").split("\x1f")[-1]
            p = os.path.join(root, rel)
            if rel and os.path.isfile(p):
                z.write(p, "Vulnerability-Reports/" + rel)
PY
}

# ================================================================== execution summary (console, consolidated TXT, team e-mail)
box_table() {   # stdin: US separated rows, first row = header -> bordered text table (numbers right-aligned)
    LC_ALL=C awk -F'\037' '
        function rep(c, n,   o) { o = ""; while (n-- > 0) o = o c; return o }
        function sep(   i, o) { o = "+"; for (i = 1; i <= nf; i++) o = o rep("-", w[i] + 2) "+"; return o }
        function line(r,   c, k, i, o, v, pad) { k = split(r, c, "\037"); o = "|"
            for (i = 1; i <= nf; i++) { v = (i <= k ? c[i] : ""); pad = w[i] - length(v)
                if (v ~ /^[0-9]+$/) o = o " " rep(" ", pad) v " |"; else o = o " " v rep(" ", pad) " |" }
            return o }
        { rows[NR] = $0; if (NF > nf) nf = NF; for (i = 1; i <= NF; i++) if (length($i) > w[i]) w[i] = length($i) }
        END { if (!NR) exit; print sep(); print line(rows[1]); print sep(); for (r = 2; r <= NR; r++) print line(rows[r]); print sep() }'
}
html_table() {   # stdin: US separated rows, first row = header -> HTML table (inline styles for Outlook / Gmail)
    LC_ALL=C awk -F'\037' '
        function esc(v) { gsub(/&/, "\\&amp;", v); gsub(/</, "\\&lt;", v); gsub(/>/, "\\&gt;", v); return v }
        function color(v) { if (v ~ /^(UPDATED|CREATED|EXISTING|SENT|OK)/) return "#C6EFCE"; if (v ~ /^(FAILED|ROLLED BACK)/) return "#FFC7CE"; return "" }
        BEGIN { print "<table style=\"border-collapse:collapse;font-family:Segoe UI,Arial,sans-serif;font-size:13px;margin:4px 0 14px 0\">" }
        NR == 1 { printf "<tr>"; for (i = 1; i <= NF; i++) printf "<th style=\"border:1px solid #8EA9DB;background:#305496;color:#fff;padding:5px 10px;text-align:left\">%s</th>", esc($i); print "</tr>"; next }
        { printf "<tr>"
          for (i = 1; i <= NF; i++) { v = $i; bg = color(v); al = (v ~ /^[0-9]+$/ ? "right" : "left")
              cell = esc(v); if (v ~ /^https?:\/\//) cell = "<a href=\"" esc(v) "\">" esc(v) "</a>"
              if (i == 1 && first_bold) cell = "<b>" cell "</b>"
              printf "<td style=\"border:1px solid #BFBFBF;padding:5px 10px;text-align:%s%s\">%s</td>", al, (bg != "" ? ";background:" bg : ""), cell }
          print "</tr>" }
        END { print "</table>" }' first_bold="${1:-0}"
}
on_off() { is_true "$1" && echo on || echo off; }
run_mode() {
    local m="LIVE"; is_true "$TEST_MODE" && m="TEST_MODE"; is_true "$DRY_RUN" && m="DRY_RUN"
    printf '%s | push=%s | PR=%s | POC mail=%s | team mail=%s' "$m" "$(on_off "$PUSH_CHANGES")" "$(on_off "$CREATE_PR")" "$(on_off "$SEND_POC_EMAIL")" "$(on_off "$SEND_TEAM_EMAIL")"
}

build_execution_summary() {   # -> $RUN_DIR/sum_{main,pr,repo}.tsv and $RUN_DIR/issues.txt from the collected counters/data
    {
        printf 'Item\037Total\037Updated\037Skipped / no update\037Failed\n'
        printf 'Repositories\037%s\037%s\037%s\037%s\n' "$TOTAL_REPOS_PROCESSED" "$TOTAL_REPOS_WITH_UPDATES" "$TOTAL_REPOS_WITHOUT_UPDATES" "$TOTAL_REPOS_FAILED"
        printf 'Dockerfiles\037%s\037%s\037%s\037%s\n' "$TOTAL_DOCKERFILES_DISCOVERED" "$TOTAL_DOCKERFILES_UPDATED" "$TOTAL_DOCKERFILES_SKIPPED" "$TOTAL_DOCKERFILES_FAILED"
        printf 'Docker images\037%s\037%s\037%s\037%s\n' "$TOTAL_IMAGES_PROCESSED" "$TOTAL_IMAGES_UPDATED" "$TOTAL_IMAGES_SKIPPED" "$TOTAL_IMAGES_FAILED"
    } >"$RUN_DIR/sum_main.tsv"
    {
        printf 'Total PRs\037Created\037Existing (updated)\037Failed\037Not required\037Repositories updated\n'
        printf '%s\037%s\037%s\037%s\037%s\037%s\n' "$((TOTAL_PRS_CREATED + TOTAL_PRS_EXISTING))" "$TOTAL_PRS_CREATED" "$TOTAL_PRS_EXISTING" "$TOTAL_PRS_FAILED" "$TOTAL_PRS_NOT_REQUIRED" "$TOTAL_REPOS_WITH_UPDATES"
    } >"$RUN_DIR/sum_pr.tsv"
    {
        printf 'Repository\037Source branch\037Dockerfiles\037Dockerfiles updated\037Images updated\037Images skipped\037Images failed\037PR status\037PR URL\n'
        LC_ALL=C awk -F'\037' -v OFS='\037' '{ st = ($25 == "OK" ? $17 : "FAILED"); print $1, $4, $6, $7, $11, $12, $13, st, ($19 ~ /^http/ ? $19 : "-") }' "$REPOS_TSV"
    } >"$RUN_DIR/sum_repo.tsv"
    {   # every issue during the run, one line each
        LC_ALL=C awk -F'\037' '$25 != "OK" { printf "%s: repository not processed - %s\n", $1, $26 }
                               $17 == "FAILED" { printf "%s: PR failed - %s\n", $1, $27 }
                               $23 == "FAILED" { printf "%s: %s\n", $1, $24 }' "$REPOS_TSV"
        LC_ALL=C awk -F'\037' '$8 == "FAILED" || $8 == "ROLLED BACK" { printf "%s: %s %s - %s - %s\n", $1, $2, $3, $8, $9 }' "$IMAGES_TSV"
        LC_ALL=C awk -F'\037' '{ printf "%s: %s\n", $1, $2 }' "$FAILURES_TXT"
        [[ "$TEAM_EMAIL_STATUS" == FAILED ]] && printf 'team e-mail failed: %s\n' "$TEAM_EMAIL_DETAILS"
        ((TOTAL_REPORT_FAILURES > 0)) && printf 'report generation failures: %s\n' "$TOTAL_REPORT_FAILURES"
    } | awk '!s[$0]++' >"$RUN_DIR/issues.txt"
}

summary_text() {   # summary_text [with_repos] -> plain-text summary (console, consolidated TXT, team e-mail text part)
    local n
    printf 'Script type : %s\nRun (UTC)   : %s\nMode        : %s\n\n' "$SCRIPT_TYPE" "$RUN_TS" "$(run_mode)"
    box_table <"$RUN_DIR/sum_main.tsv"
    printf '\nPULL REQUESTS\n'; box_table <"$RUN_DIR/sum_pr.tsv"
    if [[ "${1:-}" == with_repos && -s "$REPOS_TSV" ]]; then printf '\nPER REPOSITORY\n'; box_table <"$RUN_DIR/sum_repo.tsv"; fi
    n="$(grep -c . "$RUN_DIR/issues.txt" || true)"
    printf '\nISSUES DURING UPDATE (%s)%s\n' "$n" "$( ((TOTAL_ROLLBACKS > 0)) && printf ' - rollbacks: %s' "$TOTAL_ROLLBACKS")"
    if ((n == 0)); then echo "  None"
    else head -n 25 "$RUN_DIR/issues.txt" | sed 's/^/  - /'; ((n > 25)) && echo "  ... and $((n - 25)) more - see the consolidated report"; fi
    return 0
}

summary_html() {   # -> HTML version of summary_text with_repos (team e-mail)
    local n
    n="$(grep -c . "$RUN_DIR/issues.txt" || true)"
    printf '<p style="font-family:Segoe UI,Arial,sans-serif;font-size:13px"><b>Script type:</b> %s &nbsp; <b>Run (UTC):</b> %s<br><b>Mode:</b> %s</p>\n' "$SCRIPT_TYPE" "$RUN_TS" "$(run_mode)"
    printf '<h3 style="font-family:Segoe UI,Arial,sans-serif;margin:10px 0 4px">Summary</h3>\n'; html_table 1 <"$RUN_DIR/sum_main.tsv"
    printf '<h3 style="font-family:Segoe UI,Arial,sans-serif;margin:10px 0 4px">Pull requests</h3>\n'; html_table <"$RUN_DIR/sum_pr.tsv"
    if [[ -s "$REPOS_TSV" ]]; then printf '<h3 style="font-family:Segoe UI,Arial,sans-serif;margin:10px 0 4px">Per repository</h3>\n'; html_table 1 <"$RUN_DIR/sum_repo.tsv"; fi
    printf '<h3 style="font-family:Segoe UI,Arial,sans-serif;margin:10px 0 4px">Issues during update (%s)%s</h3>\n' "$n" "$( ((TOTAL_ROLLBACKS > 0)) && printf ' - rollbacks: %s' "$TOTAL_ROLLBACKS")"
    if ((n == 0)); then echo '<p style="font-family:Segoe UI,Arial,sans-serif;font-size:13px">None</p>'
    else { printf 'Issue\n'; head -n 25 "$RUN_DIR/issues.txt"; } | html_table; ((n > 25)) && printf '<p>... and %s more - see the consolidated report</p>\n' "$((n - 25))"; fi
    return 0
}

send_team_report_email() {   # one e-mail to MAIL_TO / MAIL_CC after all repositories (text + HTML tables)
    local body="$WORK/team_body.txt" html="$WORK/team_body.html" rc=0 subject
    if ! is_true "$SEND_TEAM_EMAIL"; then TEAM_EMAIL_STATUS="NOT REQUIRED"; TEAM_EMAIL_DETAILS="SEND_TEAM_EMAIL=false"; return 0; fi
    if [[ -z "${MAIL_TO// /}" ]]; then TEAM_EMAIL_STATUS="NOT CONFIGURED"; TEAM_EMAIL_DETAILS="MAIL_TO is empty"; log WARN "team e-mail skipped: MAIL_TO is empty"; return 0; fi
    subject="Docker Base Image $UPDATE_LABEL Update Report - $RUN_DATE ($TOTAL_REPOS_WITH_UPDATES/$TOTAL_REPOS_PROCESSED repositories updated, $TOTAL_IMAGES_UPDATED images, $((TOTAL_PRS_CREATED + TOTAL_PRS_EXISTING)) PRs)"
    {
        printf 'Hello team,\n\nDocker base image %s update run completed.\n\n' "$UPDATE_LABEL"
        summary_text with_repos
        printf '\nATTACHED REPORTS\n  - %s (Excel: summary, image details, PR details)\n  - %s (%s repository TXT reports + consolidated TXT report)\n' "$(basename "$CONSOLIDATED_XLSX")" "$(basename "$REPORTS_ZIP")" "$TOTAL_REPOS_PROCESSED"
        printf '\nRegards,\nDevOps Automation\n'
    } >"$body"
    {
        printf '<!DOCTYPE html><html><body style="font-family:Segoe UI,Arial,sans-serif;font-size:13px;color:#222">\n'
        printf '<p>Hello team,</p><p>Docker base image <b>%s</b> update run completed.</p>\n' "$UPDATE_LABEL"
        summary_html
        printf '<h3 style="margin:10px 0 4px">Attached reports</h3><ul><li>%s (Excel: summary, image details, PR details)</li><li>%s (%s repository TXT reports + consolidated TXT report)</li></ul>\n' "$(basename "$CONSOLIDATED_XLSX")" "$(basename "$REPORTS_ZIP")" "$TOTAL_REPOS_PROCESSED"
        printf '<p>Regards,<br>DevOps Automation</p></body></html>\n'
    } >"$html"
    MAIL_HTML_FILE="$html"
    send_email_azure_smtp "$MAIL_TO" "$MAIL_CC" "$subject" "$body" "$CONSOLIDATED_XLSX" "$REPORTS_ZIP" || rc=$?   # 2 attachments only
    MAIL_HTML_FILE=""
    case "$rc" in
        0) TEAM_EMAIL_STATUS=SENT; TEAM_EMAIL_DETAILS="sent to MAIL_TO${MAIL_CC:+/MAIL_CC}${MAIL_MISSING:+ (missing attachments: $MAIL_MISSING)}"; inc TOTAL_TEAM_EMAILS_SENT; log INFO "team e-mail sent" ;;
        3) TEAM_EMAIL_STATUS="NOT SENT - TEST_MODE"; TEAM_EMAIL_DETAILS="preview: $MAIL_PREVIEW" ;;
        *) TEAM_EMAIL_STATUS=FAILED; TEAM_EMAIL_DETAILS="$MAIL_ERR"; inc TOTAL_TEAM_EMAILS_FAILED; log ERROR "team e-mail failed: $MAIL_ERR" ;;
    esac
}

print_execution_summary() {   # console
    build_execution_summary
    {
        printf '\n%s\n DOCKER %s UPDATE - EXECUTION SUMMARY\n%s\n' "$RULE_EQ" "$SCRIPT_TYPE" "$RULE_EQ"
        summary_text
        printf '\nTeam e-mail : %s%s\nReports     : %s\n%s\n' "$TEAM_EMAIL_STATUS" "${TEAM_EMAIL_DETAILS:+ ($TEAM_EMAIL_DETAILS)}" "$REPORT_ROOT" "$RULE_EQ"
    } >&2
}

# ================================================================== one repository
process_repo() {   # process_repo NAME LINK TOKEN_NAME POC_EMAIL POC_NAME
    local name="$1" link="$2" tokname="$3" rel
    RNAME="$name"; RPOC_EMAIL="$4"; RPOC_NAME="${5:-}"; SAFE="$(safe_name "$name")"; REPO_DIR="$REPOS_DIR/$SAFE"
    NOTES="$WORK/notes"; TECHS="$WORK/techs"; CHANGED_FILES="$WORK/changed"; : >"$NOTES"; : >"$TECHS"; : >"$CHANGED_FILES"
    R_DF_DISCOVERED=0 R_DF_UPDATED=0 R_DF_SKIPPED=0 R_DF_FAILED=0 R_IMG_PROCESSED=0 R_IMG_UPDATED=0 R_IMG_SKIPPED=0 R_IMG_FAILED=0
    R_ROLLBACKS=0 R_CACHE_HITS=0 R_CACHE_MISSES=0 R_ROLLBACK_FAILED=0 R_PR_DF_COUNT=0
    R_ERROR=""; R_BRANCH=""; R_PROVIDER=unknown; R_TOKEN=""; R_AUTH=""; R_LINK="$link"; R_REMOTE_URL="$link"; R_REPORT_FILE=""
    R_PR_STATUS="NOT REQUIRED"; R_PR_ID=""; R_PR_URL=""; R_PR_STATE=""; R_PR_TITLE="$PR_TITLE"; R_PR_DETAIL=""
    R_POC_EMAIL=""; R_POC_STATUS="NOT REQUIRED"; R_POC_DETAIL=""
    R_LINK_SHOWN="$(printf '%s' "$link" | sed -E 's#(https?://)[^/@]+@#\1#')"
    inc TOTAL_REPOS_PROCESSED
    log INFO "$name: processing ($UPDATE_LABEL)"

    if [[ -z "$link" ]]; then R_ERROR="Repo_Link is empty in $(basename "$CONFIG_FILE")"
    else
        detect_git_provider "$link"; R_PROVIDER="$GP_KIND"
        # credentials: Token_Name column (existing behaviour) > REPO_GITHUB_TOKEN for GitHub; BITBUCKET_* for Bitbucket
        if [[ -n "$tokname" ]]; then
            if [[ "$tokname" =~ ^[A-Z][A-Z0-9_]*$ && ( "$tokname" == *TOKEN* || "$tokname" == *PAT* ) ]]; then R_TOKEN="${!tokname:-}"
                [[ -n "$R_TOKEN" ]] || R_ERROR="token variable $tokname is not set (Jenkins credential / environment)"
            else R_ERROR="Token_Name '$tokname' is not a valid token variable name"; fi
        elif [[ "$R_PROVIDER" == github ]]; then R_TOKEN="${REPO_GITHUB_TOKEN:-}"; fi
        if [[ -z "$R_ERROR" ]]; then
            if [[ "$R_PROVIDER" == bitbucket ]]; then
                [[ -n "${BITBUCKET_PASSWORD:-}" ]] && R_AUTH="$(basic_b64 "$BITBUCKET_GIT_USER" "$BITBUCKET_PASSWORD")"
            elif [[ -n "$R_TOKEN" ]]; then R_AUTH="$(basic_b64 x-access-token "$R_TOKEN")"; fi
        fi
    fi
    if [[ -z "$R_ERROR" ]]; then
        if R_BRANCH="$(choose_branch "$R_AUTH" "$link")"; then
            rm -rf "$REPO_DIR"
            if git_run "$R_AUTH" "$link" clone -q --depth 1 --branch "$R_BRANCH" "$link" "$REPO_DIR" 2>"$WORK/git.err"; then
                R_REMOTE_URL="$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null || echo "$link")"
                detect_git_provider "$R_REMOTE_URL"
                [[ "$GP_KIND" == unknown ]] && detect_git_provider "$link"   # remote URL rewritten (insteadOf) -> use the configured link
                R_PROVIDER="$GP_KIND"
                detect_technologies
                while IFS= read -r rel; do process_dockerfile "$rel"; done < <(discover_dockerfiles)
                ((R_DF_DISCOVERED == 0)) && echo "No Dockerfile found in the repository" >>"$NOTES"
                ((R_ROLLBACK_FAILED)) && echo "A rollback failed - that Dockerfile was excluded from the commit" >>"$NOTES"
                if is_true "$DRY_RUN"; then R_PR_STATUS="NOT REQUIRED"; R_PR_DETAIL="DRY_RUN - no Dockerfile modified"; inc TOTAL_PRS_NOT_REQUIRED
                else publish_changes; fi
            else R_ERROR="clone failed: $(git_error "$WORK/git.err")"; fi
        else R_ERROR="$(cat "$WORK/git.msg" 2>/dev/null)"; R_BRANCH=""; fi
    fi

    if [[ -n "$R_ERROR" ]]; then
        inc TOTAL_REPOS_FAILED; log ERROR "$name: $R_ERROR"
        R_PR_STATUS="NOT REQUIRED"; R_PR_DETAIL="repository could not be processed"
    elif ((R_IMG_UPDATED > 0)); then inc TOTAL_REPOS_WITH_UPDATES
    else inc TOTAL_REPOS_WITHOUT_UPDATES; fi

    generate_repository_txt_report || { inc TOTAL_REPORT_FAILURES; printf '%s\037%s\n' "$name" "repository TXT report could not be written" >>"$FAILURES_TXT"; }
    send_poc_notification
    # rewrite the report so it shows the final POC notification state
    generate_repository_txt_report || inc TOTAL_REPORT_FAILURES
    record_repo
}

# ================================================================== main
main() {
    local name link poc_name poc_email tokname
    init_counters
    check_dependencies
    setup_run
    log INFO "start: $SCRIPT_TYPE  dry_run=$DRY_RUN test_mode=$TEST_MODE push=$PUSH_CHANGES create_pr=$CREATE_PR feature_branch=$FEATURE_BRANCH target=${TARGET_BRANCH:-auto} config=$CONFIG_FILE"
    HUB_REAUTHED=0
    authenticate_dockerhub || { log ERROR "global prerequisite failed: Docker Hub authentication"; exit 2; }
    while IFS=$SEP read -r -u 3 name link poc_name poc_email tokname; do
        [[ -n "$name" ]] || { log WARN "row without Repo_Name skipped"; continue; }
        selected "$name" || continue
        process_repo "$name" "$link" "$tokname" "$poc_email" "$poc_name"
    done 3< <(read_csv "$CONFIG_FILE")
    ((TOTAL_REPOS_PROCESSED > 0)) || { log ERROR "no repositories selected from $CONFIG_FILE"; exit 2; }

    build_execution_summary
    generate_consolidated_txt_report || { inc TOTAL_REPORT_FAILURES; log ERROR "consolidated TXT report failed"; }
    generate_consolidated_excel_report || { inc TOTAL_REPORT_FAILURES; log ERROR "consolidated Excel report failed"; }
    create_reports_zip || { inc TOTAL_REPORT_FAILURES; log ERROR "report zip could not be created"; }
    send_team_report_email
    print_execution_summary

    if ((TOTAL_REPOS_FAILED + TOTAL_IMAGES_FAILED + TOTAL_PRS_FAILED + TOTAL_POC_EMAILS_FAILED + TOTAL_TEAM_EMAILS_FAILED + TOTAL_REPORT_FAILURES > 0)); then exit 1; fi
    exit 0
}

# run main only when executed (sourcing the file loads the functions, e.g. for tests)
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
