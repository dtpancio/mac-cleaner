#!/bin/bash
#
# mac-cleaner.sh — find and remove junk files and leftovers of uninstalled apps on macOS.
#
# Usage:
#   ./mac-cleaner.sh              interactive menu
#   ./mac-cleaner.sh --dry-run    move nothing: only show what would be done
#   ./mac-cleaner.sh --all        also show low-confidence leftovers
#
# In the lists:
#   ↑ ↓ move   ← → page   space select   a all/none
#   i ignore forever   enter confirm   q or Esc go back
#
# Safety:
#   - items are moved to the Trash, where you can restore them; the only exceptions
#     are the entries run with a command (brew, simulators, Go modules, Ollama), which
#     the script announces before you confirm;
#   - never touches com.apple.* items or system folders;
#   - always asks for confirmation before moving anything;
#   - anything that needs an administrator password is not touched: the script prints
#     the sudo commands, which you can run by hand if you want.
#
# Items you never want to see again: ~/.config/mac-cleaner/ignore.txt
# One path or pattern per line, for example:
#   ~/Library/Preferences/com.soundtoys.*
#   /Library/Application Support/Logitech.localized
#
# Use at your own risk, and start with --dry-run.
# Works with the bash 3.2 that ships with macOS.

DRY_RUN=0
SHOW_ALL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --all) SHOW_ALL=1 ;;
    -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (see --help)"; exit 1 ;;
  esac
done

if [ "$(id -u)" -eq 0 ]; then
  echo "Do not run this with sudo: it has to work on your own home folder."
  exit 1
fi
if [ ! -t 0 ] || [ ! -t 1 ]; then
  echo "Run this from a Terminal window."
  exit 1
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/mac-cleaner.XXXXXX") || { echo "Could not create the temporary folder."; exit 1; }
TAB=$(printf '\t')
SUDO_CMDS="$TMP/sudo.txt"
: > "$SUDO_CMDS"

CONF_DIR="$HOME/.config/mac-cleaner"
IGNORE_FILE="$CONF_DIR/ignore.txt"
mkdir -p "$CONF_DIR"
# Migrate the ignore list from earlier versions (which used other names).
for old in "$CONF_DIR/ignora.txt" "$HOME/.config/pulisci-mac/ignora.txt"; do
  if [ -f "$old" ] && [ ! -e "$IGNORE_FILE" ]; then cp "$old" "$IGNORE_FILE"; fi
done
touch "$IGNORE_FILE"

B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; D=$'\033[2m'; N=$'\033[0m'

IN_TUI=0
tui_on()  { IN_TUI=1; tput smcup; tput civis; }
tui_off() { tput cnorm; tput rmcup; IN_TUI=0; }
cleanup() { [ "$IN_TUI" = 1 ] && tui_off; rm -rf "$TMP"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# System folders without "com.apple" in the name, never to be proposed (lowercase).
SYSTEM_NAMES="accessibility
accounts
ammassets
appleintelligence
cloudkit
addressbook
animoji
appstore
callhistorydb
callhistorytransactions
clouddocs
contextstoreagent
crashreporter
differentialprivacy
dock
facetime
familycircle
familysettings
fileprovider
geoservices
homeenergyd
icdd
icloud
identityservicesd
knowledge
mobilesync
networkserviceproxy
passkit
quick look
siritts
syncservices
transparencyd
ubiquity
videosubscriptionsd"

# Words that do not identify a piece of software (not used to recognise apps).
STOPWORDS="www mac macos osx ios the and for inc ltd llc gmbh srl spa corp corporation company
limited software technologies technology team foundation project contributors authors
copyright rights reserved all helper helpers agent daemon launcher launchd update updater
updates service services client server plugin plugins plist savedstate localized group
shared support data cache caches login loginitem loginitems privhelper privilegedhelper
tool tools framework frameworks extension extensions widget widgets beta free pro lite
desktop host web mobile files file settings preferences prefs config storage local user
system bundle core kit lib library installer install uninstaller app apps"
# Typical first parts of bundle identifiers (com.company.app, dev.company.app...).
TLDS="com org net io dev co de it uk us me ai tv cc fr ch jp eu info biz xyz se nl at be es
ru cn kr au ca br pl fi no dk app"
# macOS awk does not accept newlines in values passed with -v: keep the lists on one line.
STOPWORDS=$(printf '%s' "$STOPWORDS" | tr '\n' ' ')
TLDS=$(printf '%s' "$TLDS" | tr '\n' ' ')
SYSTEM_NAMES_AWK=$(printf '%s' "$SYSTEM_NAMES" | tr '\n' '|')

is_system_name() { printf '%s\n' "$SYSTEM_NAMES" | grep -qxF -- "$(lower "$1")"; }

# ---------------------------------------------------------------- utilities

hsize() {
  awk -v k="${1:-0}" 'BEGIN {
    if (k >= 1048576) printf "%.1f GB", k / 1048576
    else if (k >= 1024) printf "%.0f MB", k / 1024
    else printf "%d KB", k }'
}

# same result as hsize, without starting any process (used at every key press in the lists)
hsize_fast() {
  local k=${1:-0}
  if [ "$k" -ge 1048576 ]; then
    local t=$(( (k * 10 + 524288) / 1048576 ))
    printf '%d.%d GB' $((t / 10)) $((t % 10))
  elif [ "$k" -ge 1024 ]; then printf '%d MB' $(( (k + 512) / 1024 ))
  else printf '%d KB' "$k"; fi
}

# size in KB; 0 if du cannot read it
kb_of() { du -sk "$1" 2>/dev/null | awk '{s = $1 + 0} END {print s + 0}'; }

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

short_path() {
  case "$1" in
    "$HOME") printf '~' ;;
    "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

is_ignored() {
  local pat
  while IFS= read -r pat || [ -n "$pat" ]; do
    case "$pat" in ''|'#'*) continue ;; esac
    pat="${pat/#\~/$HOME}"
    # a path saved with the i key matches literally (even with [ ] * ? in the name)
    [ "$1" = "$pat" ] && return 0
    case "$1" in $pat) return 0 ;; esac
  done < "$IGNORE_FILE"
  return 1
}

# True if the item (or anything inside it) has flags that prevent moving or deleting it:
# locked (uchg/schg), protected by SIP (restricted), data vault (datavault, like the
# QuickLook cache). The "+" means any one of these is enough.
is_protected() {
  [ -n "$(find "$1" -maxdepth 6 -flags +uchg,schg,restricted,datavault -print -quit 2>/dev/null)" ]
}

# Move to the Trash through the Finder, so that "Put Back" works.
# Accepts one or more paths: all in a single request, hence a single sound.
# If even one fails, the Finder reports an error for the whole request.
finder_trash() {
  osascript - "$@" >/dev/null 2>&1 <<'OSA'
on run argv
  set toMove to {}
  repeat with p in argv
    set end of toMove to (POSIX file (p as text) as alias)
  end repeat
  tell application "Finder" to delete toMove
end run
OSA
}

# Free name in the Trash for $1 (adds a time if the name is already taken).
# Also takes into account names already reserved by sudo commands not yet run.
trash_dest() {
  local base dest
  base=$(basename "$1")
  dest="$HOME/.Trash/$base"
  while [ -e "$dest" ] || [ -L "$dest" ] || grep -qxF -- "$dest" "$TMP/reserved.txt" 2>/dev/null; do
    dest="$HOME/.Trash/$base $(date +%H.%M.%S)-$RANDOM"
  done
  printf '%s\n' "$dest" >> "$TMP/reserved.txt"
  printf '%s' "$dest"
}

