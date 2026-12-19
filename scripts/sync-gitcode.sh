#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/mirrors.json"
ORG="${SYNC_GITHUB_ORG:-moui-mbt}"
REPORT_DIR="${SYNC_REPORT_DIR:-$ROOT/sync-report}"
GITHUB_API="https://api.github.com"
GITCODE_API="https://api.gitcode.com/api/v5"

for command_name in git curl jq awk diff; do
  command -v "$command_name" >/dev/null || {
    echo "missing required command: $command_name" >&2
    exit 2
  }
done

if [[ -z "${GITCODE_SYNC_TOKEN:-}" ]]; then
  echo "GITCODE_SYNC_TOKEN is required" >&2
  exit 2
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

mkdir -p "$REPORT_DIR"
RESULTS_FILE="$REPORT_DIR/results.jsonl"
: > "$RESULTS_FILE"

ASKPASS="$WORKDIR/askpass.sh"
cat > "$ASKPASS" <<'EOF'
#!/bin/sh
case "$1" in
  *Username*) printf '%s\n' 'x-access-token' ;;
  *) printf '%s\n' "$GITCODE_SYNC_TOKEN" ;;
esac
EOF
chmod 700 "$ASKPASS"

GITHUB_JSON="$WORKDIR/github-repos.json"
DISCOVERY_MODE="api"
if curl -fsSL --max-time 30 \
  -H 'Accept: application/vnd.github+json' \
  -H 'X-GitHub-Api-Version: 2022-11-28' \
  "$GITHUB_API/orgs/$ORG/repos?per_page=100&type=all" \
  -o "$GITHUB_JSON"; then
  repo_count="$(jq 'length' "$GITHUB_JSON")"
  if [[ "$repo_count" -eq 0 ]]; then
    DISCOVERY_MODE="manifest"
    echo '[]' > "$GITHUB_JSON"
  elif [[ "$repo_count" -ge 100 ]]; then
    echo "warning: GitHub returned 100 repositories; pagination beyond the first page is not implemented" >&2
  fi
else
  DISCOVERY_MODE="manifest"
  echo "warning: GitHub organization discovery failed; falling back to mirrors.json" >&2
  echo '[]' > "$GITHUB_JSON"
fi

declare -A MANIFEST_TARGET
while IFS=$'\t' read -r github_name gitcode_name; do
  MANIFEST_TARGET["$github_name"]="$gitcode_name"
done < <(jq -r '.repos[] | [.github, (.gitcode // "")] | @tsv' "$MANIFEST")

declare -A SOURCE_META
while IFS=$'\t' read -r github_name description homepage default_branch archived; do
  SOURCE_META["$github_name"]="$description"$'\t'"$homepage"$'\t'"$default_branch"$'\t'"$archived"
done < <(jq -r '.[] | [.name, (.description // ""), (.homepage // ""), (.default_branch // "main"), (.archived // false | tostring)] | @tsv' "$GITHUB_JSON")

declare -A DESIRED_TARGET
if [[ "$DISCOVERY_MODE" == "api" ]]; then
  while IFS= read -r github_name; do
    gitcode_name="${MANIFEST_TARGET[$github_name]:-}"
    if [[ -z "$gitcode_name" ]]; then
      if [[ "$github_name" == ".github" ]]; then
        gitcode_name="dotgithub"
      else
        gitcode_name="$(printf '%s' "$github_name" | tr '[:upper:]' '[:lower:]' | tr '.' '-')"
      fi
      echo "warning: $github_name is not in mirrors.json; using inferred GitCode path $gitcode_name" >&2
    fi
    DESIRED_TARGET["$github_name"]="$gitcode_name"
  done < <(jq -r '.[].name' "$GITHUB_JSON" | sort)
fi

while IFS=$'\t' read -r github_name gitcode_name; do
  if [[ -n "$gitcode_name" && -z "${DESIRED_TARGET[$github_name]:-}" ]]; then
    DESIRED_TARGET["$github_name"]="$gitcode_name"
  fi
done < <(jq -r '.repos[] | [.github, (.gitcode // "")] | @tsv' "$MANIFEST")

