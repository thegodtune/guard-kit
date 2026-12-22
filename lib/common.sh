# shellcheck shell=bash
# Shared helpers for install.sh and the modules.

GK_ETC=/etc/tsfw-kit
GK_STATE=/var/lib/tsfw-kit
GK_OPT=/opt/tsfw-kit
GK_STATUS="$GK_STATE/install-status"   # one line per step: status|step|note

say()  { printf '%s\n' "$*"; }
# warn: the step goes on, but the final report lists it as degraded.
warn() { printf '  ! %s\n' "$*" >&2; printf 'degraded|%s|%s\n' "${GK_STEP:-?}" "$*" >> "$GK_STATUS"; }
have()   { command -v "$1" >/dev/null 2>&1; }
active() { systemctl is-active --quiet "$1" 2>/dev/null; }
installed() { dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii'; }

# Files are locked with chattr +i where the filesystem supports it; on one that
# doesn't (overlayfs, some network filesystems) they are simply left unlocked.
unlock() { local f; for f; do [ -e "$f" ] && chattr -i "$f" 2>/dev/null; done; return 0; }
lock()   { local f; for f; do [ -e "$f" ] && chattr +i "$f" 2>/dev/null; done; return 0; }

# put SRC DEST [MODE] [OWNER]: install a file with mode and owner set before it is locked.
put() {
  local src=$1 dst=$2 mode=${3:-644} owner=${4:-root}
  unlock "$dst"
  install -D -m "$mode" -o "$owner" -g "$(id -gn "$owner")" "$src" "$dst"
  lock "$dst"
}

# write DEST [MODE]: like put, from stdin.
write() {
  local dst=$1 mode=${2:-644} tmp
  tmp=$(mktemp)
  cat > "$tmp"
  put "$tmp" "$dst" "$mode"
  rm -f "$tmp"
}

# step NAME FUNCTION...: run one install step in a subshell with errexit on.
# A failure is recorded and the install carries on with the next step, so one
# broken piece never leaves the rest of the machine unprotected.
step() {
  local name=$1 rc; shift
  export GK_STEP=$name
  say ""; say "######## $name"
  ( set -e; "$@" ); rc=$?
  if [ $rc -eq 0 ]; then
    printf 'ok|%s|\n' "$name" >> "$GK_STATUS"
  else
    printf 'FAILED|%s|exit %s\n' "$name" "$rc" >> "$GK_STATUS"
    say "  !! $name failed (exit $rc); continuing with the next step"
  fi
  return 0
}

# json_merge FILE PYTHON-EXPR: edit a JSON file in place; `doc` is the parsed
# document (an empty {} if the file is missing or unreadable).
json_merge() {
  local file=$1 expr=$2 tmp
  tmp=$(mktemp)
  python3 -I - "$file" "$tmp" "$expr" <<'PY'
import json, sys
path, out, expr = sys.argv[1:4]
try:
    doc = json.load(open(path))
except Exception:
    doc = {}
exec(expr)
json.dump(doc, open(out, "w"), indent=2)
PY
  put "$tmp" "$file"
  rm -f "$tmp"
}

# config_set KEY JSON-VALUE: record a fact in /etc/tsfw-kit/config.json.
config_set() {
  local tmp; tmp=$(mktemp)
  python3 -I - "$GK_ETC/config.json" "$tmp" "$1" "$2" <<'PY'
import json, sys
path, out, key, value = sys.argv[1:5]
try:
    doc = json.load(open(path))
except Exception:
    doc = {}
doc[key] = json.loads(value)
json.dump(doc, open(out, "w"), indent=2)
PY
  put "$tmp" "$GK_ETC/config.json"
  rm -f "$tmp"
}

# config_add_component NAME: note that a component was installed (the self-test
# only checks what is actually there).
config_add_component() {
  local tmp; tmp=$(mktemp)
  python3 -I - "$GK_ETC/config.json" "$tmp" "$1" <<'PY'
import json, sys
path, out, name = sys.argv[1:4]
try:
    doc = json.load(open(path))
except Exception:
    doc = {}
doc["components"] = sorted(set(doc.get("components", [])) | {name})
json.dump(doc, open(out, "w"), indent=2)
PY
  put "$tmp" "$GK_ETC/config.json"
  rm -f "$tmp"
}

# The social-media choices: "## Name" groups in dns-guard's social-block.txt.
# (a layer on top may load this file from /opt/tsfw-kit without setting KIT)
GK_SOCIAL_LIST="${KIT:-$GK_OPT}/components/dns-guard/social-block.txt"
social_groups() { sed -n 's/^## //p' "$GK_SOCIAL_LIST"; }
# social_domains GROUP...: the names each group blocks.
social_domains() {
  awk -v want="$(printf '%s\n' "$@")" 'BEGIN{n=split(want,w,"\n"); for(i=1;i<=n;i++) if(w[i]!="") ok[w[i]]=1}
    /^## /{g=substr($0,4); next} /^#/||!NF{next} (g in ok){print}' "$GK_SOCIAL_LIST"
}
