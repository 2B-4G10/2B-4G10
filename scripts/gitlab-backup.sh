#!/usr/bin/env bash
# Backs up every repository of 2B-4G10 and Dream1Works to private projects on GitLab.com.
# Run nightly by .github/workflows/gitlab-backup.yml, which lists the settings it needs.
#
# For each repository it copies
#   code      all branches and tags, plus their Git LFS files
#   wiki      the GitHub wiki, into the GitLab project's wiki
#   export    issues, pull requests, all their comments and reviews, and releases with their
#             files, as a commit on the branch "github-export" of the same GitLab project:
#               issues.json              issues and pull requests (state all)
#               issue-comments.json      conversation comments on issues and pull requests
#               pulls.json               pull requests (branches, merge state)
#               review-comments.json     line comments in pull request reviews
#               reviews/<number>.json    reviews of each pull request
#               releases.json            releases, their notes and asset lists
#               releases/<tag>/<asset id>-<file>   each release file
#
# Each run leaves a clean mirror, with no leftovers or duplicates:
#   - branches and tags deleted on GitHub are deleted on GitLab too (code and wiki);
#   - the export's files show GitHub as it is now: a release file that was deleted or replaced
#     on GitHub leaves the export's current files;
#   - fields GitHub changes without a real change (download counts, star counts) are left out,
#     so a night with no real change adds no commit.
# Nothing is lost: each export commit keeps the previous one as its parent, so every earlier
# state, removed release files included, stays in the github-export branch's history. A
# repository deleted or renamed on GitHub keeps its GitLab project untouched.
# Release files and reviews already on GitLab are not downloaded again.
# Logs are public, so no repository, file or group name is printed; only counts are.
#
# Safety brake: a run never lets a damaged or compromised GitHub repository wipe its backup.
# A push that would force-update the default branch, change a tag, or delete more than
# MAX_BRANCH_DELETES branches or MAX_TAG_DELETES tags at once is held back: new commits are
# still copied, but nothing on GitLab is overwritten or deleted, and the run ends with a
# warning. After checking GitHub, run the workflow by hand with allow_rewrites ticked to let
# the change through.
# A few deleted tags are normal: release workflows drop the tags of old releases, and their
# commits are archived first (below).
#
# Long-term history: before a push deletes or force-updates a branch or tag on GitLab, its old
# commit is saved under refs/archive/<UTC time>/heads/<name> (or .../tags/<name>) in the same
# project. Those refs are hidden from GitLab's branch and tag lists, so the mirror stays clean,
# but they keep the old history from ever being garbage-collected; fetch them with
#   git fetch <project> 'refs/archive/*:refs/archive/*'
# If the old commit cannot be saved first, nothing is deleted or overwritten.
#
# Renamed default branch: GitLab refuses to delete a project's default branch, and that refusal
# rejects the whole push. So when a repository's default branch is renamed on GitHub, the old one
# stays on GitLab as it was, and the new one is copied beside it.
#
# Expiring tokens: the run fails TOKEN_WARN_DAYS before a token expires, so GitHub emails in
# time to renew it.
#
# Environment: GITLAB_TOKEN GITLAB_GROUP TOKEN_2B TOKEN_D1W DRY_RUN (1 = only count)
#              ALLOW_REWRITES (1 = let held-back rewrites through)
set -uo pipefail

MAX_ASSET_MB=${MAX_ASSET_MB:-1024}   # release files larger than this are skipped (with a warning)
MAX_BRANCH_DELETES=${MAX_BRANCH_DELETES:-10}
MAX_TAG_DELETES=${MAX_TAG_DELETES:-10}
TOKEN_WARN_DAYS=${TOKEN_WARN_DAYS:-21}
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
EXPORT_BRANCH=github-export
AUTHOR_NAME="Faisal AlDossary"
AUTHOR_EMAIL="62283064+2B-4G10@users.noreply.github.com"

echo "::add-mask::$GITLAB_GROUP"
for t in GITLAB_TOKEN TOKEN_2B TOKEN_D1W; do
  [ -n "${!t:-}" ] || { echo "::error::Secret for $t is not set."; exit 1; }
done

# An Authorization header for git. Its encoded value is masked too: GitHub only masks the raw
# secret, so the encoded form would otherwise show in the public log if anything printed it.
basic() {
  local enc; enc=$(printf '%s:%s' "$1" "$2" | base64 -w0)
  echo "::add-mask::$enc" >&2
  printf 'AUTHORIZATION: basic %s' "$enc"
}
GL_AUTH=$(basic oauth2 "$GITLAB_TOKEN")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

