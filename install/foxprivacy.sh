#!/bin/sh
#
# FoxPrivacy - turn off Firefox telemetry, sponsored content, and nagging
# without breaking Firefox.
#
# Builds a Firefox enterprise policies.json from the feature manifest and
# installs it where Firefox reads it, backing up whatever was there first.
#
# Requires only a POSIX shell and awk. No jq, no python, no package manager.
# Run with no arguments for the interactive menu.

set -eu

FOXPRIVACY_VERSION="2.0.0-rc.1"

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(dirname "$script_dir")

# Test hook: prefixes every path the script touches, so a full install and
# uninstall cycle can run against a temporary directory without root.
ROOT="${FOXPRIVACY_ROOT:-}"

DRY_RUN=0
FORCE=0
CREATED_DIR=0
TARGET=""
ORIGINAL_ARGS=""

# ---------------------------------------------------------------- output ----

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$(printf '\033[0m'); C_BOLD=$(printf '\033[1m'); C_DIM=$(printf '\033[2m')
  C_RED=$(printf '\033[31m'); C_GREEN=$(printf '\033[32m'); C_YELLOW=$(printf '\033[33m')
  C_BLUE=$(printf '\033[34m')
else
  C_RESET=''; C_BOLD=''; C_DIM=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''
fi

die()  { printf '%serror:%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
warn() { printf '%swarning:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
info() { printf '%s\n' "$*"; }
ok()   { printf '%sOK%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }

# -------------------------------------------------------------- manifest ----

# The manifest lives beside the script in a checkout, or is appended to this
# file after the marker below in the single file release build. It is appended
# as comment lines so the distributed file stays valid shell all the way down
# and can be checked with sh -n and shellcheck; raw text would trip on the first
# apostrophe. A script piped straight into a shell cannot read its own tail,
# which is one reason the documented one liner downloads to a file first.
load_manifest() {
  if [ -n "${FOXPRIVACY_MANIFEST:-}" ]; then
    [ -f "$FOXPRIVACY_MANIFEST" ] || die "manifest not found: $FOXPRIVACY_MANIFEST"
    cat "$FOXPRIVACY_MANIFEST"
    return
  fi
  # A release build carries its own manifest and must use it. Checking the
  # filesystem first would let an unrelated checkout nearby silently override
  # what the downloaded file says it does.
  if [ -f "$0" ] && grep -q '^#__MANIFEST__$' "$0" 2>/dev/null; then
    awk 'f { sub(/^# ?/, ""); print } /^#__MANIFEST__$/ { f = 1 }' "$0"
    return
  fi
  if [ -f "$repo_root/policies/features.conf" ]; then
    cat "$repo_root/policies/features.conf"
    return
  fi
  if [ -f "$script_dir/features.conf" ]; then
    cat "$script_dir/features.conf"
    return
  fi
  die "no feature manifest found.
  Looked for policies/features.conf beside the script and for an embedded copy.
  If you piped this script into a shell, download it to a file and run that
  instead: the embedded manifest can only be read from a real file."
}

# ------------------------------------------------------------ awk helpers ----

# One pass over the manifest producing a record per feature, which every menu
# and listing then reads. Four separate awk programs re-parsing the file for
# each field cost 163 processes to draw one screen.
# shellcheck disable=SC2016  # awk program: $0 and $1 are awk's, not the shell's
AWK_RECORDS='
  function flush() {
    if (cur != "") printf "%s|%s|%s|%s|%s\n", cur, name, summary, cost, presets
  }
  /^[ \t]*#/ { next }
  {
    ci = index($0, ":")
    if (ci == 0) next
    k = substr($0, 1, ci - 1)
    v = substr($0, ci + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
    if (k == "feature") {
      flush()
      cur = v; name = ""; summary = ""; cost = ""; presets = ""
      next
    }
    if (k == "name") name = v
    else if (k == "summary") summary = v
    else if (k == "cost") cost = v
    else if (k == "presets") presets = v
  }
  END { flush() }
'

# shellcheck disable=SC2016  # awk program: $0 and $1 are awk's, not the shell's
AWK_BUILD='
  function fail(m) { printf "manifest error: %s\n", m | "cat 1>&2"; failed = 1; exit 3 }

  function jval(v) {
    if (v ~ /["\\]/) fail("value contains a quote or backslash: " v)
    if (v == "true" || v == "false") return v
    if (v ~ /^-?[0-9]+$/) return v
    return "\"" v "\""
  }

  function addpolicy(v,   ei, path, value, np, parts, i, parent, node, full) {
    ei = index(v, " = ")
    if (ei == 0) fail("policy line is not <key> = <value>: " v)
    path = substr(v, 1, ei - 1)
    value = substr(v, ei + 3)
    np = split(path, parts, ".")
    if (np > maxdepth) fail("policy keys nest at most " maxdepth " deep: " path)
    if (parts[1] == "Preferences") fail("use pref: lines, not a Preferences policy")
    parent = ""
    for (i = 1; i <= np; i++) {
      node = parts[i]
      if (node == "") fail("policy key has an empty path component: " path)
      full = (parent == "" ? node : parent "." node)
      if (i < np) {
        if (full in isleaf) fail("policy " full " is used both as a value and as a group")
        hasgroup[full] = 1
      } else {
        if (full in hasgroup) fail("policy " full " is used both as a value and as a group")
        isleaf[full] = 1
        leafval[full] = value
      }
      if (!((parent SUBSEP node) in seenchild)) {
        seenchild[parent SUBSEP node] = 1
        # The increment is its own statement on purpose. Inside a concatenation
        # mawk parses "parent SUBSEP ++childn[parent]" as two additions, the
        # increment never happens, and every nested policy silently becomes {}.
        childn[parent] = childn[parent] + 1
        childorder[parent SUBSEP childn[parent]] = node
      }
      parent = full
    }
  }

  function pad(n,   s, i) { s = ""; for (i = 0; i < n; i++) s = s " "; return s }

  # render and children call each other to walk the tree to whatever depth the
  # manifest declared. A policy group is only ever a group of keys, so the two
  # cases are a value and a brace.
  function render(full, node, indent,   p) {
    p = pad(indent)
    if (full in isleaf) return p "\"" node "\": " jval(leafval[full])
    return p "\"" node "\": {\n" children(full, indent + 2) p "}"
  }

  function children(prefix, indent,   out, i, node, full) {
    out = ""
    for (i = 1; i <= childn[prefix]; i++) {
      node = childorder[prefix SUBSEP i]
      full = (prefix == "" ? node : prefix "." node)
      out = out render(full, node, indent) (i < childn[prefix] ? ",\n" : "\n")
    }
    return out
  }

  function addpref(v,   ei, name, rest, sp, value, status) {
    ei = index(v, " = ")
    if (ei == 0) fail("pref line is not <name> = <value> [status]: " v)
    name = substr(v, 1, ei - 1)
    rest = substr(v, ei + 3)
    sp = index(rest, " ")
    if (sp == 0) { value = rest; status = "default" }
    else { value = substr(rest, 1, sp - 1); status = substr(rest, sp + 1) }
    if (status != "default" && status != "locked" && status != "user" && status != "clear")
      fail("preference status must be default, locked, user, or clear: " status)
    if (name ~ /^Preferences$/) fail("a preference cannot be named Preferences")
    if (!(name in seenpref)) { seenpref[name] = 1; preforder[++npref] = name }
    prefval[name] = value; prefstatus[name] = status
  }

  BEGIN {
    n = split(want, w, " ")
    for (i = 1; i <= n; i++) sel[w[i]] = 1
    npref = 0; nfrag = 0; failed = 0
    # Firefox own schema nests four deep at its deepest (ContentAnalysis).
    # Anything past that is a typo rather than a policy.
    maxdepth = 4
  }

  /^[ \t]*#/ { next }
  {
    ci = index($0, ":")
    if (ci == 0) next
    k = substr($0, 1, ci - 1)
    v = substr($0, ci + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
    if (k == "feature") { cur = v; next }
    if (!(cur in sel)) next
    if (k == "policy") addpolicy(v)
    else if (k == "pref") addpref(v)
  }

  END {
    if (failed) exit 3
    root = ""
    for (i = 1; i <= childn[root]; i++) {
      top = childorder[root SUBSEP i]
      frags[++nfrag] = render(top, top, 4)
    }
    if (npref > 0) {
      frag = "    \"Preferences\": {\n"
      for (i = 1; i <= npref; i++) {
        p = preforder[i]
        frag = frag "      \"" p "\": {\n"
        frag = frag "        \"Value\": " jval(prefval[p]) ",\n"
        frag = frag "        \"Status\": \"" prefstatus[p] "\"\n"
        frag = frag "      }"
        frag = frag (i < npref ? ",\n" : "\n")
      }
      frag = frag "    }"
      frags[++nfrag] = frag
    }
    printf "{\n  \"policies\": {\n"
    for (i = 1; i <= nfrag; i++) printf "%s%s\n", frags[i], (i < nfrag ? "," : "")
    printf "  }\n}\n"
  }
'

records() { printf '%s\n' "$RECORDS"; }

all_ids() { records | cut -d'|' -f1; }

preset_ids() {
  records | awk -F'|' -v want="$1" \
    '{ n = split($5, p, " "); for (i = 1; i <= n; i++) if (p[i] == want) print $1 }'
}

preset_names() {
  records | awk -F'|' \
    '{ n = split($5, p, " ")
       for (i = 1; i <= n; i++) if (!(p[i] in seen)) { seen[p[i]] = 1; print p[i] } }'
}

feature_exists() { all_ids | grep -qxF "$1"; }

build_json() {
  printf '%s\n' "$MANIFEST" | awk -v want="$1" "$AWK_BUILD" ||
    die "could not build policies.json from the manifest"
}

# ----------------------------------------------------------- environment ----

platform() {
  case "$(uname -s)" in
    Linux)  printf 'linux' ;;
    Darwin) printf 'macos' ;;
    *)      printf 'unsupported' ;;
  esac
}

default_target() {
  case "$(platform)" in
    linux) printf '%s/etc/firefox/policies/policies.json' "$ROOT" ;;
    macos) printf '%s/Applications/Firefox.app/Contents/Resources/distribution/policies.json' "$ROOT" ;;
    *)     die "unsupported platform: $(uname -s). Windows uses install/foxprivacy.ps1." ;;
  esac
}

