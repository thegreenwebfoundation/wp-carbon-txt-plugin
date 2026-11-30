#!/usr/bin/env bash
#
# Prepare a WordPress.org SVN release from this git tree — without committing.
#
# What it does: checks version consistency, builds, packages with
# `wp-scripts plugin-zip` (so .distignore decides the file list), asserts the
# packaged tree contains nothing that should not ship, then rsyncs it into the
# SVN working copy's trunk and reports exactly what `svn commit` would upload.
#
# What it never does: `svn commit`, `svn cp`, or anything that needs the SVN
# password. Those stay with the human. It also never reads, stores or passes a
# credential: if the SVN client has no cached auth, the one network call it
# makes (`svn up`, read-only) fails and the script stops.
#
# Usage
#   scripts/svn-release.sh                  build, verify, sync into SVN trunk
#   scripts/svn-release.sh --stage-only     build + verify only (no SVN writes)
#   scripts/svn-release.sh --no-build       reuse the existing zip
#   scripts/svn-release.sh --published 0.5  verify what WordPress.org is serving
#   scripts/svn-release.sh --help
#
# Environment
#   SVN_WC   SVN working copy (default: ~/wp-org/svn/<slug>)
#   SLUG     plugin slug (default: this directory's name)
#
set -uo pipefail

# Agent harnesses often run with a minimal PATH; svn and npm usually live in
# Homebrew on macOS. Add those prefixes when they exist.
for _p in /opt/homebrew/bin /usr/local/bin; do
	case ":$PATH:" in *":$_p:"*) ;; *) [ -d "$_p" ] && PATH="$_p:$PATH" ;; esac
done
export PATH
unset _p

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SLUG=${SLUG:-$(basename -- "$ROOT")}
SVN_WC=${SVN_WC:-$HOME/wp-org/svn/$SLUG}
MODE=release
DO_BUILD=1
DO_SVN_UP=1
PUBLISHED_VER=

usage() {
	sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
	case $1 in
		--stage-only) MODE=stage ;;
		--no-build) DO_BUILD=0 ;;
		--no-svn-up) DO_SVN_UP=0 ;;
		--svn-wc) SVN_WC=${2:?--svn-wc needs a path}; shift ;;
		--published) MODE=published; PUBLISHED_VER=${2:?--published needs a version}; shift ;;
		-h|--help) usage; exit 0 ;;
		*) printf 'Unknown option: %s (try --help)\n' "$1" >&2; exit 2 ;;
	esac
	shift
done

