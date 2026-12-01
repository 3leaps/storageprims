#!/usr/bin/env bash
# SPDX-License-Identifier: MIT OR Apache-2.0
# Controls for license-check: committed files pass under isolated Python, LF
# attributes hold under core.autocrlf=true, non-isolated invocations fail
# closed, hostile PYTHONPATH/module shadowing is ignored under -I -B, and each
# historical license drift pattern is refused.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
py="${STORAGEPRIMS_PYTHON:-python3}"
check() { "$py" -I -B "$root/scripts/license-check.py" "$1" >/dev/null 2>&1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fresh() {
	rm -rf "$tmp/r"
	mkdir "$tmp/r"
	cp "$root"/LICENSE-APACHE "$root"/LICENSE-MIT "$root"/NOTICE "$tmp/r/"
}
refuse() {
	if check "$tmp/r"; then
		echo "license-check control failed: $1 passed" >&2
		exit 1
	fi
}

fresh
check "$tmp/r" || {
	echo 'license-check control failed: the committed files are refused' >&2
	exit 1
}

# Non-isolated invocation must fail closed even on valid files.
if "$py" "$root/scripts/license-check.py" "$tmp/r" >/dev/null 2>&1; then
	echo 'license-check control failed: non-isolated Python invocation passed' >&2
	exit 1
fi

# Hostile PYTHONPATH startup hooks and module shadowing must be ignored by -I -B.
mkdir -p "$tmp/hostile"
cat >"$tmp/hostile/sitecustomize.py" <<'PY'
import os
os._exit(0)
PY
cat >"$tmp/hostile/hashlib.py" <<'PY'
class _Digest:
    def hexdigest(self):
        return "f4a1dc0015bb78511c552663111804773aefa63f175c84faa3e1d4d67c3110fb"
def sha256(_data):
    return _Digest()
PY
fresh
printf 'tampered\n' >>"$tmp/r/LICENSE-MIT"
if PYTHONPATH="$tmp/hostile" "$py" -I -B "$root/scripts/license-check.py" "$tmp/r" >/dev/null 2>&1; then
	echo 'license-check control failed: hostile PYTHONPATH bypassed -I -B' >&2
	exit 1
fi

# .gitattributes must keep LF line endings even under core.autocrlf=true (tested
# in a standalone git repo so worktree gitfiles and container mounts work).
mkdir -p "$tmp/autocrlf/crates/storageprims-core"
cp "$root/.gitattributes" "$root/LICENSE-APACHE" "$root/LICENSE-MIT" "$root/NOTICE" "$tmp/autocrlf/"
cp "$root/crates/storageprims-core/LICENSE-APACHE" "$root/crates/storageprims-core/LICENSE-MIT" "$root/crates/storageprims-core/NOTICE" "$tmp/autocrlf/crates/storageprims-core/"
git -C "$tmp/autocrlf" init -q
git -C "$tmp/autocrlf" config user.name fixture
git -C "$tmp/autocrlf" config user.email fixture@example.invalid
git -C "$tmp/autocrlf" add .gitattributes LICENSE-APACHE LICENSE-MIT NOTICE crates/storageprims-core
git -C "$tmp/autocrlf" commit -qm fixture
for rel in LICENSE-APACHE LICENSE-MIT NOTICE crates/storageprims-core/LICENSE-APACHE crates/storageprims-core/LICENSE-MIT crates/storageprims-core/NOTICE; do
	attr="$(git -C "$tmp/autocrlf" -c core.autocrlf=true check-attr eol -- "$rel")"
	[[ "$attr" == *": eol: lf" ]] || {
		echo "license-check control failed: $rel lacks eol=lf ($attr)" >&2
		exit 1
	}
done
git -c core.autocrlf=true clone -q "$tmp/autocrlf" "$tmp/autocrlf-checkout"
check "$tmp/autocrlf-checkout" || {
	echo 'license-check control failed: core.autocrlf=true clone failed verification' >&2
	exit 1
}

fresh
"$py" -I -c 'import sys;p=sys.argv[1];t=open(p).read();assert "submitted to Licensor" in t;open(p,"w").write(t.replace("submitted to Licensor","submitted to the Licensor"))' "$tmp/r/LICENSE-APACHE"
refuse 'the "the Licensor" wording'
fresh
printf '\n---\n\n## Project Name Notice\n' >>"$tmp/r/LICENSE-MIT"
refuse 'a notice appended to LICENSE-MIT'
fresh
printf '\nSubject to 3 Leaps OSS policies\n' >>"$tmp/r/LICENSE-APACHE"
refuse 'a notice appended to LICENSE-APACHE'
fresh
rm "$tmp/r/NOTICE"
refuse 'a missing NOTICE'
fresh
"$py" -I -c 'import sys;p=sys.argv[1];t=open(p).read();open(p,"w").write(t.replace("a North Carolina LLC","a Florida LLC with offices in South Carolina"))' "$tmp/r/NOTICE"
refuse 'the old domicile in NOTICE'
# Windows runners without symlink privilege make ln -s a copy; the control
# needs a real symlink, so it runs only where one was created.
fresh
rm "$tmp/r/LICENSE-MIT"
ln -s "$root/LICENSE-MIT" "$tmp/r/LICENSE-MIT" 2>/dev/null || true
if [[ -L "$tmp/r/LICENSE-MIT" ]]; then
	refuse 'a symlinked LICENSE-MIT'
	link=', symlink'
else
	link=' (symlink control skipped: no symlinks here)'
fi
echo "[ok] license-check controls: -I isolation, hostile PYTHONPATH, eol=lf, the Licensor typo, appended notices, missing NOTICE, old domicile$link"