default_state_dir() {
  if [ -n "${FOXPRIVACY_STATE_DIR:-}" ]; then printf '%s' "$FOXPRIVACY_STATE_DIR"; return; fi
  case "$(platform)" in
    linux) printf '%s/var/lib/foxprivacy' "$ROOT" ;;
    macos) printf '%s/Library/Application Support/FoxPrivacy' "$ROOT" ;;
    *)     die "unsupported platform: $(uname -s)" ;;
  esac
}

# Every integrity check rests on this. Without it, verify would compare two
# identical placeholders and pass, so a missing tool has to be fatal rather
# than quietly permissive.
# uid:gid of a path, on GNU and BSD stat alike. Empty if neither works.
owner_of() {
  stat -c '%u:%g' "$1" 2>/dev/null || stat -f '%u:%g' "$1" 2>/dev/null || printf ''
}

# A directory created as root inside a tree somebody else owns would lock them
# out of their own installation: on macOS an application bundle usually belongs
# to whoever installed it, so one sudo install would make sudo permanent.
# Matching the parent grants nothing new, because whoever owns the parent can
# already replace anything inside it.
match_parent_owner() {
  [ "$(id -u)" = "0" ] || return 0
  command -v chown >/dev/null 2>&1 || return 0
  _owner=$(owner_of "$(dirname "$1")")
  [ -n "$_owner" ] || return 0
  [ "$_owner" = "0:0" ] && return 0
  chown "$_owner" "$1" 2>/dev/null || true
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    die "neither sha256sum nor shasum is available.
  FoxPrivacy uses checksums to tell its own file apart from yours, and will
  not install without them."
  fi
}