total=0 code_ok=0 lfs_repos=0 wikis=0 exports=0 assets_new=0 assets_skipped=0 failed=0 held=0 archived=0 expiring=0
warn() { failed=$((failed + 1)); echo "::warning::Repository number $total: $1"; }

# A name usable as one path segment (no slashes, no leading dot).
safe() { printf '%s' "$1" | tr -c 'A-Za-z0-9._+=@-' '_' | sed 's/^\./_/'; }

# Mirror push with the safety brake. dir url refspec... (each refspec forced, '+...').
# A dry run first lists what the push would change on GitLab.
guarded_push() {
  local dir=$1 url=$2 head plan risky gl_head; shift 2
  head=$(git -C "$dir" symbolic-ref -q HEAD || echo refs/heads/main)
  # GitLab's own default branch cannot be deleted: leave it out if GitHub no longer has it.
  gl_head=$(git -C "$dir" ls-remote --symref "$url" HEAD 2>/dev/null \
    | sed -n 's/^ref: \(refs\/heads\/.*\)\tHEAD$/\1/p')
  if [ -n "$gl_head" ] && [ "$gl_head" != "refs/heads/$EXPORT_BRANCH" ] \
     && ! git -C "$dir" show-ref -q --verify "$gl_head"; then
    set -- "$@" "^$gl_head"
  fi
  plan=$(git -C "$dir" push --dry-run --porcelain --prune "$url" "$@" 2>/dev/null) || plan=""
  risky=$(printf '%s\n' "$plan" | awk -F'\t' -v head="$head" -v max="$MAX_BRANCH_DELETES" \
    -v tagmax="$MAX_TAG_DELETES" '
    { split($2, r, ":"); dst = r[2] }
    $1 == "+" && (dst == head || dst ~ /^refs\/tags\//) { n++ }
    $1 == "-" && dst ~ /^refs\/tags\// { t++ }
    $1 == "-" && dst ~ /^refs\/heads\// { d++ }
    END { print (n > 0 || d > max || t > tagmax) ? 1 : 0 }')
  if [ "$risky" = 1 ] && [ "${ALLOW_REWRITES:-0}" != 1 ]; then
    held=$((held + 1))
    echo "::warning::Repository number $total: history rewrite or mass deletion held back."
    # Copy new commits only: no force, no prune. Refused updates are the ones held back.
    local plain=() spec
    for spec in "$@"; do plain+=("${spec#+}"); done
    git -C "$dir" push -q "$url" "${plain[@]}" >/dev/null 2>&1
    return 0
  fi
  archive_old_refs "$dir" "$url" "$plan" || return 1
  git -C "$dir" push -q --prune "$url" "$@" >/dev/null 2>&1
}

# Saves the GitLab commits that a planned push would delete or force-update under
# refs/archive/$RUN_STAMP/..., before the push runs. dir url plan
archive_old_refs() {
  local dir=$1 url=$2 flag ref dst specs=()
  while IFS=$'\t' read -r flag ref _; do
    case $flag in
      -|+) dst=${ref#*:}; specs+=("+$dst:refs/archive/$RUN_STAMP/${dst#refs/}") ;;
    esac
  done <<< "$3"
  [ ${#specs[@]} -eq 0 ] && return 0
  git -C "$dir" fetch -q --no-tags "$url" "${specs[@]}" >/dev/null 2>&1 || return 1
  git -C "$dir" push -q "$url" "refs/archive/$RUN_STAMP/*:refs/archive/$RUN_STAMP/*" \
    >/dev/null 2>&1 || return 1
  archived=$((archived + ${#specs[@]}))
}

# Fails the run TOKEN_WARN_DAYS before a GitHub token expires. GitHub reports a personal
# access token's expiry in a response header.
check_token_expiry() {
  local exp days
  exp=$(GH_TOKEN=$token gh api -i /rate_limit 2>/dev/null \
    | tr -d '\r' | sed -n 's/^[Gg]ithub-[Aa]uthentication-[Tt]oken-[Ee]xpiration: //p' | head -n 1)
  [ -n "$exp" ] || return 0
  days=$(( ($(date -u -d "$exp" +%s) - $(date -u +%s)) / 86400 ))
  if [ "$days" -lt "$TOKEN_WARN_DAYS" ]; then
    expiring=$((expiring + 1))
    echo "::warning::A GitHub token expires in $days days. Renew it and update its secret."
  fi
}

# All pages of a list endpoint as one JSON array, keys sorted so unchanged data stays identical.
# $2 is an optional jq filter for each item, to drop fields that change without a real change.
gh_list() { GH_TOKEN=$token gh api --paginate --slurp "$1" | jq -S "add // [] | map(${2:-.})"; }

copy_code() {  # owner name target -> 0 on success
  local dir="$work/code.git" url="https://gitlab.com/$GITLAB_GROUP/$3.git"
  rm -rf "$dir"
  git -c "http.https://github.com/.extraheader=$GH_AUTH" \
    clone -q --bare "https://github.com/$1/$2.git" "$dir" >/dev/null 2>&1 || return 1
  git -C "$dir" config http.https://github.com/.extraheader "$GH_AUTH"
  git -C "$dir" config http.https://gitlab.com/.extraheader "$GL_AUTH"
  # Prunes branches and tags deleted on GitHub (behind the safety brake); the export branch
  # is left alone.
  guarded_push "$dir" "$url" '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' \
    "^refs/heads/$EXPORT_BRANCH" || return 1
  if [ -n "$(git -C "$dir" lfs ls-files --all --name-only 2>/dev/null | head -n 1)" ]; then
    if git -C "$dir" lfs fetch --all origin >/dev/null 2>&1 \
       && git -C "$dir" lfs push --all "$url" >/dev/null 2>&1; then
      lfs_repos=$((lfs_repos + 1))
    else
      warn "Git LFS files were not copied."
    fi
  fi
  rm -rf "$dir"
}

copy_wiki() {  # owner name target; a repository without wiki pages has nothing to clone
  local dir="$work/wiki.git"
  rm -rf "$dir"
  git -c "http.https://github.com/.extraheader=$GH_AUTH" \
    clone -q --bare "https://github.com/$1/$2.wiki.git" "$dir" >/dev/null 2>&1 || return 0
  git -C "$dir" config http.https://gitlab.com/.extraheader "$GL_AUTH"
  if guarded_push "$dir" "https://gitlab.com/$GITLAB_GROUP/$3.wiki.git" '+refs/heads/*:refs/heads/*'; then
    wikis=$((wikis + 1))
  else
    warn "The wiki was not copied."
  fi
  rm -rf "$dir"
}

export_meta() {  # owner name target -> 0 on success
  local repo="/repos/$1/$2" exp="$work/export" since="" n id tag file path size
  rm -rf "$exp"
  git init -q "$exp" || return 1
  cd "$exp" || return 1
  git config http.https://gitlab.com/.extraheader "$GL_AUTH"
  git remote add origin "https://gitlab.com/$GITLAB_GROUP/$3.git"
  git symbolic-ref HEAD "refs/heads/$EXPORT_BRANCH"
  # The last export, without its file contents: its tree says which files are already there.
  if git fetch -q --depth 1 --filter=blob:none origin "refs/heads/$EXPORT_BRANCH" 2>/dev/null; then
    git update-ref "refs/heads/$EXPORT_BRANCH" FETCH_HEAD
    git read-tree HEAD
    # Reviews are fetched again only for pull requests changed since a day before that export.
    since=$(date -u -d "$(git log -1 --format=%cI HEAD) - 1 day" +%Y-%m-%dT%H:%M:%SZ)
  fi

  gh_list "$repo/issues?state=all&per_page=100" > issues.json || return 1
  gh_list "$repo/issues/comments?per_page=100" > issue-comments.json || return 1
  gh_list "$repo/pulls?state=all&per_page=100" \
    '.head.repo |= (if . then {full_name} else . end) | .base.repo |= (if . then {full_name} else . end)' \
    > pulls.json || return 1
  gh_list "$repo/pulls/comments?per_page=100" > review-comments.json || return 1
  gh_list "$repo/releases?per_page=100" '.assets |= map(del(.download_count))' > releases.json \
    || return 1

  mkdir -p reviews
  for n in $(jq -r --arg s "$since" '.[] | select($s == "" or .updated_at >= $s) | .number' pulls.json); do
    gh_list "$repo/pulls/$n/reviews?per_page=100" > "reviews/$n.json" || return 1
  done

  : > current-assets.txt
  while IFS=$'\t' read -r id tag file size; do
    [ -n "$id" ] || continue
    path="releases/$(safe "$tag")/$id-$(safe "$file")"
    printf '%s\n' "$path" >> current-assets.txt
    git ls-files --error-unmatch -- "$path" >/dev/null 2>&1 && continue
    if [ "$size" -gt $((MAX_ASSET_MB * 1024 * 1024)) ]; then
      assets_skipped=$((assets_skipped + 1))
      continue
    fi
    mkdir -p "${path%/*}"
    GH_TOKEN=$token gh api -H 'Accept: application/octet-stream' "$repo/releases/assets/$id" \
      > "$path" || return 1
    assets_new=$((assets_new + 1))
  done < <(jq -r '.[] | .tag_name as $t | .assets[] | [.id, $t, .name, .size] | @tsv' releases.json)

  # Release files no longer on GitHub (deleted, or replaced by a new upload) leave the current
  # files; earlier export commits keep them. Other files from earlier exports are absent from
  # this checkout but still current, so only the files written now are staged.
  git ls-files -- releases/ | grep -vxF -f current-assets.txt \
    | git rm -q --cached --pathspec-from-file=- 2>/dev/null
  rm -f current-assets.txt
  git add --ignore-removal -- . || return 1
  if git rev-parse -q --verify HEAD >/dev/null && git diff --cached --quiet; then
    exports=$((exports + 1)); return 0
  fi
  GIT_AUTHOR_NAME=$AUTHOR_NAME GIT_AUTHOR_EMAIL=$AUTHOR_EMAIL \
  GIT_COMMITTER_NAME=$AUTHOR_NAME GIT_COMMITTER_EMAIL=$AUTHOR_EMAIL \
    git commit -q -m "Export of issues, pull requests and releases" || return 1
  git push -q origin "HEAD:refs/heads/$EXPORT_BRANCH" >/dev/null 2>&1 || return 1
  exports=$((exports + 1))
}

# owner token-variable api-path prefix
while read -r owner tokvar path prefix <&3; do
  token=${!tokvar}
  GH_AUTH=$(basic x-access-token "$token")
  check_token_expiry
  list=$(GH_TOKEN=$token gh api --paginate "$path" \
    --jq ".[] | select(.owner.login == \"$owner\") | \"\(.name) \(.has_wiki)\"") \
    || { echo "::error::Could not list the repositories of one owner."; failed=$((failed + 1)); continue; }
  while read -r name has_wiki <&4; do
    [ -n "$name" ] || continue
    echo "::add-mask::$name"
    target=$(printf '%s%s' "$prefix" "${name#.}" | tr -c 'A-Za-z0-9._\n-' '-')
    echo "::add-mask::$target"
    total=$((total + 1))
    [ "${DRY_RUN:-0}" = 1 ] && continue
    if ! copy_code "$owner" "$name" "$target"; then
      warn "The code was not copied, so nothing else was."
      continue
    fi
    code_ok=$((code_ok + 1))
    [ "$has_wiki" = true ] && copy_wiki "$owner" "$name" "$target"
    export_meta "$owner" "$name" "$target"; rc=$?
    cd "$work" || exit 1
    rm -rf "$work/export"
    [ "$rc" = 0 ] || warn "Issues, pull requests and releases were not exported."
  done 4<<< "$list"
done 3<<'LIST'
2B-4G10 TOKEN_2B /user/repos?affiliation=owner&per_page=100
Dream1Works TOKEN_D1W /orgs/Dream1Works/repos?type=all&per_page=100 dream1works-
LIST

{
  if [ "${DRY_RUN:-0}" = 1 ]; then
    echo "**Dry run**: $total repositories would be backed up."
  else
    echo "Code copied for $code_ok of $total repositories (Git LFS files in $lfs_repos)."
    echo "Wikis copied: $wikis. Exports of issues, pull requests and releases: $exports."
    echo "New release files: $assets_new; skipped as larger than $MAX_ASSET_MB MB: $assets_skipped."
    echo "Problems: $failed. Rewrites held back by the safety brake: $held."
    echo "Old commits saved under refs/archive before a delete or rewrite: $archived."
    echo "Tokens expiring within $TOKEN_WARN_DAYS days: $expiring."
  fi
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
# A held-back rewrite or an expiring token also fails the run, so GitHub emails about it.
[ "$failed" = 0 ] && [ "$held" = 0 ] && [ "$expiring" = 0 ]