GITCODE_JSON="$WORKDIR/gitcode-repos.json"
if ! curl -fsSL --max-time 30 \
  -H "Authorization: Bearer $GITCODE_SYNC_TOKEN" \
  -H 'Accept: application/json' \
  "$GITCODE_API/orgs/$ORG/repos?per_page=100" \
  -o "$GITCODE_JSON"; then
  echo "failed to list GitCode organization repositories; check GITCODE_SYNC_TOKEN and org access" >&2
  exit 3
fi

record_result() {
  jq -nc \
    --arg github "$1" \
    --arg gitcode "$2" \
    --arg status "$3" \
    --arg detail "$4" \
    --argjson branches "${5:-0}" \
    --argjson tags "${6:-0}" \
    --argjson created "${7:-false}" \
    '{github:$github, gitcode:$gitcode, status:$status, detail:$detail, branches:$branches, tags:$tags, created:$created}' \
    >> "$RESULTS_FILE"
}

meta_field() {
  local github_name="$1"
  local field="$2"
  local fallback="$3"
  local meta="${SOURCE_META[$github_name]:-}"
  if [[ -z "$meta" ]]; then
    printf '%s' "$fallback"
    return
  fi
  case "$field" in
    description) printf '%s' "$meta" | awk -F '\t' '{print $1}' ;;
    homepage) printf '%s' "$meta" | awk -F '\t' '{print $2}' ;;
    default_branch) printf '%s' "$meta" | awk -F '\t' '{print $3}' ;;
    *) printf '%s' "$fallback" ;;
  esac
}

ensure_gitcode_repo() {
  local github_name="$1"
  local gitcode_path="$2"
  local created=false

  if jq -e --arg p "$gitcode_path" 'any(.[]; .path == $p)' "$GITCODE_JSON" >/dev/null; then
    printf '%s\t%s\n' "$gitcode_path" "$created"
    return
  fi

  local create_name="$github_name"
  local description homepage default_branch payload response_file http_code created_path
  description="$(meta_field "$github_name" description "")"
  homepage="$(meta_field "$github_name" homepage "")"
  default_branch="$(meta_field "$github_name" default_branch "main")"
  payload="$(jq -n \
    --arg name "$create_name" \
    --arg path "$gitcode_path" \
    --arg description "$description" \
    --arg homepage "$homepage" \
    --arg default_branch "$default_branch" \
    '{name:$name, path:$path, description:$description, homepage:$homepage, public:1, auto_init:false, has_issues:false, has_wiki:false, default_branch:$default_branch, repository_type:"code"}')"

  response_file="$WORKDIR/gitcode-create.json"
  http_code="$(curl -sS --max-time 30 -o "$response_file" -w '%{http_code}' \
    -X POST \
    -H "Authorization: Bearer $GITCODE_SYNC_TOKEN" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json' \
    "$GITCODE_API/orgs/$ORG/repos" \
    --data-binary "$payload")"
  if [[ "$http_code" != "200" && "$http_code" != "201" ]]; then
    echo "failed to create GitCode repository $gitcode_path (HTTP $http_code): $(head -c 300 "$response_file")" >&2
    return 1
  fi

  created_path="$(jq -r '.path // empty' "$response_file")"
  if [[ -n "$created_path" ]]; then
    gitcode_path="$created_path"
  fi
  created=true
  printf '%s\t%s\n' "$gitcode_path" "$created"
}

SYNC_BRANCHES=0
SYNC_TAGS=0