warn_alternate_packaging() {
  [ "$(platform)" = "linux" ] || return 0
  [ -z "$ROOT" ] || return 0
  found=""
  [ -d /snap/firefox ] && found="snap"
  if command -v flatpak >/dev/null 2>&1 && flatpak info org.mozilla.firefox >/dev/null 2>&1; then
    found="${found:+$found and }flatpak"
  fi
  [ -n "$found" ] || return 0
  warn "Firefox from $found detected.
  Policies are written to the system location, which the distribution package
  reads. Whether the $found build reads it too is not confirmed by this project.
  After installing, open about:policies and check the Active tab is not empty.
  Please report what you find: https://github.com/andreas-glaser/FoxPrivacy/issues"
}

# ------------------------------------------------------------------ state ----

# The record lives beside the policy file it describes. Anyone who can write one
# can write the other, so uninstalling never needs more privilege than installing
# did. On macOS that is the difference between needing sudo and not: application
# bundles are usually owned by the user who installed them, while
# /Library/Application Support is not.
state_file() {
  printf '%s/.foxprivacy-state' "$(dirname "${TARGET:-$(default_target)}")"
}

# Releases up to 1.0.0 kept it in a system directory. Still read, so an install
# made by those versions can still be verified and removed.
legacy_state_file() { printf '%s/state' "$(default_state_dir)"; }

