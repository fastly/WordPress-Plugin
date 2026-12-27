#!/usr/bin/env bash
# Prepare, and in deploy mode commit, a release in the WordPress.org SVN repository.
#
# Usage: svn-release.sh verify|deploy
#
# Run it from a Git checkout that has the release tag.
#
# Environment:
#   TAG           Release tag, X.Y.Z. Required.
#   SVN_URL       SVN repository URL. Default: https://plugins.svn.wordpress.org/fastly
#   WORK_DIR      Directory for the SVN working copy. Default: a new temporary directory.
#   SVN_USERNAME  SVN user name. Required in deploy mode.
#   SVN_PASSWORD  SVN password. Required in deploy mode.
#   EXPECTED_SHA  Commit that the tag must point to. Required in deploy mode.
#
# The script writes the commit of the tag to $GITHUB_OUTPUT as commit_sha, if that file is set.
#
# In verify mode, all checks run and the script reports every failure at the end.
# In deploy mode, the script stops at the first failed check, before the commit.
set -euo pipefail

MODE="${1:-}"
case "$MODE" in
  verify | deploy) ;;
  *)
    echo "Usage: $0 verify|deploy" >&2
    exit 2
    ;;
esac

TAG="${TAG:-}"
SVN_URL="${SVN_URL:-https://plugins.svn.wordpress.org/fastly}"