sync_repository() {
  local github_name="$1"
  local gitcode_path="$2"
  local bare="$WORKDIR/source.git"
  local target="https://gitcode.com/$ORG/$gitcode_path.git"
  local source="https://github.com/$ORG/$github_name.git"

  rm -rf "$bare"
  git init --bare -q "$bare"
  git -C "$bare" remote add origin "$source"
  git -C "$bare" config remote.origin.fetch '+refs/heads/*:refs/heads/*'
  git -C "$bare" config --add remote.origin.fetch '+refs/tags/*:refs/tags/*'

  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false \
    git -C "$bare" -c credential.helper= fetch origin --prune --force --quiet

  GIT_ASKPASS="$ASKPASS" GIT_TERMINAL_PROMPT=0 \
    git -C "$bare" -c credential.helper= push --mirror --force "$target" --quiet

  SYNC_BRANCHES="$(git -C "$bare" for-each-ref --format='%(refname)' refs/heads | wc -l | tr -d ' ')"
  SYNC_TAGS="$(git -C "$bare" for-each-ref --format='%(refname)' refs/tags | wc -l | tr -d ' ')"

  local expected actual
  expected="$(git -C "$bare" for-each-ref --format='%(refname) %(objectname)' refs/heads refs/tags | sort)"
  actual="$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false \
    git -c credential.helper= ls-remote --heads --tags "$target" \
    | awk '$2 !~ /\^\{\}$/ {print $2 " " $1}' | sort)"
  if [[ "$expected" != "$actual" ]]; then
    echo "ref mismatch after push for $github_name -> $gitcode_path" >&2
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") >&2 || true
    return 1
  fi
}

FAILURES=0
while IFS= read -r github_name; do
  gitcode_path="${DESIRED_TARGET[$github_name]}"
  created=false

  if ! ensure_output="$(ensure_gitcode_repo "$github_name" "$gitcode_path")"; then
    record_result "$github_name" "$gitcode_path" "FAILED" "GitCode repository creation failed" 0 0 false
    FAILURES=$((FAILURES + 1))
    continue
  fi
  gitcode_path="${ensure_output%%$'\t'*}"
  created="${ensure_output##*$'\t'}"

  SYNC_BRANCHES=0
  SYNC_TAGS=0
  if sync_repository "$github_name" "$gitcode_path"; then
    detail="branches and tags verified"
    if [[ "$created" == "true" ]]; then
      detail="target repository created; branches and tags verified"
    fi
    record_result "$github_name" "$gitcode_path" "OK" "$detail" "$SYNC_BRANCHES" "$SYNC_TAGS" "$created"
    printf 'OK   %-30s -> %-30s (%s branches, %s tags)\n' "$github_name" "$gitcode_path" "$SYNC_BRANCHES" "$SYNC_TAGS"
  else
    record_result "$github_name" "$gitcode_path" "FAILED" "fetch, push, or ref verification failed" "$SYNC_BRANCHES" "$SYNC_TAGS" "$created"
    FAILURES=$((FAILURES + 1))
    printf 'FAIL %-30s -> %-30s\n' "$github_name" "$gitcode_path"
  fi
done < <(printf '%s\n' "${!DESIRED_TARGET[@]}" | sort)

generated_at="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
jq -s --arg generated_at "$generated_at" --arg organization "$ORG" --arg discovery "$DISCOVERY_MODE" \
  '{generated_at:$generated_at, organization:$organization, discovery_mode:$discovery, repos:.}' \
  "$RESULTS_FILE" > "$REPORT_DIR/status.json"

{
  echo "# moui-mbt GitCode sync report"
  echo
  echo "- Generated (UTC): \`$generated_at\`"
  echo "- GitHub repo discovery: \`$DISCOVERY_MODE\`"
  echo "- Result: $(( $(jq 'length' "$RESULTS_FILE") - FAILURES )) OK, $FAILURES failed"
  echo
  echo "| GitHub | GitCode | Result | Branches | Tags | Note |"
  echo "| --- | --- | --- | ---: | ---: | --- |"
  jq -r '[.github, .gitcode, .status, (.branches|tostring), (.tags|tostring), .detail] | @tsv' "$RESULTS_FILE" \
    | while IFS=$'\t' read -r github gitcode status branches tags detail; do
        echo "| \`$github\` | \`$gitcode\` | $status | $branches | $tags | $detail |"
      done
} > "$REPORT_DIR/summary.md"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  cat "$REPORT_DIR/summary.md" >> "$GITHUB_STEP_SUMMARY"
fi
cat "$REPORT_DIR/summary.md"

if [[ "$FAILURES" -ne 0 ]]; then
  exit 1
fi