active_state_file() {
  if [ -f "$(state_file)" ]; then printf '%s' "$(state_file)"
  elif [ -f "$(legacy_state_file)" ]; then printf '%s' "$(legacy_state_file)"
  else printf '%s' "$(state_file)"; fi
}

state_get() {
  _sf=$(active_state_file)
  [ -f "$_sf" ] || return 1
  sed -n "s/^$1=//p" "$_sf"
}

state_get_or_empty() { state_get "$1" 2>/dev/null || printf ''; }

check_state() {
  [ -n "$1" ] && [ -n "$2" ] && return 0
  die "the record at $(state_file) is incomplete or unreadable.
  FoxPrivacy will not act on a record it cannot understand, because it cannot
  tell which file is ours. Inspect that file, and if the policy file at the
  platform default is yours to remove, remove both by hand."
}

write_state() {
  dir=$(dirname "$(state_file)")
  (umask 022 && mkdir -p "$dir") 2>/dev/null || return 1
  {
    printf 'version=%s\n' "$FOXPRIVACY_VERSION"
    printf 'installed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'profile=%s\n' "$1"
    printf 'target=%s\n' "$2"
    printf 'backup=%s\n' "$3"
    printf 'sha256=%s\n' "$4"
    printf 'features=%s\n' "$5"
    printf 'created_dir=%s\n' "${CREATED_DIR:-0}"
  } > "$(state_file)" 2>/dev/null || return 1
  chmod 644 "$(state_file)"
  match_parent_owner "$(state_file)"
}

# --------------------------------------------------------------- selection ----

sel_has() { case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac; }

sel_add() { if sel_has "$1" "$2"; then printf '%s' "$1"; else printf '%s' "${1:+$1 }$2"; fi; }

sel_remove() {
  out=""
  # Deliberate word splitting: selections are space separated lists of ids.
  # shellcheck disable=SC2086
  for _id in $1; do [ "$_id" = "$2" ] || out="${out:+$out }$_id"; done
  printf '%s' "$out"
}

sel_toggle() {
  if sel_has "$1" "$2"; then sel_remove "$1" "$2"; else sel_add "$1" "$2"; fi
}

# Reorders a selection into manifest order so generated files are stable.
sel_normalise() {
  out=""
  # shellcheck disable=SC2086
  for _id in $(all_ids); do sel_has "$1" "$_id" && out="${out:+$out }$_id"; done
  printf '%s' "$out"
}

count_words() { printf '%s' "$1" | wc -w | tr -d ' '; }

# ------------------------------------------------------------------ verbs ----

cmd_list() {
  printf '%sFoxPrivacy features%s\n\n' "$C_BOLD" "$C_RESET"
  records | awk -F'|' -v b="$C_BOLD" -v r="$C_RESET" -v d="$C_DIM" -v y="$C_YELLOW" '
    {
      printf "  %s%-26s%s %s\n", b, $1, r, $2
      printf "  %-26s %s%s%s\n", "", d, $3, r
      printf "  %-26s %sin: %s%s\n", "", d, $5, r
      if ($4 != "") printf "  %-26s %scost: %s%s\n", "", y, $4, r
      printf "\n"
    }'
}

cmd_verify() {
  target="${TARGET:-$(default_target)}"

  if [ ! -f "$(active_state_file)" ]; then
    if [ -f "$target" ]; then
      printf '%snot installed by FoxPrivacy%s\n' "$C_YELLOW" "$C_RESET"
      info "A policies.json exists at $target but FoxPrivacy did not put it there."
      return 2
    fi
    printf '%snot installed%s\n' "$C_YELLOW" "$C_RESET"
    info "No policy file at $target"
    return 1
  fi

  recorded_target=$(state_get target)
  recorded_sha=$(state_get sha256)
  check_state "$recorded_target" "$recorded_sha"

  if [ ! -f "$recorded_target" ]; then
    printf '%smissing%s\n' "$C_RED" "$C_RESET"
    info "FoxPrivacy installed $recorded_target but it is gone."
    info "A Firefox update may have removed it. Re-run the installer."
    return 2
  fi

  if [ "$(sha256 "$recorded_target")" != "$recorded_sha" ]; then
    printf '%schanged%s\n' "$C_YELLOW" "$C_RESET"
    info "$recorded_target has been modified since FoxPrivacy installed it."
    info "Re-run the installer to restore it, or leave it if the change was yours."
    return 2
  fi

  ok "installed and unchanged"
  info "  profile:  $(state_get profile)"
  info "  target:   $recorded_target"
  info "  features: $(count_words "$(state_get features)") enabled"
  info "  since:    $(state_get installed_at)"
  printf '\n%sRestart Firefox and open about:policies to confirm it took effect.%s\n' \
    "$C_DIM" "$C_RESET"
  return 0
}

