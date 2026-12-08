#!/bin/bash
# Publishes the release for <tag> on one forge: that version's notes as the
# body and every file in <dist dir> attached. release.yml calls it for Forgejo
# and then for the Codeberg and GitHub mirrors, so all ship identical archives.
# It also runs locally to retry a failed publish or backfill a mirror for an old
# tag: put that tag's archives in a directory of their own and pass that.
#
# Usage: TOKEN=... publish-release.sh forgejo|codeberg|github <tag> <dist dir>
#
# forgejo needs GITHUB_SERVER_URL and GITHUB_REPOSITORY, which CI sets. The
# mirrors take the same repository path unless MIRROR_REPOSITORY names another.
# Without a TOKEN the mirrors warn and skip. Forgejo fails.
set -euo pipefail

forge=${1:?usage: $0 forgejo|codeberg|github <tag> <dist dir>}
tag=${2:?missing tag}
dist=${3:?missing dist dir}
TOKEN=${TOKEN:-}

case "$forge" in
  forgejo)
    name=Forgejo
    if [ -z "${GITHUB_SERVER_URL:-}" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
      echo "Set GITHUB_SERVER_URL and GITHUB_REPOSITORY to the Forgejo instance and repository" >&2
      exit 1
    fi
    api=${GITHUB_SERVER_URL%/}/api/v1/repos/$GITHUB_REPOSITORY
    # The tag lives here already: the release job pushed it.
    git_url=""
    ;;
  codeberg | github)
    repo=${MIRROR_REPOSITORY:-${GITHUB_REPOSITORY:-}}
    if [ "$forge" = codeberg ]; then
      name=Codeberg
      api=https://codeberg.org/api/v1/repos/$repo
      git_url=https://codeberg.org/$repo.git
    else
      name=GitHub
      api=https://api.github.com/repos/$repo
      git_url=https://github.com/$repo.git
    fi
    ;;
  *)
    echo "Unknown forge: $forge" >&2
    exit 1
    ;;
esac

if [ -z "$TOKEN" ]; then
  if [ "$forge" = forgejo ]; then
    echo "No token for $name" >&2
    exit 1
  fi
  echo "::warning::No token for $name; not publishing $tag there."
  exit 0
fi

if [ "$forge" != forgejo ] && [ -z "$repo" ]; then
  echo "Set MIRROR_REPOSITORY (or GITHUB_REPOSITORY) to the repository on $name" >&2
  exit 1
fi

# The token goes through a config file descriptor so it never shows in the process list.
call() {
  if [ "$forge" = github ]; then
    curl -sS --fail-with-body \
      --config <(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN") \
      --header "Accept: application/vnd.github+json" \
      --header "X-GitHub-Api-Version: 2022-11-28" \
      "$@"
  else
    curl -sS --fail-with-body \
      --config <(printf 'header = "Authorization: token %s"\n' "$TOKEN") \
      "$@"
  fi
}

# Git reads the Basic credentials from the environment, not from the URL or argv.
mirror_git() {
  local auth
  auth=$(printf 'x-access-token:%s' "$TOKEN" | base64 -w0)
  GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=http.extraHeader \
    GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
    git "$@"
}

notes=".changes/$tag.md"
if [ ! -f "$notes" ]; then
  echo "No release notes $notes for $tag" >&2
  exit 1
fi
payload=$(sed '1{/^## /d}' "$notes" | jq -Rs --arg tag "$tag" '{tag_name: $tag, name: "limen \($tag)", body: ., draft: true}')

# The push mirror may not have synced the tag yet, and a release cannot point
# at a tag the forge does not have.
if [ -n "$git_url" ]; then
  local_commit=$(git rev-parse "$tag^{commit}")
  remote_commit=$(mirror_git ls-remote "$git_url" "refs/tags/$tag^{}" | cut -f1)
  if [ -z "$remote_commit" ]; then
    # A shallow checkout cannot push history the mirror has not seen yet.
    git fetch --quiet --unshallow origin 2>/dev/null || true
    mirror_git push --quiet "$git_url" "refs/tags/$tag"
    echo "Pushed $tag to $name"
  elif [ "$remote_commit" != "$local_commit" ]; then
    echo "$tag on $name is $remote_commit, here it is $local_commit" >&2
    exit 1
  fi
fi

# A draft until every file is attached: GitHub's immutable releases take no
# assets once published. A failed upload deletes the draft, so a retry starts
# over instead of finding a release for the tag already there.
draft=""
discard_draft() {
  [ -n "$draft" ] || return 0
  call --request DELETE "$api/releases/$draft" >/dev/null && echo "Deleted draft $draft on $name" >&2
}
trap discard_draft EXIT

# Not piped straight into jq: the pipeline's status would be jq's, so a failed
# call would carry on with id "null". The forge's error body is printed instead.
release=$(call --request POST \
  --header "Content-Type: application/json" \
  --data "$payload" \
  "$api/releases") || {
    echo "$release" >&2
    exit 1
  }
id=$(printf '%s' "$release" | jq -r .id)
draft=$id
echo "Created draft $name release $id for $tag"

for file in "$dist"/*; do
  asset=$(basename "$file")
  if [ "$forge" = github ]; then
    upload=$(call --request POST \
      --header "Content-Type: application/octet-stream" \
      --data-binary "@$file" \
      "https://uploads.github.com/repos/$repo/releases/$id/assets?name=$asset") || {
        echo "$upload" >&2
        exit 1
      }
  else
    upload=$(call --request POST \
      --form "attachment=@$file" \
      "$api/releases/$id/assets?name=$asset") || {
        echo "$upload" >&2
        exit 1
      }
  fi
  echo "Attached $asset on $name"
done

published=$(call --request PATCH \
  --header "Content-Type: application/json" \
  --data '{"draft": false}' \
  "$api/releases/$id") || {
    echo "$published" >&2
    exit 1
  }
draft=""
echo "Published $(printf '%s' "$published" | jq -r .html_url)"