# Says which way to_trash would go for $1, without moving anything:
#   finder = can go to the Trash through the Finder; other = must be handled on its own.
trash_route() {
  local p="$1"
  if [ ! -e "$p" ] && [ ! -L "$p" ]; then echo other; return; fi
  [ "$DRY_RUN" = 1 ] && { echo other; return; }
  [ -L "$p" ] && { echo other; return; }
  case "$p" in /private/var/folders/*|/var/folders/*) echo other; return ;; esac
  [ -w "$(dirname "$p")" ] || { echo other; return; }
  is_protected "$p" && { echo other; return; }
  echo finder
}

# Move to the Trash all the paths listed in file $1 (one per line) with the fewest
# Finder requests (groups of 200). If a group fails, retry item by item.
# Writes in $2 the outcome of each item: path<TAB>0 or 1.
finder_trash_batch() {
  local list="$1" out="$2" p rc
  local -a chunk
  : > "$out"
  flush_chunk() {
    [ "${#chunk[@]}" -gt 0 ] || return
    if finder_trash "${chunk[@]}"; then
      for p in "${chunk[@]}"; do printf '%s\t0\n' "$p" >> "$out"; done
    else
      for p in "${chunk[@]}"; do
        if [ ! -e "$p" ] && [ ! -L "$p" ]; then
          printf '%s\t0\n' "$p" >> "$out"   # moved before the Finder stopped
        else
          to_trash "$p" </dev/null; rc=$?
          printf '%s\t%s\n' "$p" "$rc" >> "$out"
        fi
      done
    fi
    chunk=()
  }
  while IFS= read -r p; do
    chunk[${#chunk[@]}]="$p"
    [ "${#chunk[@]}" -ge 200 ] && flush_chunk
  done < "$list"
  flush_chunk
}

# Move one item to the Trash. Outcome:
#   0 moved, 1 failed, 2 deferred to the sudo commands to run by hand.
to_trash() {
  local p="$1" dest
  if [ ! -e "$p" ] && [ ! -L "$p" ]; then
    echo "  ${Y}not found (already removed?): $(short_path "$p")${N}"
    return 1
  fi
  if is_protected "$p"; then
    echo "  ${Y}skipped (protected by macOS): $(short_path "$p")${N}"
    return 1
  fi
  if [ ! -w "$(dirname "$p")" ]; then
    if [ "$DRY_RUN" = 1 ]; then
      echo "  ${D}[dry run] would need the password: $(short_path "$p")${N}"
      return 2
    fi
    # mv -n does not overwrite; chown -h changes the owner of the link, not of its target
    dest=$(trash_dest "$p")
    printf 'sudo mv -n -- %q %q && sudo chown -Rh -- %q %q\n' "$p" "$dest" "$(id -un)" "$dest" >> "$SUDO_CMDS"
    return 2
  fi
  if [ "$DRY_RUN" = 1 ]; then
    echo "  ${D}[dry run] to the Trash: $(short_path "$p")${N}"
    return 0
  fi
  # outside /private/var/folders go through the Finder (so that "Put Back" works),
  # except for symlinks: the Finder would move the file they point to
  case "$p" in
    /private/var/folders/*|/var/folders/*) ;;
    *) if [ ! -L "$p" ]; then
         finder_trash "$p" && return 0
         # the Finder can report an error even after having moved it
         [ -e "$p" ] || [ -L "$p" ] || return 0
       fi ;;
  esac
  dest=$(trash_dest "$p")
  if ! mv -- "$p" "$dest" 2>/dev/null; then
    echo "  ${Y}not moved (in use or protected): $(short_path "$p")${N}"
    return 1
  fi
}

# Remove an item chosen in the list. Same outcome as to_trash.
# Launch items are stopped only after the file has been moved, or together with the
# sudo commands, so they are never left stopped halfway.
LAUNCH_DONE=0
remove_item() {
  local p="$1" label rc
  case "$p" in
    @*)
      local cmd
      case "$p" in
        @brew)     cmd="brew cleanup --prune=all" ;;
        @simctl)   cmd="xcrun simctl delete unavailable" ;;
        @gomod)    cmd="go clean -modcache" ;;
        @ollama:*) cmd="ollama rm ${p#@ollama:}" ;;
        *) return 1 ;;
      esac
      if [ "$DRY_RUN" = 1 ]; then
        echo "  ${D}[dry run] $cmd${N}"
        return 0
      fi
      if $cmd >/dev/null 2>&1; then echo "  done: $cmd"; return 0; fi
      echo "  ${Y}failed: $cmd${N}"
      return 1 ;;
  esac
  case "$p" in
    "$HOME/Library/LaunchAgents/"*|/Library/LaunchAgents/*|/Library/LaunchDaemons/*)
      label=$(/usr/libexec/PlistBuddy -c 'Print :Label' "$p" 2>/dev/null) ;;
  esac
  to_trash "$p"; rc=$?
  # an Android emulator also has an .ini file next to the .avd folder
  case "$p:$rc" in
    *.avd:0) [ -e "${p%.avd}.ini" ] && to_trash "${p%.avd}.ini" ;;
  esac
  [ -z "$label" ] || [ "$DRY_RUN" = 1 ] && return $rc
  case "$p:$rc" in
    *:0) LAUNCH_DONE=1
         case "$p" in
           /Library/LaunchDaemons/*) printf 'sudo launchctl bootout system/%q\n' "$label" >> "$SUDO_CMDS" ;;
           *) launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 ;;
         esac ;;
    /Library/LaunchDaemons/*:2) printf 'sudo launchctl bootout system/%q\n' "$label" >> "$SUDO_CMDS" ;;
    /Library/LaunchAgents/*:2) printf 'launchctl bootout gui/%s/%q\n' "$(id -u)" "$label" >> "$SUDO_CMDS" ;;
  esac
  return $rc
}

show_sudo() {
  [ -s "$SUDO_CMDS" ] || return
  echo
  echo "${Y}These items need the administrator password and have not been touched.${N}"
  echo "To move them to the Trash, review and run these commands by hand, all together"
  echo "(for launch items there is also the command that stops them):"
  echo
  cat "$SUDO_CMDS"
  : > "$SUDO_CMDS"
}

check_full_disk_access() {
  if [ -d "$HOME/Library/Safari" ] && ! ls "$HOME/Library/Safari" >/dev/null 2>&1; then
    echo "${Y}Warning:${N} Terminal does not have Full Disk Access, so some folders"
    echo "(Containers, Cookies, Trash) will not be read. To enable it:"
    echo "System Settings > Privacy & Security > Full Disk Access > Terminal,"
    echo "then reopen Terminal."
    echo
  fi
}

# ---------------------------------------------------------------- selectable lists
#
# Format of the lists (one line per item, tab-separated):
#   selection  KB  size  label  path  note
# selection: 0 = no, 1 = move to the Trash, 2 = ignore forever

fill_sizes() {
  awk -F "$TAB" -v OFS="$TAB" '{
    k = $2 + 0
    if (k <= 0) $3 = "-"
    else if (k >= 1048576) $3 = sprintf("%.1f GB", k / 1048576)
    else if (k >= 1024) $3 = sprintf("%.0f MB", k / 1024)
    else $3 = k " KB"
    print }' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}

checklist() {  # $1 list file, $2 title
  local file="$1" title="$2" n=0 s kb sz label path note
  local cur=0 top=0 rows cols vis i end key rest selc selkb ign mark line res v
  CL_SEL=(); CL_KB=(); CL_SZ=(); CL_LABEL=(); CL_PATH=(); CL_NOTE=()
  while IFS="$TAB" read -r s kb sz label path note; do
    CL_SEL[n]=$s; CL_KB[n]=$kb; CL_SZ[n]=$sz; CL_LABEL[n]=$label; CL_PATH[n]=$path; CL_NOTE[n]=$note
    n=$((n + 1))
  done < "$file"
  if [ "$n" = 0 ]; then echo "Nothing to show."; return 1; fi

  tui_on
  while true; do
    read -r rows cols < <(stty size </dev/tty 2>/dev/null)
    [ -n "$rows" ] || { rows=24; cols=80; }
    vis=$((rows - 7)); [ "$vis" -lt 3 ] && vis=3
    [ "$cur" -lt "$top" ] && top=$cur
    [ "$cur" -ge $((top + vis)) ] && top=$((cur - vis + 1))
    selc=0; selkb=0; ign=0
    for ((i = 0; i < n; i++)); do
      case "${CL_SEL[i]}" in
        1) selc=$((selc + 1)); selkb=$((selkb + ${CL_KB[i]:-0})) ;;
        2) ign=$((ign + 1)) ;;
      esac
    done

    printf '\033[H\033[J'
    printf '%s%s%s\n' "$B" "${title:0:$((cols - 1))}" "$N"
    printf 'Selected: %d of %d (%s)' "$selc" "$n" "$(hsize_fast "$selkb")"
    [ "$ign" -gt 0 ] && printf '   to ignore forever: %d' "$ign"
    printf '\n\n'
    end=$((top + vis)); [ "$end" -gt "$n" ] && end=$n
    for ((i = top; i < end; i++)); do
      case "${CL_SEL[i]}" in 1) mark="[x]" ;; 2) mark="[i]" ;; *) mark="[ ]" ;; esac
      line=$(printf '%s %9s  %s' "$mark" "${CL_SZ[i]}" "${CL_LABEL[i]}")
      line=${line:0:$((cols - 1))}
      if [ "$i" = "$cur" ]; then printf '\033[7m%s\033[0m\n' "$line"
      elif [ "${CL_SEL[i]}" = 2 ]; then printf '%s%s%s\n' "$D" "$line" "$N"
      else printf '%s\n' "$line"; fi
    done
    for ((i = end - top; i < vis; i++)); do echo; done
    line="${CL_NOTE[cur]}"
    printf '%s%s%s\n' "$D" "${line:0:$((cols - 1))}" "$N"
    line="↑↓ move  ←→ page  space select  a all/none  i ignore forever  enter confirm  q/Esc back"
    printf '%s' "${line:0:$((cols - 1))}"

    # if the read fails (terminal closed) leave without confirming anything
    IFS= read -rsn1 key </dev/tty || { res=1; break; }
    if [ "$key" = $'\033' ]; then
      rest=""
      IFS= read -rsn2 -t 1 rest </dev/tty
      key="$key$rest"
    fi
    case "$key" in
      $'\033[A'|$'\033OA'|k) [ "$cur" -gt 0 ] && cur=$((cur - 1)) ;;
      $'\033[B'|$'\033OB'|j) [ "$cur" -lt $((n - 1)) ] && cur=$((cur + 1)) ;;
      $'\033[D'|$'\033OD') cur=$((cur - vis)); [ "$cur" -lt 0 ] && cur=0 ;;
      $'\033[C'|$'\033OC') cur=$((cur + vis)); [ "$cur" -ge "$n" ] && cur=$((n - 1)) ;;
      ' ')
        if [ "${CL_SEL[cur]}" = 1 ]; then CL_SEL[cur]=0; else CL_SEL[cur]=1; fi
        [ "$cur" -lt $((n - 1)) ] && cur=$((cur + 1)) ;;
      i|I)
        if [ "${CL_SEL[cur]}" = 2 ]; then CL_SEL[cur]=0; else CL_SEL[cur]=2; fi
        [ "$cur" -lt $((n - 1)) ] && cur=$((cur + 1)) ;;
      a|A)
        if [ "$selc" -gt 0 ]; then v=0; else v=1; fi
        for ((i = 0; i < n; i++)); do [ "${CL_SEL[i]}" != 2 ] && CL_SEL[i]=$v; done ;;
      '') res=0; break ;;
      q|Q|$'\033') res=1; break ;;
    esac
  done
  tui_off
  [ "$res" = 1 ] && return 1

  for ((i = 0; i < n; i++)); do
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${CL_SEL[i]}" "${CL_KB[i]}" "${CL_SZ[i]}" \
      "${CL_LABEL[i]}" "${CL_PATH[i]}" "${CL_NOTE[i]}"
  done > "$file"
  return 0
}

apply_selection() {
  local file="$1" s kb sz label path note cnt=0 tot=0 ign=0 ans rc
  local moved=0 movedkb=0 failed=0 deferred=0 brew=0 ran=0 rankb=0
  while IFS="$TAB" read -r s kb sz label path note; do
    case "$s" in
      1) cnt=$((cnt + 1)); tot=$((tot + kb)); case "$path" in @*) brew=1 ;; esac ;;
      2) ign=$((ign + 1)) ;;
    esac
  done < "$file"

  if [ "$ign" -gt 0 ]; then
    awk -F "$TAB" '$1 == 2 {print $5}' "$file" >> "$IGNORE_FILE"
    echo "Added $ign items to the ignore list ($(short_path "$IGNORE_FILE"))."
  fi
  if [ "$cnt" = 0 ]; then echo "No items selected."; return 1; fi

  echo
  [ "$brew" = 1 ] && echo "${Y}Note:${N} entries run with a command (brew, simulators, Go, Ollama) are deleted permanently, without going through the Trash."
  read -r -p "Move $cnt items ($(hsize "$tot")) to the Trash? [y/N] " ans
  case "$ans" in y|Y|yes|YES|Yes) ;; *) echo "Cancelled."; return 1 ;; esac
  LAUNCH_DONE=0
  : > "$TMP/batch.txt"; : > "$TMP/results.tsv"
  while IFS="$TAB" read -r s kb sz label path note; do
    [ "$s" = 1 ] || continue
    # normal items: all together to the Finder at the end (a single sound)
    case "$path" in
      @*|*.avd|"$HOME/Library/LaunchAgents/"*|/Library/LaunchAgents/*|/Library/LaunchDaemons/*) ;;
      *) if [ "$(trash_route "$path")" = finder ]; then
           printf '%s\n' "$path" >> "$TMP/batch.txt"; continue
         fi ;;
    esac
    remove_item "$path" </dev/null; rc=$?
    printf '%s\t%s\n' "$path" "$rc" >> "$TMP/results.tsv"
  done < "$file"
  if [ -s "$TMP/batch.txt" ]; then
    finder_trash_batch "$TMP/batch.txt" "$TMP/batch_res.tsv"
    cat "$TMP/batch_res.tsv" >> "$TMP/results.tsv"
  fi
  # counts: sizes are taken from the list
  while IFS="$TAB" read -r path rc; do
    kb=$(awk -F "$TAB" -v p="$path" '$5 == p {print $2; exit}' "$file")
    kb=${kb:-0}
    case "$rc:$path" in
      0:@*) ran=$((ran + 1)); rankb=$((rankb + kb)) ;;
      0:*) moved=$((moved + 1)); movedkb=$((movedkb + kb)) ;;
      2:*) deferred=$((deferred + 1)) ;;
      *) failed=$((failed + 1)) ;;
    esac
  done < "$TMP/results.tsv"

  echo
  if [ "$DRY_RUN" = 1 ]; then
    echo "${G}[dry run] Would be moved to the Trash: $moved (about $(hsize "$movedkb")).${N}"
    [ "$ran" -gt 0 ] && echo "${G}[dry run] Would be deleted with a command: $ran.${N}"
    [ "$deferred" -gt 0 ] && echo "${Y}[dry run] Would need the password: $deferred.${N}"
    [ "$failed" -gt 0 ] && echo "${Y}[dry run] Would not be moved: $failed (the reason is shown above).${N}"
    return 0
  fi
  if [ "$moved" -gt 0 ]; then
    echo "${G}Moved to the Trash: $moved (about $(hsize "$movedkb")).${N} The space is freed when you empty the Trash."
  fi
  [ "$ran" -gt 0 ] && echo "${G}Deleted permanently with a command: $ran$([ "$rankb" -gt 0 ] && printf ' (about %s)' "$(hsize "$rankb")").${N}"
  [ "$deferred" -gt 0 ] && echo "${Y}To move with the password: $deferred (commands below).${N}"
  [ "$failed" -gt 0 ] && echo "${Y}Not moved: $failed (the reason is shown above).${N}"
  [ "$moved" = 0 ] && [ "$ran" = 0 ] && [ "$deferred" = 0 ] && echo "${Y}Nothing was removed.${N}"
  return 0
}

# ---------------------------------------------------------------- installed software

tokens() {
  awk -v sw="$STOPWORDS $TLDS" '
    BEGIN { n = split(sw, a, " "); for (i = 1; i <= n; i++) S[a[i]] = 1 }
    { m = split(tolower($0), t, /[^a-z0-9]+/)
      for (i = 1; i <= m; i++)
        if (length(t[i]) >= 3 && !(t[i] in S) && t[i] !~ /^[0-9]+$/) print t[i] }' | sort -u
}

INSTALLED_READY=0
ensure_installed() {
  [ "$INSTALLED_READY" = 1 ] && return
  local b f
  echo "${B}Collecting installed apps and plugins...${N} ${D}(a few seconds)${N}"
  {
    mdfind "kMDItemContentType == 'com.apple.application-bundle'" 2>/dev/null
    find /Applications "$HOME/Applications" -type d -name '*.app' 2>/dev/null
    find /Library/PrivilegedHelperTools "/Library/Application Support" \
         "$HOME/Library/Application Support" -maxdepth 4 -type d -name '*.app' 2>/dev/null
    find /Library/Audio/Plug-Ins "$HOME/Library/Audio/Plug-Ins" \
         "/Library/Application Support/Avid/Audio/Plug-Ins" -maxdepth 4 -type d \
         \( -name '*.vst' -o -name '*.vst3' -o -name '*.component' -o -name '*.aaxplugin' \
            -o -name '*.clap' -o -name '*.driver' -o -name '*.plugin' \) 2>/dev/null
    find /Library/PreferencePanes "$HOME/Library/PreferencePanes" \
         "/Library/Internet Plug-Ins" "$HOME/Library/Internet Plug-Ins" \
         /Library/QuickLook "$HOME/Library/QuickLook" \
         "/Library/Screen Savers" "$HOME/Library/Screen Savers" \
         /Library/Extensions -mindepth 1 -maxdepth 1 -type d 2>/dev/null
  } | sort -u > "$TMP/bundles.txt"

  # One read of each bundle's Info.plist: id, names and copyright (= developer).
  while IFS= read -r b; do
    f="$b/Contents/Info.plist"
    [ -f "$f" ] || f="$b/Info.plist"
    printf '@@B %s\n' "$b"
    [ -f "$f" ] && /usr/libexec/PlistBuddy -c Print "$f" 2>/dev/null
  done < "$TMP/bundles.txt" | awk -v OFS="$TAB" '
    function flush() {
      if (path == "") return
      nm = (dn != "" ? dn : (bn != "" ? bn : base))
      print "N", base
      if (bn != "") print "N", bn
      if (dn != "") print "N", dn
      if (id != "") print "I", tolower(id), nm
      if (cp != "") print "V", cp
    }
    /^@@B / {
      flush()
      path = substr($0, 5); n = split(path, p, "/"); base = p[n]; sub(/\.[^.]*$/, "", base)
      id = ""; bn = ""; dn = ""; cp = ""
      next
    }
    /^    [A-Za-z]+ = / {
      key = $1; val = $0; sub(/^    [A-Za-z]+ = /, "", val)
      if (key == "CFBundleIdentifier") id = val
      else if (key == "CFBundleName") bn = val
      else if (key == "CFBundleDisplayName") dn = val
      else if (key == "NSHumanReadableCopyright") cp = val
    }
    END { flush() }' > "$TMP/info.tsv"

  if command -v brew >/dev/null 2>&1; then
    brew list -1 2>/dev/null | sed "s/^/N$TAB/" >> "$TMP/info.tsv"
  fi

  scan_pkg_receipts

  awk -F "$TAB" '$1 == "I" {print $2}' "$TMP/info.tsv" | sort -u > "$TMP/ids.txt"
  awk -F "$TAB" -v OFS="$TAB" '$1 == "I" {print $2, $3}' "$TMP/info.tsv" | sort -t "$TAB" -u -k1,1 > "$TMP/map.txt"
  awk -F "$TAB" '$1 == "N" {print tolower($2)}' "$TMP/info.tsv" | sort -u > "$TMP/names.txt"
  tokens < "$TMP/names.txt" > "$TMP/ntok.txt"
  tokens < "$TMP/ids.txt" > "$TMP/itok.txt"
  awk -F "$TAB" '$1 == "V" {print $2}' "$TMP/info.tsv" | tokens > "$TMP/vtok.txt"
  awk '{ g = $0; gsub(/[^a-z0-9]/, "", g); if (length(g) >= 4) print g }' "$TMP/names.txt" \
    | sort -u > "$TMP/squash.txt"

  INSTALLED_READY=1
  echo "  found $(wc -l < "$TMP/ids.txt" | tr -d ' ') apps, plugins and components"
}

# Still-installed (non-Apple) .pkg packages, from the macOS receipts database (pkgutil).
# A package is "alive" if at least one of its main files still exists, i.e. outside the
# folders where leftovers are searched. Its files in those folders go into pkgfiles.txt
# and are not proposed as leftovers; its identifier counts as installed.
scan_pkg_receipts() {
  local id info vol loc base alive n f
  : > "$TMP/pkgfiles.txt"
  command -v pkgutil >/dev/null 2>&1 || return
  pkgutil --pkgs 2>/dev/null | grep -v '^com\.apple\.' > "$TMP/pkgs.txt"
  while IFS= read -r id; do
    info=$(pkgutil --pkg-info "$id" 2>/dev/null)
    vol=$(printf '%s\n' "$info" | sed -n 's/^volume: //p')
    loc=$(printf '%s\n' "$info" | sed -n 's/^location: //p')
    base="${vol%/}/${loc#/}"; base="${base%/}"
    pkgutil --only-files --files "$id" 2>/dev/null | sed "s#^#$base/#; s#//*#/#g" > "$TMP/pkg1.txt"
    grep -E '^/Library/(Application Support|Preferences|LaunchAgents|LaunchDaemons|PrivilegedHelperTools)/' \
      "$TMP/pkg1.txt" > "$TMP/pkg_aux.txt"
    grep -vE '^/Library/(Application Support|Preferences|LaunchAgents|LaunchDaemons|PrivilegedHelperTools)/' \
      "$TMP/pkg1.txt" | head -20 > "$TMP/pkg_core.txt"
    alive=0
    if [ ! -s "$TMP/pkg_core.txt" ]; then
      alive=1
    else
      while IFS= read -r f; do [ -e "$f" ] && { alive=1; break; }; done < "$TMP/pkg_core.txt"
    fi
    [ "$alive" = 1 ] || continue
    cat "$TMP/pkg_aux.txt" >> "$TMP/pkgfiles.txt"
    printf 'I\t%s\t%s\n' "$(lower "$id")" "$id" >> "$TMP/info.tsv"
  done < "$TMP/pkgs.txt"
}

TEAMS_READY=0
ensure_teams() {
  [ "$TEAMS_READY" = 1 ] && return
  local app
  echo "  reading developer signatures..."
  grep -E '\.app$' "$TMP/bundles.txt" | grep -vE '\.app/.*\.app$' | while IFS= read -r app; do
    codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p'
  done | grep -v 'not set' | sort -u > "$TMP/teams.txt"
  TEAMS_READY=1
}

pretty_label() {
  local base k nm
  base=$(basename "$1")
  k=$(lower "$base")
  nm=$(awk -F "$TAB" -v k="$k" '$1 == k {print $2; exit}' "$TMP/map.txt")
  if [ -n "$nm" ] && [ "$(lower "$nm")" != "$k" ]; then
    printf '%s  (%s)' "$base" "$nm"
  else
    printf '%s' "$base"
  fi
}

# ---------------------------------------------------------------- 1. junk files

JUNK_NAMES=(
  ""
  "App caches (~/Library/Caches, Apple's excluded)"
  "App logs (~/Library/Logs)"
  "Xcode: DerivedData, device support, simulator caches"
  "Developer caches (npm, NuGet, Gradle, Cargo, brew, ...)"
  "Installers (.dmg / .pkg) in Downloads"
  "System caches and temp files (/private/var/folders)"
  "AI models, Xcode archives, iPhone backups, emulators"
)

# Per-user macOS caches and temp files (the "C" and "T" folders inside /private/var/folders).
# Only proposes items with no file modified in the last 2 days, i.e. probably not in use.
# Never touches databases that macOS does not rebuild without visible effects (Launchpad,
# notifications), indexes in use, and protected folders (QuickLook).
varfolders_items() {
  local d p base
  for d in "$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null)" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)"; do
    d="${d%/}"
    [ -n "$d" ] && [ -d "$d" ] || continue
    find "$d" -mindepth 1 -maxdepth 1 2>/dev/null | while IFS= read -r p; do
      base=$(basename "$p")
      case "$base" in
        mds|com.apple.dock.launchpad|com.apple.notificationcenter|com.apple.LaunchServices*|\
        com.apple.nsurlsessiond|com.apple.akd|com.apple.security*|com.apple.quicklook*|\
        com.apple.QuickLook*|TemporaryItems|"Cleanup At Startup")
          continue ;;
      esac
      [ -n "$(find "$p" -mtime -2 -print -quit 2>/dev/null)" ] && continue
      is_protected "$p" && continue
      echo "$p"
    done
  done
}

junk_items() {
  local d
  case "$1" in
    1) find "$HOME/Library/Caches" -mindepth 1 -maxdepth 1 ! -name 'com.apple.*' 2>/dev/null |
         while IFS= read -r d; do is_system_name "$(basename "$d")" || echo "$d"; done ;;
    2) find "$HOME/Library/Logs" -mindepth 1 -maxdepth 1 2>/dev/null ;;
    3) for d in "$HOME/Library/Developer/Xcode/DerivedData" \
                "$HOME/Library/Developer/Xcode/iOS DeviceSupport" \
                "$HOME/Library/Developer/CoreSimulator/Caches"; do
         [ -d "$d" ] && find "$d" -mindepth 1 -maxdepth 1 2>/dev/null
       done ;;
    4) for d in "$HOME/.npm/_cacache" "$HOME/.nuget/packages" \
                "$HOME/.local/share/NuGet/http-cache" "$HOME/.local/share/NuGet/v3-cache" \
                "$HOME/.gradle/caches" "$HOME/.m2/repository" "$HOME/.cache/pip" \
                "$HOME/Library/pnpm/store" "$HOME/.pnpm-store" "$HOME/.local/share/pnpm/store" \
                "$HOME/.yarn/berry/cache" \
                "$HOME/.cargo/registry/cache" "$HOME/.cargo/registry/src" "$HOME/.cargo/git/checkouts"; do
         [ -d "$d" ] && echo "$d"
       done ;;
    5) find "$HOME/Downloads" -maxdepth 2 \
         \( -type d \( -iname '*.pkg' -o -iname '*.mpkg' \) -prune -print \) -o \
         \( -type f \( -iname '*.dmg' -o -iname '*.pkg' -o -iname '*.mpkg' \) -print \) 2>/dev/null ;;
    6) varfolders_items ;;
    7) heavy_items ;;
  esac
}

# Category 7: things you downloaded on purpose, often very large. Never pre-selected.
# Output lines: a path, or for special entries  @type:name<TAB>KB<TAB>label<TAB>note
heavy_items() {
  local d f name dev
  # Ollama: one model per entry if the program answers, otherwise the whole folder
  if command -v ollama >/dev/null 2>&1 && ollama list >"$TMP/ollama.txt" 2>/dev/null; then
    awk -v OFS="$TAB" 'NR > 1 && NF >= 4 {
      k = $3 + 0; u = toupper($4)
      if (u == "GB") k *= 1048576; else if (u == "MB") k *= 1024; else if (u == "TB") k *= 1073741824
      print "@ollama:" $1, int(k), "Ollama: " $1, "removed with \"ollama rm\" (permanent); files shared between models stay"
    }' "$TMP/ollama.txt"
  elif [ -d "$HOME/.ollama/models" ]; then
    echo "$HOME/.ollama/models"
  fi
  # Hugging Face, LM Studio
  for d in "$HOME/.cache/huggingface/hub"; do
    [ -d "$d" ] && find "$d" -mindepth 1 -maxdepth 1 \( -name 'models--*' -o -name 'datasets--*' \) 2>/dev/null
  done
  for d in "$HOME/.lmstudio/models" "$HOME/.cache/lm-studio/models"; do
    [ -d "$d" ] && find "$d" -mindepth 2 -maxdepth 2 -type d 2>/dev/null
  done
  # Xcode archives
  d="$HOME/Library/Developer/Xcode/Archives"
  [ -d "$d" ] && find "$d" -mindepth 2 -maxdepth 2 -name '*.xcarchive' 2>/dev/null
  # Android emulators
  d="$HOME/.android/avd"
  [ -d "$d" ] && find "$d" -mindepth 1 -maxdepth 1 -name '*.avd' 2>/dev/null
  # iPhone/iPad backups
  d="$HOME/Library/Application Support/MobileSync/Backup"
  [ -d "$d" ] && find "$d" -mindepth 1 -maxdepth 1 -type d 2>/dev/null
}

# Readable label for the category 7 entries
heavy_label() {
  local p="$1" dev when
  case "$p" in
    */huggingface/hub/*)
      printf 'Hugging Face: %s' "$(basename "$p" | sed -E 's/^(models|datasets)--//; s/--/\//g')" ;;
    *lmstudio/models/*|*lm-studio/models/*)
      printf 'LM Studio: %s/%s' "$(basename "$(dirname "$p")")" "$(basename "$p")" ;;
    */.ollama/models)
      printf 'Ollama: all models (open Ollama to see them one by one)' ;;
    *.xcarchive)
      printf 'Xcode archive: %s (%s)' "$(basename "$p" .xcarchive)" "$(basename "$(dirname "$p")")" ;;
    *.avd)
      printf 'Android emulator: %s' "$(basename "$p" .avd)" ;;
    */MobileSync/Backup/*)
      dev=$(plutil -extract "Device Name" raw "$p/Info.plist" 2>/dev/null)
      when=$(stat -f '%Sm' -t '%Y-%m-%d' "$p" 2>/dev/null)
      printf 'Backup of %s, %s' "${dev:-a device}" "$when" ;;
    *) printf '%s' "$(basename "$p")" ;;
  esac
}

heavy_note() {
  case "$1" in
    *.xcarchive) printf 'holds the symbols needed to read crashes of that app version: keep it if the app is published' ;;
    */MobileSync/Backup/*) printf 'if it is the only backup of the device, it cannot be recovered' ;;
    *) printf '%s' "$(short_path "$1")" ;;
  esac
}

# Caches that can be deleted but are better kept: rebuilding them is slow or
# loses downloaded content. They start unselected. Format: pattern|reason
CACHE_KEEP="Adobe Camera Raw*|Camera Raw previews: Photoshop and Bridge regenerate them slowly the next time you open your photos
Adobe*|Adobe cache: Creative Cloud apps rebuild it, but the first launch is slower
com.spotify.client|holds the music downloaded for offline listening
JetBrains|project indexes: the IDE recalculates them on next open, sometimes for several minutes"

cache_keep_reason() {
  local base pat why
  base=$(basename "$1")
  while IFS='|' read -r pat why; do
    case "$base" in $pat) printf '%s' "$why"; return 0 ;; esac
  done <<< "$CACHE_KEEP"
  return 1
}

# True if the item contains databases (SQLite/CoreData, Realm, LevelDB):
# often they are user data, not cache.
has_database() {
  [ -n "$(find "$1" -maxdepth 4 \( -iname '*.sqlite' -o -iname '*.sqlite3' -o -iname '*.sqlite-wal' \
          -o -iname '*.db' -o -iname '*.realm' -o -iname '*.storedata' -o -name 'CURRENT' \) \
          -print -quit 2>/dev/null)" ]
}

# Pre-selection criteria:
#   1 caches: only if unused for 30 days (and not in CACHE_KEEP, no databases)
#   2 logs, 3 Xcode, 4 developer caches: yes
#   5 installers: only if older than 7 days
#   6 system, 7 heavy downloads: never
make_junk_list() {
  local i="$1" out="$TMP/junk$1.tsv" p kb pre=1 sel note why label
  case "$i" in 6|7) pre=0 ;; esac
  junk_items "$i" | while IFS= read -r p; do
    case "$p" in
      @*)  # special entry already prepared (path, KB, label, note)
        is_ignored "${p%%"$TAB"*}" && continue
        printf '0\t%s\n' "$p" | awk -F "$TAB" -v OFS="$TAB" '{print $1, $3, "-", $4, $2, $5}'
        continue ;;
      *"$TAB"*) continue ;;
    esac
    is_ignored "$p" && continue
    kb=$(kb_of "$p")
    sel=$pre
    note=$(short_path "$p")
    label=$(pretty_label "$p")
    case "$i" in
      1)
        if why=$(cache_keep_reason "$p"); then
          sel=0; note="$note — unselected: $why"
        elif has_database "$p"; then
          sel=0; note="$note — unselected: contains databases, it may be app data and not cache"
        elif [ -n "$(find "$p" -mtime -30 -print -quit 2>/dev/null)" ]; then
          sel=0; note="$note — unselected: used in the last 30 days, the app would rebuild it right away"
        fi ;;
      5)
        if [ -n "$(find "$p" -maxdepth 0 -mtime -7 2>/dev/null)" ]; then
          sel=0; note="$note — unselected: downloaded in the last 7 days"
        fi ;;
      4)
        label=$(short_path "$p") ;;
      7)
        label=$(heavy_label "$p"); note=$(heavy_note "$p") ;;
    esac
    printf '%s\t%s\t-\t%s\t%s\t%s\n' "$sel" "${kb:-0}" "$label" "$p" "$note"
  done > "$out.tmp"
  if [ "$i" = 3 ] && command -v xcrun >/dev/null 2>&1 && [ -d "$HOME/Library/Developer/CoreSimulator/Devices" ] \
     && ! is_ignored "@simctl"; then
    printf '1\t0\t-\tUnavailable iOS simulators (xcrun simctl delete unavailable)\t@simctl\tsimulators for iOS versions Xcode no longer has: deleted permanently\n' >> "$out.tmp"
  fi
  if [ "$i" = 4 ] && command -v brew >/dev/null 2>&1 && ! is_ignored "@brew"; then
    printf '1\t0\t-\tbrew cleanup: old versions and Homebrew downloads\t@brew\truns brew cleanup --prune=all\n' >> "$out.tmp"
  fi
  if [ "$i" = 4 ] && command -v go >/dev/null 2>&1 && [ -d "$HOME/go/pkg/mod" ] && ! is_ignored "@gomod"; then
    printf '1\t%s\t-\tGo: downloaded modules (go clean -modcache)\t@gomod\tdownloaded again on the next build; deleted permanently\n' "$(kb_of "$HOME/go/pkg/mod")" >> "$out.tmp"
  fi
  sort -t "$TAB" -k2,2nr "$out.tmp" > "$out"
  rm -f "$out.tmp"
  fill_sizes "$out"
}

do_junk() {
  local i c cnt kb
  echo
  ensure_installed
  echo "${B}Scanning for junk files...${N}"
  for i in 1 2 3 4 5 6 7; do make_junk_list "$i"; done
  while true; do
    echo
    for i in 1 2 3 4 5 6 7; do
      cnt=$(wc -l < "$TMP/junk$i.tsv" | tr -d ' ')
      kb=$(awk -F "$TAB" '{s += $2} END {print s + 0}' "$TMP/junk$i.tsv")
      printf "  %d) %-60s %5s items %10s\n" "$i" "${JUNK_NAMES[$i]}" "$cnt" "$(hsize "$kb")"
    done
    echo
    echo "Pre-selected: caches unused for 30 days, logs, Xcode and developer caches,"
    echo "installers older than 7 days. Categories 6 and 7 always start unselected."
    echo "Before confirming, quit the apps whose cache you are cleaning, browsers especially."
    read -r -p "Category to open (1-7, enter to go back to the menu): " c
    case "$c" in
      [1-7]) ;;
      "") return ;;
      *) continue ;;
    esac
    if [ ! -s "$TMP/junk$c.tsv" ]; then echo "Category is empty."; continue; fi
    checklist "$TMP/junk$c.tsv" "${JUNK_NAMES[$c]}" || continue
    apply_selection "$TMP/junk$c.tsv"
    show_sudo
    make_junk_list "$c"
  done
}

# ---------------------------------------------------------------- 2. app leftovers

list_entries() {  # $1 = 1 to also evaluate plain names, $2 folder
  [ -d "$2" ] || return
  find "$2" -mindepth 1 -maxdepth 1 2>/dev/null | grep -v "$TAB" | sed "s/^/$1$TAB/" >> "$TMP/entries.tsv"
}

# Compares every item with the installed software. Levels:
#   high   : identifier that matches nothing installed, neither by name nor by developer
#   medium : folder with a plain name that matches no app
#   low    : the name does not match, but the developer has other software installed
eval_entries() {
  awk -F "$TAB" -v OFS="$TAB" \
    -v ids="$TMP/ids.txt" -v ntok="$TMP/ntok.txt" -v itok="$TMP/itok.txt" \
    -v vtok="$TMP/vtok.txt" -v sq="$TMP/squash.txt" -v teams="$TMP/teams.txt" \
    -v bund="$TMP/bundles.txt" -v pkgf="$TMP/pkgfiles.txt" -v sysn="$SYSTEM_NAMES_AWK" -v sw="$STOPWORDS $TLDS" -v tlds="$TLDS" '
    function load(f, A,   l) { while ((getline l < f) > 0) if (l != "") A[l] = 1; close(f) }
    function good(t) { return length(t) >= 3 && !(t in STOP) && t !~ /^[0-9]+$/ }
    function addtok(s, A,   nt, t, j) {
      nt = split(s, t, /[^a-z0-9]+/)
      for (j = 1; j <= nt; j++) if (good(t[j])) A[t[j]] = 1
    }
    BEGIN {
      load(ids, ID); load(ntok, NT); load(itok, IT); load(vtok, IT); load(sq, SQ); load(teams, TEAM)
      while ((getline l < bund) > 0) {
        BUN[l] = 1; p = l
        while (sub(/\/[^\/]*$/, "", p) && p != "") ANC[p] = 1
      }
      close(bund)
      while ((getline l < pkgf) > 0) {
        BUN[l] = 1; p = l
        while (sub(/\/[^\/]*$/, "", p) && p != "") ANC[p] = 1
      }
      close(pkgf)
      n = split(sysn, a, "|"); for (i = 1; i <= n; i++) SYS[a[i]] = 1
      n = split(sw, a, " "); for (i = 1; i <= n; i++) STOP[a[i]] = 1
      n = split(tlds, a, " "); for (i = 1; i <= n; i++) TLD[a[i]] = 1
      for (id in ID) {
        m = split(id, c, "."); p = c[1]
        for (i = 2; i <= m; i++) { p = p "." c[i]; IDP[p] = 1 }
      }
    }
    {
      plain = $1; path = $2
      # it is (or contains) installed software
      if ((path in BUN) || (path in ANC)) next
      n = split(path, parts, "/"); base = parts[n]
      if (base ~ /^\./ || base == "ByHost") next

      # Group Containers: prefix with the developer code (team ID)
      team = ""
      if (path ~ /\/Group Containers\/[^\/]*$/ && \
          base ~ /^[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]\./) {
        team = substr(base, 1, 10); base = substr(base, 12)
      }
      k = tolower(base)
      while (sub(/\.(plist|savedstate|binarycookies|localized|app|lockfile|db|sqlite|sqlite3)$/, "", k)) {}
      sub(/^(group|systemgroup)\./, "", k)
      # CrashReporter: "AppName_<UUID>.plist" -> AppName
      if (path ~ /\/CrashReporter\/[^\/]*$/) { sub(/_[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+-[0-9a-f]+$/, "", k); plain = 1 }
      if (k == "") next
      if (k ~ /^com\.apple\./ || k ~ /(^|\.)apple(\.|$)/ || (k in SYS)) next
      if (team != "" && (team in TEAM)) next

      # identifier equal to, prefix of, or extension of an installed one
      if ((k in ID) || (k in IDP)) next
      m = split(k, c, ".")
      p = c[1]
      for (i = 2; i <= m; i++) { p = p "." c[i]; if (p in ID) next }

      # compact name equal to, or contained in, that of installed software
      g = k; gsub(/[^a-z0-9]/, "", g)
      if (g in SQ) next
      if (length(g) >= 6) for (s in SQ) if (length(s) >= 6 && (index(g, s) || index(s, g))) next

      # words of the product and of the developer
      split("", PT); split("", VT)
      if (m >= 2 && (c[1] in TLD)) {
        if (good(c[2])) VT[c[2]] = 1
        for (i = 3; i <= m; i++) addtok(c[i], PT)
      } else addtok(k, PT)
      hasP = 0
      for (t in PT) { hasP = 1; if (t in NT) next }
      hasV = 0
      for (t in VT) { hasV = 1; if (!hasP && (t in NT)) next }
      if (!hasP && !hasV) next

      weak = 0
      for (t in PT) if (t in IT) weak = 1
      for (t in VT) if ((t in NT) || (t in IT)) weak = 1
      if (plain == 0 && m < 2) next
      if (weak) { print 3, "low", path, "no app with this name, but the same developer has other software installed"; next }
      if (m >= 2) print 1, "high", path, "no installed software linked to this name or developer"
      else print 2, "medium", path, "no installed app with this name"
    }' "$TMP/entries.tsv" > "$TMP/cand.tsv"
}

# True only if $1 surely does not exist: the nearest existing folder must be
# readable. If it is not (e.g. root-owned folders), there is no way to know.
surely_missing() {
  local d="$1"
  [ -e "$d" ] && return 1
  # on a disconnected external disk there is no way to know
  case "$d" in /Volumes/*) return 1 ;; esac
  d=$(dirname "$d")
  while [ ! -e "$d" ] && [ "$d" != "/" ]; do d=$(dirname "$d"); done
  [ -d "$d" ] && [ -x "$d" ] && [ -r "$d" ]
}

# launch items whose executable no longer exists
scan_launch() {
  local dir="$1" f prog
  [ -d "$dir" ] || return
  for f in "$dir"/*.plist; do
    [ -e "$f" ] || continue
    case "$(basename "$f")" in com.apple.*) continue ;; esac
    prog=$(/usr/libexec/PlistBuddy -c 'Print :Program' "$f" 2>/dev/null)
    [ -z "$prog" ] && prog=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$f" 2>/dev/null)
    case "$prog" in
      /*) surely_missing "$prog" && printf '1\thigh\t%s\tlaunch item, the program no longer exists: %s\n' "$f" "$prog" >> "$TMP/cand.tsv" ;;
    esac
  done
}

do_leftovers() {
  local L="$HOME/Library" d rank conf path note hidden=0 report kb
  echo
  ensure_installed
  ensure_teams
  echo "${B}Looking for leftovers...${N}"
  : > "$TMP/entries.tsv"
  for d in "$L/Application Support" "/Library/Application Support"; do
    list_entries 1 "$d"
  done
  list_entries 1 "$L/Application Support/CrashReporter"
  for d in "$L/Preferences" "$L/Containers" "$L/Group Containers" "$L/Application Scripts" \
           "$L/Saved Application State" "$L/HTTPStorages" "$L/WebKit" "$L/Cookies" \
           /Library/Preferences /Library/PrivilegedHelperTools; do
    list_entries 0 "$d"
  done
  eval_entries
  scan_launch "$L/LaunchAgents"
  scan_launch /Library/LaunchAgents
  scan_launch /Library/LaunchDaemons

  : > "$TMP/cand2.tsv"
  while IFS="$TAB" read -r rank conf path note; do
    is_ignored "$path" && continue
    if [ "$conf" = low ] && [ "$SHOW_ALL" = 0 ]; then hidden=$((hidden + 1)); continue; fi
    case "$path" in *"$TAB"*) continue ;; esac
    kb=$(kb_of "$path")
    # in HTTPStorages the databases only hold network cookies, not user data
    if [ -d "$path" ] && [ "${path#$L/HTTPStorages/}" = "$path" ] && has_database "$path"; then
      note="WARNING: contains databases that may hold your own data (notes, projects...). $note"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$rank" "${kb:-0}" "$conf" "$path" "$note" >> "$TMP/cand2.tsv"
  done < "$TMP/cand.tsv"

  if [ ! -s "$TMP/cand2.tsv" ]; then
    echo "${G}No leftovers found.${N}"
    [ "$hidden" -gt 0 ] && echo "($hidden low-confidence items hidden: run again with --all to see them)"
    return
  fi

  sort -t "$TAB" -k1,1n -k2,2nr "$TMP/cand2.tsv" | awk -F "$TAB" -v OFS="$TAB" -v home="$HOME" '{
    sp = $4; if (index(sp, home) == 1) sp = "~" substr(sp, length(home) + 1)
    print 0, $2, "-", sprintf("[%-6s] %s", $3, sp), $4, $5 }' > "$TMP/left.tsv"
  fill_sizes "$TMP/left.tsv"

  mkdir -p "$CONF_DIR/reports"
  report="$CONF_DIR/reports/leftovers-$(date +%Y-%m-%d).txt"
  {
    echo "Leftovers of uninstalled apps — $(date '+%Y-%m-%d %H:%M')"
    echo "high = no link to installed software | medium = name not recognised | low = same developer installed"
    echo
    awk -F "$TAB" '{ printf "%9s  %s\n           %s\n", $3, $4, $6 }' "$TMP/left.tsv"
  } > "$report"

  echo "  found $(wc -l < "$TMP/left.tsv" | tr -d ' ') possible leftovers, report in $(short_path "$report")"
  [ "$hidden" -gt 0 ] && echo "  ${D}$hidden low-confidence items hidden (run again with --all to see them)${N}"
  echo "  Nothing is selected in the list: you choose what to move."
  echo "  Press 'i' to mark false positives: they will not be proposed again."
  read -r -p "  Press enter to open the list... " _

  checklist "$TMP/left.tsv" "Leftovers: [high] no link to installed software, [medium] to be checked" || return
  apply_selection "$TMP/left.tsv" || return
  [ "$LAUNCH_DONE" = 1 ] && echo "The launch items you removed have been stopped and will not start again at the next login."
}

# ---------------------------------------------------------------- 3. space report

# Tree of the heaviest folders in $1, up to 3 levels: for each level the largest,
# descending only into those above 500 MB.
space_tree() {
  local root="$1"
  du -xk -d 3 "$root" 2>/dev/null | awk -F "$TAB" -v root="$root" -v home="$HOME" '
    function hs(k) {
      if (k >= 1048576) return sprintf("%.1f GB", k / 1048576)
      if (k >= 1024) return sprintf("%.0f MB", k / 1024)
      return k " KB"
    }
    function sp(p) { return p == home ? "~" : (index(p, home "/") == 1 ? "~" substr(p, length(home) + 1) : p) }
    function show(p, depth, limit,   n, i, j, t, c, kids) {
      n = 0
      for (c in KIDS) if (PARENT[c] == p) { n++; kids[n] = c }
      # sort by size (simple selection sort: there are few)
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++)
        if (SIZE[kids[j]] > SIZE[kids[i]]) { t = kids[i]; kids[i] = kids[j]; kids[j] = t }
      for (i = 1; i <= n && i <= limit; i++) {
        c = kids[i]
        if (SIZE[c] < 102400) break   # below 100 MB it is not worth showing
        printf "  %s%10s  %s\n", substr("        ", 1, depth * 4), hs(SIZE[c]), sp(c)
        if (depth < 2 && SIZE[c] >= 512000) show(c, depth + 1, 3)
      }
    }
    {
      SIZE[$2] = $1
      if ($2 != root) { p = $2; sub(/\/[^\/]*$/, "", p); PARENT[$2] = p; KIDS[$2] = 1 }
    }
    END {
      printf "  %10s  %s (total)\n", hs(SIZE[root]), sp(root)
      show(root, 0, 10)
    }'
}

do_report() {
  local d s n
  echo
  echo "${B}Trash:${N} $(hsize "$(kb_of "$HOME/.Trash")")"

  echo
  echo "${B}Heaviest folders${N} ${D}(may take a few minutes)${N}"
  space_tree "$HOME"
  [ -d /Applications ] && { echo; space_tree /Applications | head -12; }

  echo
  echo "${B}Local Time Machine snapshots:${N}"
  n=$(tmutil listlocalsnapshots / 2>/dev/null | grep -c 'com.apple')
  if [ "${n:-0}" -gt 0 ]; then
    tmutil listlocalsnapshots / 2>/dev/null | sed -n 's/.*\.\([0-9-]*\)\.local$/  \1/p' | head -10
    echo "  ${D}$n snapshots. macOS deletes them by itself when it needs space; to remove them now:"
    echo "  sudo tmutil deletelocalsnapshots /${N}"
  else
    echo "  none"
  fi

  echo
  echo "${B}Messages and Mail attachments${N} ${D}(your data: manage from System Settings > General > Storage)${N}"
  for d in "$HOME/Library/Messages/Attachments" \
           "$HOME/Library/Containers/com.apple.mail/Data/Library/Mail Downloads"; do
    [ -d "$d" ] && printf "  %10s  %s\n" "$(hsize "$(kb_of "$d")")" "$(short_path "$d")"
  done

  echo
  echo "${B}Downloads older than 90 days:${N}"
  find "$HOME/Downloads" -mindepth 1 -maxdepth 1 -mtime +90 2>/dev/null | while IFS= read -r d; do
    printf '%s\t%s\n' "$(kb_of "$d")" "$d"
  done | sort -rn > "$TMP/old_dl.tsv"
  s=$(awk -F "$TAB" '{t += $1} END {print t + 0}' "$TMP/old_dl.tsv")
  echo "  $(wc -l < "$TMP/old_dl.tsv" | tr -d ' ') items, $(hsize "$s") in total. The largest:"
  head -10 "$TMP/old_dl.tsv" | while IFS="$TAB" read -r s d; do
    printf "  %10s  %s\n" "$(hsize "$s")" "$(short_path "$d")"
  done

  echo
  echo "${B}Files over 1 GB in your home folder:${N}"
  find "$HOME" -xdev -path "$HOME/.Trash" -prune -o -type f -size +1G -print 2>/dev/null | while IFS= read -r d; do
    printf '%s\t%s\n' "$(kb_of "$d")" "$d"
  done | sort -rn | head -20 | while IFS="$TAB" read -r s d; do
    printf "  %10s  %s\n" "$(hsize "$s")" "$(short_path "$d")"
  done
  echo
  echo "This section moves nothing: you decide what to delete."
}

# ---------------------------------------------------------------- menu

echo
echo "${B}Mac cleaner${N}"
[ "$DRY_RUN" = 1 ] && echo "${Y}Dry-run mode: no file will be moved.${N}"
echo
check_full_disk_access

while true; do
  echo
  echo "1) Junk files (caches, logs, installers...)"
  echo "2) Leftovers of uninstalled apps"
  echo "3) Where the space is (report only)"
  echo "q) Quit"
  read -r -p "> " choice
  case "$choice" in
    1) do_junk ;;
    2) do_leftovers ;;
    3) do_report ;;
    q|Q|"") break ;;
    *) echo "Invalid choice" ;;
  esac
  show_sudo
done