cmd_install() {
  profile="$1"; features="$2"
  target="${TARGET:-$(default_target)}"
  dir=$(dirname "$target")

  [ -n "$features" ] || die "nothing selected. Nothing would change."

  body=$(build_json "$features")

  if [ "$DRY_RUN" = "1" ]; then
    warn_alternate_packaging
    printf '%sDry run. Nothing was written.%s\n\n' "$C_BOLD" "$C_RESET"
    info "would write:   $target"
    if [ -f "$target" ]; then
      info "would back up: $target -> $target.foxprivacy-backup-<timestamp>"
    else
      info "would back up: nothing, no file there yet"
    fi
    info "profile:       $profile"
    info "features:      $(count_words "$features") enabled"
    printf '\n%s\n' "$body"
    return 0
  fi

  warn_alternate_packaging
  preflight_target

  prior_target=$(state_get_or_empty target)
  if [ -n "$prior_target" ] && [ "$prior_target" != "$target" ] && [ -f "$prior_target" ] &&
     [ "$FORCE" != "1" ]; then
    die "FoxPrivacy is already installed at $prior_target.
  Installing to $target as well would lose the record of the first one, and
  uninstall could never clean it up. Uninstall that one first:
    $0 --uninstall
  Or re-run with --force to abandon the record of it."
  fi

  # mkdir applies the caller's umask to every level it creates. A restrictive
  # umask would leave the directory unreadable by the user Firefox runs as, and
  # Firefox would ignore the policy file without saying anything. The subshell
  # keeps the umask change from leaking into the rest of the run.
  if [ -d "$dir" ]; then
    # A directory somebody else created is left exactly as it is, but if Firefox
    # cannot traverse it our file is ignored with no error anywhere, so say so.
    if command -v find >/dev/null 2>&1 &&
       [ -z "$(find "$dir" -maxdepth 0 -perm -005 2>/dev/null)" ]; then
      warn "$dir is not readable by other users.
  Firefox usually runs as your login user, not as root, and will silently
  ignore the policy file if it cannot read this directory. Consider:
    sudo chmod 755 \"$dir\""
    fi
  else
    mkdir_error=$( (umask 022 && mkdir -p "$dir") 2>&1 ) || cannot_create=1
    if [ "${cannot_create:-0}" != "1" ]; then
      CREATED_DIR=1
      match_parent_owner "$dir"
    fi
    if [ "${cannot_create:-0}" = "1" ]; then
      # Telling somebody to use sudo when they already did is worse than saying
      # nothing. Root and non-root are genuinely different problems here.
      if [ "$(id -u)" = "0" ]; then
        die "cannot create $dir, and this is already running as root.
  $mkdir_error
  On macOS this is App Management protection. Since Ventura, changing another
  application's bundle is refused even for root, and the refusal depends on
  which program is asking rather than on which user you are. Options:
    - System Settings, Privacy and Security, App Management: enable the terminal
      you are using, then run this again
    - or run it over ssh to this machine, where the restriction does not apply
    - or choose a different location with --target
  Please report what you see: https://github.com/andreas-glaser/FoxPrivacy/issues"
      fi
      die "cannot create $dir
  $mkdir_error
  This needs root. Re-run with sudo:
    sudo sh $0 $ORIGINAL_ARGS"
    fi
  fi
  if [ ! -w "$dir" ]; then
    if [ "$(id -u)" = "0" ]; then
      die "cannot write to $dir, and this is already running as root.
  On macOS this is normally App Management protection. See
  https://github.com/andreas-glaser/FoxPrivacy/issues"
    fi
    die "cannot write to $dir
  This needs root. Re-run with sudo:
    sudo sh $0 $ORIGINAL_ARGS"
  fi

  # Back up anything we did not write ourselves. A file we installed is
  # replaced, and the original backup reference carries forward so uninstall
  # still restores what the user actually had.
  backup=$(state_get_or_empty backup)
  ours_sha=$(state_get_or_empty sha256)
  if [ -f "$target" ] && [ "$(sha256 "$target")" != "$ours_sha" ]; then
    backup="$target.foxprivacy-backup-$(date +%Y%m%dT%H%M%S)"
    cp -p "$target" "$backup" || die "could not back up $target"
    info "backed up existing policies.json to $backup"
  fi

  printf '%s\n' "$body" > "$target.foxprivacy-tmp"
  chmod 644 "$target.foxprivacy-tmp"
  mv "$target.foxprivacy-tmp" "$target"
  match_parent_owner "$target"

  # If the record cannot be written, the policy file must not stay behind: a
  # file we cannot prove we wrote is one uninstall will refuse to remove.
  if ! write_state "$profile" "$target" "$backup" "$(sha256 "$target")" "$features"; then
    if [ -n "$backup" ] && [ -f "$backup" ]; then
      mv "$backup" "$target"
    else
      rm -f "$target"
    fi
    die "could not record the install in $(dirname "$(state_file)"), so it was undone.
  Nothing has been changed. This usually needs root:
    sudo sh $0 $ORIGINAL_ARGS"
  fi

  # Having written the record in its own place, retire the one an older version
  # left behind rather than leaving two. Best effort: it may need root, and
  # failing to tidy up is not a reason to fail the install.
  if [ "$(legacy_state_file)" != "$(state_file)" ] && [ -f "$(legacy_state_file)" ]; then
    if rm -f "$(legacy_state_file)" 2>/dev/null; then
      rmdir "$(default_state_dir)" 2>/dev/null || true
    fi
  fi

  ok "installed the $profile profile to $target"
  info "$(count_words "$features") features enabled"
  printf '\n%sNext: quit Firefox completely, start it again, and open about:policies.%s\n' \
    "$C_BOLD" "$C_RESET"
  printf '%sThe Errors tab must be empty. That is the only proof Firefox accepted this.%s\n' \
    "$C_DIM" "$C_RESET"
}

