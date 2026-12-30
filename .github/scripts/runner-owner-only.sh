#!/bin/bash
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
deny() {
  echo "::error::virtual-1 is restricted to Viking602 on Viking602/Kephal ($1)." >&2
  exit 1
}
[ "${GITHUB_REPOSITORY:-}" = "Viking602/Kephal" ] || deny repository
[ "${GITHUB_REPOSITORY_ID:-}" = "1464764238" ] || deny repository-id
[ "${GITHUB_ACTOR_ID:-}" = "27732503" ] || deny actor-id
[ "${GITHUB_ACTOR:-}" = Viking602 ] || deny actor
[ "${GITHUB_TRIGGERING_ACTOR:-}" = Viking602 ] || deny trigger
case "${GITHUB_EVENT_NAME:-}" in
  push|workflow_dispatch) ;;
  schedule)
    [ "${GITHUB_REF:-}" = refs/heads/main ] || deny schedule-ref
    [ "${GITHUB_WORKFLOW_REF:-}" = "$GITHUB_REPOSITORY/.github/workflows/release.yml@$GITHUB_REF" ] || deny schedule-workflow
    ;;
  pull_request)
    [ -f "${GITHUB_EVENT_PATH:-}" ] || deny event
    [ "$(/usr/bin/plutil -extract pull_request.head.repo.id raw -o - "$GITHUB_EVENT_PATH")" = "1464764238" ] || deny fork
    [ "$(/usr/bin/plutil -extract pull_request.user.id raw -o - "$GITHUB_EVENT_PATH")" = "27732503" ] || deny pr-author
    ;;
  *) deny event-type ;;
esac
echo 'virtual-1 owner check passed.'