fail() { printf '\nFAIL  %s\n' "$*" >&2; exit 1; }
ok()   { printf '  ok    %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

# 0.5 and 0.5.0 are the same release; anything else must match exactly.
norm_ver() { printf '%s' "$1" | tr -d '[:space:]' | sed 's/\.0$//'; }

require() {
	command -v "$1" >/dev/null 2>&1 || fail "$1 not found on PATH"
}

# ---------------------------------------------------------------- published --
if [ "$MODE" = published ]; then
	require curl
	require unzip
	tmp=$(mktemp -d) || fail "could not create a temp dir"
	trap 'rm -rf "$tmp"' EXIT

	url_ver="https://downloads.wordpress.org/plugin/$SLUG.$PUBLISHED_VER.zip"
	url_latest="https://downloads.wordpress.org/plugin/$SLUG.zip"
	step "Fetching the published package for $PUBLISHED_VER"
	if curl -fsSL -o "$tmp/published.zip" "$url_ver" 2>/dev/null; then
		ok "$url_ver"
	else
		warn "$url_ver not available, falling back to the current stable tag"
		curl -fsSL -o "$tmp/published.zip" "$url_latest" || fail "could not download $url_latest"
		ok "$url_latest"
	fi

	unzip -qq "$tmp/published.zip" -d "$tmp/x" || fail "downloaded zip is not a valid archive"
	src=$(find "$tmp/x" -maxdepth 1 -mindepth 1 -type d | head -1)
	[ -n "$src" ] || fail "downloaded zip has no top-level plugin directory"

	step "Inspecting $SLUG.$PUBLISHED_VER.zip"
	junk=$(find "$src" \( -name '*.po' -o -name '*.mo' -o -name '*.pot' -o -name '.DS_Store' -o -name '*.zip' -o -name '.git*' \) -o -path '*/languages/*.json' | head -20)
	[ -z "$junk" ] || fail "published package contains files that should not ship:
$junk"
	ok "no translation sources, .DS_Store, archives or VCS leftovers"
	[ -f "$src/readme.txt" ] || fail "readme.txt missing from the published package"
	ok "readme.txt present"

	pub_stable=$(sed -n 's/^Stable tag:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$src/readme.txt" | head -1)
	main=$(find "$src" -maxdepth 1 -name '*.php' | while read -r f; do grep -lq 'Plugin Name:' "$f" && printf '%s\n' "$f"; done | head -1)
	[ -n "$main" ] || fail "no main plugin file in the published package"
	pub_header=$(sed -n 's/^[[:space:]]*\*[[:space:]]*Version:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$main" | head -1)
	ok "published version: header $pub_header, stable tag $pub_stable"
	[ "$(norm_ver "$pub_header")" = "$(norm_ver "$PUBLISHED_VER")" ] ||
		fail "published header version $pub_header does not match requested $PUBLISHED_VER"
	[ "$(norm_ver "$pub_stable")" = "$(norm_ver "$PUBLISHED_VER")" ] ||
		fail "published stable tag $pub_stable does not match requested $PUBLISHED_VER"

	step "Plugin page"
	code=$(curl -s -o "$tmp/page.html" -w '%{http_code}' "https://wordpress.org/plugins/$SLUG/")
	ok "https://wordpress.org/plugins/$SLUG/ → HTTP $code"
	grep -q 'External services' "$tmp/page.html" &&
		ok "the \"External services\" section renders on the public page" ||
		warn "could not find the \"External services\" section in the rendered page"
	printf '\nPublished artifact verified.\n'
	exit 0
fi

# ---------------------------------------------------------------- preflight --
step "Preflight"
for bin in npm rsync find; do require "$bin"; done
[ -f "$ROOT/package.json" ] || fail "no package.json in $ROOT"
# .distignore is the single source of truth for what ships. Note that
# `wp-scripts plugin-zip` does NOT read it (it hardcodes a glob list that
# includes languages/**), so packaging below is rsync + .distignore.
[ -f "$ROOT/.distignore" ] || fail "no .distignore in $ROOT — that file defines what ships"
ok "file list comes from .distignore"

MAIN_FILE=$(find "$ROOT" -maxdepth 1 -name '*.php' | while read -r f; do
	grep -lq 'Plugin Name:' "$f" && printf '%s\n' "$f"; done | head -1)
[ -n "$MAIN_FILE" ] || fail "no main plugin file with a 'Plugin Name:' header in $ROOT"
ok "main plugin file: $(basename -- "$MAIN_FILE")"

if [ "$MODE" = release ]; then
	command -v svn >/dev/null 2>&1 || fail "the svn CLI is not on PATH
Versions.app can't drive a working copy on its own here. Install the command line client:
  brew install subversion
Then cache your SVN auth once with:  svn up \"$SVN_WC\"
(Versions can still do the final commit on the same working copy.)"
	[ -d "$SVN_WC/.svn" ] || fail "no SVN working copy at $SVN_WC
Create it once with:
  mkdir -p \"$(dirname -- "$SVN_WC")\" && svn co https://plugins.svn.wordpress.org/$SLUG \"$SVN_WC\""
	[ -d "$SVN_WC/trunk" ] || fail "$SVN_WC/trunk missing — is this the right working copy?"
	ok "SVN working copy: $SVN_WC"
fi

# ------------------------------------------------ version / readme coherence --
step "Version consistency"
header_ver=$(sed -n 's/^[[:space:]]*\*[[:space:]]*Version:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$MAIN_FILE" | head -1)
stable_tag=$(sed -n 's/^Stable tag:[[:space:]]*\([^[:space:]]*\).*/\1/p' "$ROOT/readme.txt" 2>/dev/null | head -1)
pkg_ver=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/package.json" | head -1)
[ -f "$ROOT/readme.txt" ] || fail "readme.txt missing — WordPress.org needs it"
[ -n "$header_ver" ] || fail "could not read Version: from $(basename -- "$MAIN_FILE")"
[ -n "$stable_tag" ] || fail "could not read Stable tag: from readme.txt"

ok "header Version: $header_ver"
ok "readme Stable tag: $stable_tag"
[ -n "$pkg_ver" ] && ok "package.json version: $pkg_ver"

[ "$(norm_ver "$header_ver")" = "$(norm_ver "$stable_tag")" ] ||
	fail "Version ($header_ver) and Stable tag ($stable_tag) disagree"
[ -z "$pkg_ver" ] || [ "$(norm_ver "$pkg_ver")" = "$(norm_ver "$header_ver")" ] ||
	fail "package.json version ($pkg_ver) disagrees with the plugin header ($header_ver)"

readme_name=$(sed -n 's/^=== \(.*\) ===[[:space:]]*$/\1/p' "$ROOT/readme.txt" | head -1)
header_name=$(sed -n 's/^[[:space:]]*\*[[:space:]]*Plugin Name:[[:space:]]*\(.*[^[:space:]]\).*/\1/p' "$MAIN_FILE" | head -1)
[ -z "$readme_name" ] || [ "$readme_name" = "$header_name" ] ||
	warn "readme title \"$readme_name\" differs from Plugin Name \"$header_name\" (the readme wins on the public page)"

readme_bytes=$(wc -c <"$ROOT/readme.txt" | tr -d '[:space:]')
[ "$readme_bytes" -le 10240 ] && ok "readme.txt is $readme_bytes bytes" ||
	warn "readme.txt is $readme_bytes bytes — the handbook says files over 10k may cause errors"

# ------------------------------------------------------------ build + tree --
step "Package"
tmp=$(mktemp -d) || fail "could not create a temp dir"
trap 'rm -rf "$tmp"' EXIT

if [ "$DO_BUILD" = 1 ]; then
	set -o pipefail
	build_log=$tmp/build.log
	(cd "$ROOT" && npm run build) >"$build_log" 2>&1
	status=$?
	set +o pipefail
	if [ $status -ne 0 ]; then
		tail -30 "$build_log" >&2
		fail "npm run build failed (see output above)"
	fi
	[ -f "$ROOT/build/index.js" ] || fail "build/index.js missing after npm run build"
	ok "npm run build"
fi

SRC=$tmp/stage
mkdir -p "$SRC"
rsync -a --delete \
	--exclude-from="$ROOT/.distignore" \
	--exclude='.git' --exclude='.svn' --exclude='.DS_Store' \
	--exclude='*.zip' --exclude='*.log' --exclude='node_modules' --exclude='vendor' \
	"$ROOT/" "$SRC/" || fail "rsync could not stage the package"
ok "staged from the git tree using .distignore"

# --------------------------------------------------- assertions on the tree --
step "What would ship"
files=$(find "$SRC" -type f | wc -l | tr -d '[:space:]')
ok "$files files"
find "$SRC" -type f | sed "s|^$SRC/|  - |" | sort | head -40

junk=$(find "$SRC" \( -name '*.po' -o -name '*.mo' -o -name '*.pot' -o -name '.DS_Store' \
	-o -name '*.zip' -o -name '*.log' -o -name '.git*' -o -name '.svn' \
	-o -name 'node_modules' -o -name 'vendor' \) -o -path '*/languages/*.json' | head -20)
if [ -n "$junk" ]; then
	printf '%s\n' "$junk" >&2
	fail "the package contains files that must not ship (translation sources, .DS_Store, archives, VCS metadata, vendor/node tree)"
fi
ok "no translation sources, .DS_Store, archives, VCS metadata, node_modules or vendor"
[ ! -e "$SRC/assets" ] ||
	fail "assets/ reached the package — listing images belong in the SVN /assets directory, keep /assets in .distignore"
ok "no listing assets"

[ -f "$SRC/$(basename -- "$MAIN_FILE")" ] ||
	fail "$(basename -- "$MAIN_FILE") is not at the root of the package (downloads would break)"
ok "main plugin file at the package root"
[ -f "$SRC/build/index.js" ] || fail "build/index.js missing from the package"
ok "build/index.js present"
[ -f "$SRC/src/index.js" ] && ok "source (src/) included" ||
	{ grep -qiE 'github\.com|codeberg\.org' "$SRC/readme.txt" &&
		ok "source not included, but readme.txt links to the development location" ||
		warn "source (src/) not included and readme.txt links to no public repo — guideline 4 needs one of the two"; }

# ------------------------------------------------------------------- sync ----
if [ "$MODE" = stage ]; then
	step "Stage-only"
	printf 'Package verified. No SVN writes were made.\n'
	printf 'Next: create the working copy, then run without --stage-only:\n'
	printf '  mkdir -p "%s" && svn co https://plugins.svn.wordpress.org/%s "%s"\n' \
		"$(dirname -- "$SVN_WC")" "$SLUG" "$SVN_WC"
	exit 0
fi

if [ "$DO_SVN_UP" = 1 ]; then
	step "svn up (read-only)"
	if ! svn up --non-interactive "$SVN_WC" >"$tmp/up.log" 2>&1; then
		cat "$tmp/up.log" >&2
		fail "svn up failed. If this is an auth error, run 'svn up $SVN_WC' once by hand so the client caches your SVN password, then re-run this script (it never asks for a credential itself)."
	fi
	ok "working copy up to date"
fi

tag_dir=$SVN_WC/tags/$(printf '%s' "$header_ver" | tr -d '[:space:]')
[ -e "$tag_dir" ] && fail "tags/$header_ver already exists — bump the version before releasing again"

step "Syncing the package into trunk"
rsync_changes=$(rsync -a --delete --itemize-changes "$SRC/" "$SVN_WC/trunk/" | grep -c '^[<>]c\|^[<>]f\|^[<>]d' || true)
ok "rsync applied, $rsync_changes changed entr(y|ies)"
svn add --force "$SVN_WC/trunk" >/dev/null 2>&1
ok "svn add --force trunk"

step "svn status"
svn_status=$(svn status "$SVN_WC")
printf '%s\n' "$svn_status" | grep -v '^$' | head -60
status_count=$(printf '%s\n' "$svn_status" | grep -c '^[AMD!]' || true)
unknown=$(printf '%s\n' "$svn_status" | grep -c '^?' || true)
[ "$unknown" -eq 0 ] || fail "$unknown unversioned file(s) in trunk — inspect the '?' entries above"
[ "$status_count" -gt 0 ] || warn "trunk already matches the package: nothing to commit"
printf '%s\n' "$svn_status" | grep -q '^!' &&
	fail "trunk has missing files ('!') — run 'svn resolve' or commit the deletions deliberately"

step "svn diff --summarize"
svn diff --summarize "$SVN_WC" | head -40
printf '  (added: %s, modified: %s, deleted: %s)\n' \
	"$(printf '%s\n' "$svn_status" | grep -c '^A' || true)" \
	"$(printf '%s\n' "$svn_status" | grep -c '^M' || true)" \
	"$(printf '%s\n' "$svn_status" | grep -c '^D' || true)"

cat <<EOF

== Next: yours to run (this script never commits)

  cd "$SVN_WC"
  svn cp trunk tags/$header_ver
  svn ci -m "$SLUG $header_ver: <what changed>"

One commit covers trunk + tag in a single revision. Then verify the published
artifact (takes a few minutes to rebuild):

  "$ROOT/scripts/svn-release.sh" --published $header_ver

To undo the local sync instead:  cd "$SVN_WC" && svn revert -R .
EOF