cmd_uninstall() {
  target="${TARGET:-$(default_target)}"

  if [ ! -f "$(active_state_file)" ]; then
    if [ -f "$target" ]; then
      die "there is a policies.json at $target but FoxPrivacy has no record of
  installing it. Refusing to touch a file that is not ours. Remove it by hand
  if you want it gone."
    fi
    info "nothing to uninstall"
    return 0
  fi

  recorded_target=$(state_get target)
  backup=$(state_get backup)
  recorded_sha=$(state_get sha256)
  check_state "$recorded_target" "$recorded_sha"

  # Removing the record is part of uninstalling. Finding out it is not writable
  # after the policy file is already gone leaves the same mess as a half install.

  if [ -f "$recorded_target" ] && [ "$(sha256 "$recorded_target")" != "$recorded_sha" ] &&
     [ "$FORCE" != "1" ]; then
    die "$recorded_target has changed since FoxPrivacy installed it.
  Someone edited it, or another tool overwrote it. Refusing to remove it.
  Re-run with --force if you are sure."
  fi

  if [ "$DRY_RUN" = "1" ]; then
    printf '%sDry run. Nothing was removed.%s\n\n' "$C_BOLD" "$C_RESET"
    if [ -n "$backup" ]; then info "would restore: $backup -> $recorded_target"
    else info "would remove:  $recorded_target"; fi
    info "would remove:  $(state_file)"
    return 0
  fi

  if [ ! -w "$(dirname "$recorded_target")" ]; then
    die "cannot write to $(dirname "$recorded_target")
  This needs root. Re-run with sudo:
    sudo sh $0 $ORIGINAL_ARGS"
  fi

  if [ -n "$backup" ] && [ -f "$backup" ]; then
    mv "$backup" "$recorded_target"
    ok "restored the policies.json that was there before FoxPrivacy"
  else
    rm -f "$recorded_target"
    ok "removed $recorded_target"
    [ -n "$backup" ] && warn "the recorded backup $backup is gone, so nothing was restored"
  fi

  _created_dir=$(state_get_or_empty created_dir)
  rm -f "$(active_state_file)"

  # A directory we created, now empty, is one we should take away. Leaving it
  # behind is how a single root install makes every later one need root too.
  if [ "$_created_dir" = "1" ]; then
    rmdir "$(dirname "$recorded_target")" 2>/dev/null || true
  fi

  # Tidy away the system directory older versions used, if it is now empty.
  rmdir "$(default_state_dir)" 2>/dev/null || true
  printf '\n%sRestart Firefox. about:policies should now be empty.%s\n' "$C_DIM" "$C_RESET"
}

# ------------------------------------------------------------ interactive ----