if [[ ! "$TAG" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::Tag is not in the format X.Y.Z (digits only)."
  exit 1
fi

if [[ "$MODE" == deploy && ( -z "${SVN_USERNAME:-}" || -z "${SVN_PASSWORD:-}" ) ]]; then
  echo "::error::SVN_USERNAME and SVN_PASSWORD are required in deploy mode."
  exit 1
fi

if [[ "$MODE" == deploy && ! "${EXPECTED_SHA:-}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error::EXPECTED_SHA is required in deploy mode and must be a full commit SHA."
  exit 1
fi

if ! command -v svn > /dev/null; then
  echo "::error::svn is not installed."
  exit 1
fi

FAILED=0
fail() {
  echo "::error::$*"
  FAILED=1
  if [[ "$MODE" == deploy ]]; then
    exit 1
  fi
}

TAG_RE="${TAG//./\\.}"
STABLE_RE="^Stable tag:[[:space:]]*${TAG_RE}[[:space:]]*\$"
REPO_ROOT="$(git rev-parse --show-toplevel)"
WORK_DIR="${WORK_DIR:-$(mktemp -d)}"
WC="$WORK_DIR/wc"
EXPORT_DIR="$WORK_DIR/export"
mkdir -p "$EXPORT_DIR"

echo "== Mode: $MODE, tag: $TAG =="

echo "== Check the tag and the version numbers =="
if ! git -C "$REPO_ROOT" rev-parse --verify --quiet "refs/tags/$TAG^{commit}" > /dev/null; then
  fail "Tag $TAG does not exist in the Git repository."
  echo "Cannot continue without the Git tag."
  exit 1
fi

TAG_SHA="$(git -C "$REPO_ROOT" rev-parse "refs/tags/$TAG^{commit}")"
echo "Tag $TAG is at commit $TAG_SHA."
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "commit_sha=$TAG_SHA" >> "$GITHUB_OUTPUT"
fi

if [[ "$MODE" == deploy && "$TAG_SHA" != "$EXPECTED_SHA" ]]; then
  fail "Tag $TAG points to $TAG_SHA, not to the verified commit $EXPECTED_SHA."
fi

if git -C "$REPO_ROOT" rev-parse --verify --quiet refs/remotes/origin/master > /dev/null; then
  if git -C "$REPO_ROOT" merge-base --is-ancestor "$TAG_SHA" refs/remotes/origin/master; then
    echo "OK: the commit of tag $TAG is on master."
  else
    fail "The commit of tag $TAG is not on master."
  fi
else
  fail "The branch origin/master is not available. Cannot check that the tag is on master."
fi

if ! main_file="$(git -C "$REPO_ROOT" show "$TAG_SHA:purgely.php" 2> /dev/null)"; then
  main_file=""
  fail "purgely.php is missing in tag $TAG."
fi
if ! readme_file="$(git -C "$REPO_ROOT" show "$TAG_SHA:readme.txt" 2> /dev/null)"; then
  readme_file=""
  fail "readme.txt is missing in tag $TAG."
fi

if grep -Eq "^Version:[[:space:]]*${TAG_RE}[[:space:]]*\$" <<< "$main_file"; then
  echo "OK: purgely.php header Version is $TAG."
else
  fail "purgely.php header 'Version:' is not $TAG."
fi

if grep -Eq "^[[:space:]]*var[[:space:]]+\\\$version[[:space:]]*=[[:space:]]*'${TAG_RE}';" <<< "$main_file"; then
  echo "OK: purgely.php \$version is $TAG."
else
  fail "purgely.php \$version is not $TAG."
fi

if grep -Eq "$STABLE_RE" <<< "$readme_file"; then
  echo "OK: readme.txt Stable tag is $TAG."
else
  fail "readme.txt 'Stable tag:' is not $TAG."
fi

if CHANGELOG_RE="^= ${TAG_RE}( =)?[[:space:]]*\$" awk '
  /^== Changelog ==/ { in_log = 1; next }
  in_log && /^== / { in_log = 0 }
  in_log && $0 ~ ENVIRON["CHANGELOG_RE"] { found = 1 }
  END { exit found ? 0 : 1 }
' <<< "$readme_file"; then
  echo "OK: readme.txt changelog has an entry for $TAG."
else
  fail "readme.txt changelog has no entry for $TAG."
fi

echo "== Make a sparse SVN checkout =="
svn checkout --non-interactive --quiet --depth empty "$SVN_URL" "$WC"
svn update --non-interactive --quiet --set-depth infinity "$WC/trunk"
svn update --non-interactive --quiet --set-depth immediates "$WC/tags"

TAG_EXISTS=0
if [[ -e "$WC/tags/$TAG" ]]; then
  TAG_EXISTS=1
  fail "tags/$TAG already exists in SVN."
else
  echo "OK: tags/$TAG does not exist in SVN."
fi

echo "== Fill trunk from the Git tag =="
git -C "$REPO_ROOT" archive "$TAG_SHA" | tar -x -C "$EXPORT_DIR"
rsync -a --delete --exclude=.svn --exclude=/lib "$EXPORT_DIR/" "$WC/trunk/"

svn add --non-interactive --quiet --force --no-auto-props --no-ignore "$WC/trunk"
while IFS= read -r line; do
  if [[ "$line" == '!'* ]]; then
    svn rm --non-interactive --quiet --force -- "${line:8}@"
  fi
done < <(svn status "$WC/trunk")

if [[ "$TAG_EXISTS" -eq 0 ]]; then
  svn cp --non-interactive --quiet "$WC/trunk" "$WC/tags/$TAG"
fi

echo "== SVN status =="
svn status "$WC"
echo "== SVN diff of trunk =="
svn diff --non-interactive "$WC/trunk"

outside="$(svn status "$WC" | grep -Fv -e " $WC/trunk" -e " $WC/tags/$TAG" || true)"
if [[ -n "$outside" ]]; then
  fail "The working copy has changes outside trunk and tags/$TAG:"$'\n'"$outside"
fi

if [[ "$FAILED" -ne 0 ]]; then
  echo "One or more checks failed."
  exit 1
fi

if [[ "$MODE" == verify ]]; then
  echo "All checks passed. No commit was made."
  exit 0
fi

echo "== Commit =="
printf '%s\n' "$SVN_PASSWORD" | svn commit \
  --non-interactive --no-auth-cache \
  --username "$SVN_USERNAME" --password-from-stdin \
  -m "Tag $TAG released" "$WC"

echo "== Check the commit =="
svn log --non-interactive -l 1 -v "$SVN_URL"
svn_readme="$(svn cat --non-interactive "${SVN_URL}/trunk/readme.txt")"
if grep -Eq "$STABLE_RE" <<< "$svn_readme"; then
  echo "OK: trunk/readme.txt in SVN has Stable tag $TAG."
else
  echo "::error::trunk/readme.txt in SVN does not have Stable tag $TAG."
  exit 1
fi