interactive_render() {
  printf '\n%sFoxPrivacy %s%s  %s%s%s\n\n' \
    "$C_BOLD" "$FOXPRIVACY_VERSION" "$C_RESET" "$C_DIM" "$(default_target)" "$C_RESET"
  records | awk -F'|' -v sel=" $1 " -v r="$C_RESET" -v d="$C_DIM" \
      -v g="$C_GREEN" -v y="$C_YELLOW" -v bl="$C_BLUE" '
    {
      i++
      if (index(sel, " " $1 " ") > 0) { mark = "x"; colour = g } else { mark = " "; colour = d }
      printf " %s%2d%s %s[%s]%s %-26s %s\n", bl, i, r, colour, mark, r, $1, $2
      if ($4 != "") printf "        %scost: %s%s\n", y, $4, r
    }'
  printf '\n %s%s enabled%s\n' "$C_BOLD" "$(count_words "$1")" "$C_RESET"
  printf ' %snumber%s toggle   %ss%s standard   %st%s strict   %sa%s all   %sn%s none\n' \
    "$C_BLUE" "$C_RESET" "$C_BLUE" "$C_RESET" "$C_BLUE" "$C_RESET" "$C_BLUE" "$C_RESET" \
    "$C_BLUE" "$C_RESET"
  printf ' %sd%s details   %sp%s preview json   %si%s install   %sq%s quit\n\n' \
    "$C_BLUE" "$C_RESET" "$C_BLUE" "$C_RESET" "$C_BLUE" "$C_RESET" "$C_BLUE" "$C_RESET"
}

interactive_details() {
  printf '\n'
  records | awk -F'|' -v sel=" $1 " -v b="$C_BOLD" -v r="$C_RESET" '
    index(sel, " " $1 " ") > 0 { printf " %s%s%s\n   %s\n", b, $1, r, $3 }'
  printf '\n'
}

id_at_index() { all_ids | sed -n "${1}p"; }

# An install needs two directories: the one Firefox reads, and the one holding
# the record of what we did. They can have different permissions, and finding
# that out after writing the policy file leaves a half-installed machine.
preflight_target() {
  [ "$DRY_RUN" = "1" ] && return 0
  preflight_dir "$(dirname "${TARGET:-$(default_target)}")"
}

preflight_dir() {
  _dir="$1"
  [ -d "$_dir" ] && [ -w "$_dir" ] && return 0
  if [ -d "$_dir" ]; then
    _why="$_dir is not writable"
  else
    _why="cannot create $_dir"
  fi
  if [ ! -d "$_dir" ] && (umask 022 && mkdir -p "$_dir") 2>/dev/null; then
    # Created only to find out whether we could. Leave no trace, least of all
    # inside somebody's application bundle.
    rmdir "$_dir" 2>/dev/null || true
    return 0
  fi
  if [ "$(id -u)" = "0" ]; then
    die "$_why, and this is already running as root.
  On macOS this is App Management protection: since Ventura, changing another
  application's bundle is refused even for root, and the refusal depends on
  which program is asking rather than which user you are. Either:
    - System Settings, Privacy and Security, App Management: enable the terminal
      you are using, then run this again
    - or run it over ssh to this machine, where the restriction does not apply"
  fi
  die "$_why
  This needs root. Re-run with sudo:
    sudo sh $0 $ORIGINAL_ARGS"
}

cmd_interactive() {
  # Fail now rather than after the menu has been filled in.
  preflight_target
  standard_sel=$(sel_normalise "$(preset_ids standard | tr '\n' ' ')")
  strict_sel=$(sel_normalise "$(preset_ids strict | tr '\n' ' ')")
  sel="$standard_sel"
  total=$(all_ids | wc -l | tr -d ' ')

  while :; do
    interactive_render "$sel"
    printf '%s> %s' "$C_BOLD" "$C_RESET"
    if ! read -r choice; then printf '\n'; return 0; fi

    case "$choice" in
      q|Q|'') return 0 ;;
      s|S) sel="$standard_sel" ;;
      t|T) sel="$strict_sel" ;;
      a|A) sel=$(sel_normalise "$(all_ids | tr '\n' ' ')") ;;
      n|N) sel="" ;;
      d|D) interactive_details "$sel" ;;
      p|P)
        if [ -z "$sel" ]; then warn "nothing selected, there is nothing to preview"; continue; fi
        printf '\n'; build_json "$sel"; printf '\n'
        ;;
      i|I)
        if [ -z "$sel" ]; then warn "nothing selected"; continue; fi
        profile="custom"
        [ "$sel" = "$standard_sel" ] && profile="standard"
        [ "$sel" = "$strict_sel" ] && profile="strict"
        printf '\n'
        cmd_install "$profile" "$sel"
        return 0
        ;;
      *)
        if printf '%s' "$choice" | grep -Eq '^[0-9]+$' &&
           [ "$choice" -ge 1 ] && [ "$choice" -le "$total" ]; then
          sel=$(sel_normalise "$(sel_toggle "$sel" "$(id_at_index "$choice")")")
        else
          warn "not a choice: $choice"
        fi
        ;;
    esac
  done
}

# ------------------------------------------------------------------- cli ----

usage() {
  cat <<HELP
FoxPrivacy $FOXPRIVACY_VERSION - Firefox privacy configuration

  Run with no arguments for an interactive menu.

  $0 [options]

OPTIONS
  -i, --interactive      Pick features from a menu
  -p, --profile NAME     Install a preset: standard (default) or strict
      --enable IDS       Comma separated feature ids to add to the profile
      --disable IDS      Comma separated feature ids to remove from the profile
  -l, --list             Show every feature and what it costs
      --verify           Report whether the configuration is still installed
  -u, --uninstall        Restore what was there before FoxPrivacy
  -n, --dry-run          Print what would change and exit
      --target PATH      Write somewhere other than the platform default
      --force            Proceed even if the installed file was modified
  -v, --version          Print the version
  -h, --help             This text

EXAMPLES
  $0                                   interactive menu
  $0 --profile standard                install the safe defaults
  $0 --profile strict --disable captive-portal
  $0 --profile standard --enable search-suggestions,strict-tracking
  $0 --list
  $0 --verify
  $0 --uninstall

VERIFYING
  Restart Firefox and open about:policies. The Errors tab must be empty and
  the Active tab lists what is in effect. Nothing else proves Firefox accepted
  the configuration.
HELP
}

main() {
  ORIGINAL_ARGS="$*"
  action=""; profile="standard"; enable=""; disable=""

  while [ $# -gt 0 ]; do
    case "$1" in
      -i|--interactive) action="interactive" ;;
      -u|--uninstall)   action="uninstall" ;;
      --verify)         action="verify" ;;
      -l|--list)        action="list" ;;
      -n|--dry-run)     DRY_RUN=1 ;;
      --force)          FORCE=1 ;;
      -p|--profile)     [ $# -ge 2 ] || die "--profile needs a name"; profile="$2"; shift ;;
      --enable)         [ $# -ge 2 ] || die "--enable needs feature ids"; enable="$2"; shift ;;
      --disable)        [ $# -ge 2 ] || die "--disable needs feature ids"; disable="$2"; shift ;;
      --target)         [ $# -ge 2 ] || die "--target needs a path"; TARGET="$2"; shift ;;
      -v|--version)     printf '%s\n' "$FOXPRIVACY_VERSION"; exit 0 ;;
      -h|--help)        usage; exit 0 ;;
      -*)               die "unknown option: $1. Try --help." ;;
      *)                die "unexpected argument: $1. Try --help." ;;
    esac
    shift
  done

  command -v awk >/dev/null 2>&1 || die "awk is required but not available"
  MANIFEST=$(load_manifest)
  [ -n "$MANIFEST" ] || die "the feature manifest is empty"
  RECORDS=$(printf '%s\n' "$MANIFEST" | awk "$AWK_RECORDS")
  [ -n "$RECORDS" ] || die "the feature manifest declares no features"

  case "$action" in
    list)      cmd_list; return 0 ;;
    verify)    cmd_verify; return $? ;;
    uninstall) cmd_uninstall; return 0 ;;
  esac

  # No verb and no arguments: a person at a terminal gets the menu.
  if [ -z "$action" ] && [ -z "$ORIGINAL_ARGS" ]; then
    if [ -t 0 ]; then action="interactive"; else usage; return 0; fi
  fi

  if [ "$action" = "interactive" ]; then cmd_interactive; return 0; fi

  preset_names | grep -qxF "$profile" ||
    die "unknown profile: $profile. Known profiles: $(preset_names | tr '\n' ' ')"

  sel=$(preset_ids "$profile" | tr '\n' ' ')

  # shellcheck disable=SC2086
  for _id in $(printf '%s' "$enable" | tr ',' ' '); do
    feature_exists "$_id" || die "unknown feature: $_id. Run --list to see them."
    sel=$(sel_add "$sel" "$_id")
  done
  # shellcheck disable=SC2086
  for _id in $(printf '%s' "$disable" | tr ',' ' '); do
    feature_exists "$_id" || die "unknown feature: $_id. Run --list to see them."
    sel=$(sel_remove "$sel" "$_id")
  done

  [ -z "$enable$disable" ] || profile="custom"
  cmd_install "$profile" "$(sel_normalise "$sel")"
}

main "$@"
exit $?
