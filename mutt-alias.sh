#!/usr/bin/env bash

# Exit on error or use of undeclared variable or pipe error.
set -o errtrace -o errexit -o nounset -o pipefail
[[ "${TRACE:-0}" == "1" ]] && set -o xtrace

# Try to inherit ERR in functions; do not abort if unsupported.
shopt -s inherit_errexit 2>/dev/null || true

IFS=$'\n\t'
PS4='+\t '

# Error trap with context preview.
error_handler() {
  local line="$1" callstack="$2" cmd="$3" status="$4"
  echo >&2 "Error: In ${BASH_SOURCE[0]}, Lines ${line} and ${callstack}, Command ${cmd} exited with Status ${status}"
  local start=$(( line - 3 ))
  if (( start < 1 )); then start=1; fi
  pr -tn "${BASH_SOURCE[0]}" | tail -n +"${start}" | head -n 7 | sed '4s/^[[:space:]]*/>>> /' >&2
  exit "$status"
}
trap 'error_handler $LINENO "$BASH_LINENO" "$BASH_COMMAND" $?' ERR

# Pattern of one e-mail address.
email_regexp='[[:alnum:]._%+-]+@([[:alnum:]-]+\.)+[[:alpha:]]{2,}'

###############################################################################
# Compatibility helpers and dependency checks.
###############################################################################

# Bash version and feature detection.
BASH_MAJOR=${BASH_VERSINFO[0]:-3}
if (( BASH_MAJOR < 4 )); then
  echo "Warning: Bash >= 4 is needed for best performance (associative arrays, case mods). Falling back to slower methods." >&2
fi

# Lowercasing helper compatible with older bash.
if ((BASH_MAJOR >= 4)); then
  to_lower() { printf '%s' "${1,,}" ; }
else
  to_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' ; }
fi

###############################################################################
# Address parsing and sanitation utilities.
###############################################################################

# Address parsing and sanitation utilities.
# Split an RFC 5322 address list into one address-spec per line, ignoring commas
# inside double quotes, angle brackets, or comments (parentheses).
split_addrlist() {
  local s="$1"
  # Keep integer state. Use assignments with $(( ... )) so status is always 0.
  # This avoids tripping `set -e`/ERR trap on normal falsey results.
  local -i in_quote=0 in_angle=0 paren_depth=0 esc=0
  local ch acc=''

  # Read byte-wise to track state deterministically.
  while IFS= read -r -n1 ch; do
    # If last char was an escape inside quotes, take this char verbatim.
    if (( esc )); then
      acc+="$ch"; esc=0; continue
    fi
    case "$ch" in
      \\)
        if (( in_quote )); then esc=1; fi
        acc+="$ch"
        ;;
      '"')
        # Toggle quote state without using (( ... )) as a command.
        in_quote=$(( in_quote ^ 1 ))
        acc+="$ch"
        ;;
      '<')
        # Increment angle depth safely.
        in_angle=$(( in_angle + 1 ))
        acc+="$ch"
        ;;
      '>')
        # Decrement angle depth safely.
        if (( in_angle > 0 )); then in_angle=$(( in_angle - 1 )); fi
        acc+="$ch"
        ;;
      '(')
        # Increment paren depth safely.
        paren_depth=$(( paren_depth + 1 ))
        acc+="$ch"
        ;;
      ')')
        # Decrement paren depth safely.
        if (( paren_depth > 0 )); then paren_depth=$(( paren_depth - 1 )); fi
        acc+="$ch"
        ;;
      ',')
        # Only split on commas at top-level (not in quotes/angles/paren comments).
        if (( in_quote==0 && in_angle==0 && paren_depth==0 )); then
          printf '%s\n' "$acc"
          acc=''
        else
          acc+="$ch"
        fi
        ;;
      $'\r'|$'\n')
        # Ignore newlines in already-unfolded header text.
        ;;
      *)
        acc+="$ch"
        ;;
    esac
  done < <(printf '%s' "$s")

  if [[ -n "$acc" ]]; then
    printf '%s\n' "$acc"
  fi
}

# ASCII transliteration (folding) for human names.
# - Prefer iconv(1) with //TRANSLIT (widely available).
# - Fallback to Python 3 NFKD decomposition, then Perl, then lossy ASCII strip.
# - Always return a string; never propagate an error (avoid tripping -e).
ascii_fold() {
  local s="$1" out rc=0
  if command -v iconv >/dev/null 2>&1; then
    # iconv transliteration (glibc/libiconv): e.g., Ä->Ae, Ö->Oe, ß->ss.
    out="$(printf '%s' "$s" | iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null || true)"
    # In the C locale (e.g. under cron), iconv replaces what it cannot transliterate by "?".
    if [[ -n "$out" && ( "$out" != *'?'* || "$s" == *'?'* ) ]]; then
      printf '%s' "$out"
      return 0
    fi
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$s" <<'PY' || rc=$?
import sys, unicodedata
s = sys.argv[1]
print(unicodedata.normalize('NFKD', s).encode('ascii', 'ignore').decode('ascii'), end='')
PY
    if (( rc == 0 )); then return 0; fi
  fi
  if command -v perl >/dev/null 2>&1; then
    perl -MUnicode::Normalize -CSA -e '$_=shift; $_=NFKD($_); s/\pM+//g; print' -- "$s" && return 0 || true
  fi
  # Last-resort: drop non-ASCII.
  LC_ALL=C printf '%s' "$s" | sed 's/[^[:print:]\t ]//g'
}

###############################################################################
# RFC 2047 "encoded-words" decoder for display names.
# - Prefer Python 3 email.header (stdlib, robust).
# - Fallback to Perl Encode::MIME::Header.
# - Always succeed; never trip -e/-o pipefail.
###############################################################################
decode_mime_header() {
  local s="$1" out rc=0
  # Fast return on empty
  [[ -n "$s" ]] || { printf '%s' "$s"; return 0; }
  if command -v python3 >/dev/null 2>&1; then
    out="$(python3 - "$s" <<'PY' || rc=$?
import sys
from email.header import decode_header, make_header
s = sys.argv[1]
try:
    print(str(make_header(decode_header(s))), end='')
except Exception:
    print(s, end='')
PY
)"
    if (( rc == 0 )); then printf '%s' "$out"; return 0; fi
  fi
  if perl -e 'use Encode::MIME::Header;' >/dev/null 2>&1; then
    perl -CSA -MEncode -e 'binmode STDOUT, ":encoding(UTF-8)"; $_=shift; print decode("MIME-Header", $_)' -- "$s" 2>/dev/null || true
    return 0
  fi
  printf '%s' "$s"
}

# Cache only on Bash >= 4. No disk I/O fallback to avoid overhead on Bash 3.
if (( BASH_MAJOR >= 4 )); then
  declare -gA MOJI_CACHE=()
  # Entire-section comment:
  # - Quote associative-array subscripts to allow empty and whitespace keys.
  # - Treat empty key as a cache miss to avoid creating "" entries.
  moji_cache_get() {
    local k="${1-}"
    [[ -n "$k" ]] || return 1
    [[ -n "${MOJI_CACHE["$k"]+x}" ]] && { printf '%s' "${MOJI_CACHE["$k"]}"; return 0; }
    return 1
  }
  moji_cache_put() {
    local k="${1-}" v="${2-}"
    [[ -n "$k" ]] || return 0
    MOJI_CACHE["$k"]="$v"
  }
else
  moji_cache_get() { return 1; }
  moji_cache_put() { :; }
fi

MOJIBAKE_MODE="on"
maybe_fix_mojibake() {
  local s="$1" out rc=0
  [[ "${MOJIBAKE_MODE}" == "off" ]] && { printf '%s' "$s"; return 0; }
  [[ -z "$s" ]] && { printf '%s' "$s"; return 0; }

  # Cache hit short circuit.
  if moji_cache_get "$s" >/dev/null; then moji_cache_get "$s"; return 0; fi

  # Cheap gate to avoid work on normal text.
  if [[ ! "$s" =~ [ÃÂâ] ]]; then
    moji_cache_put "$s" "$s"
    printf '%s' "$s"
    return 0
  fi
  # Fast path: reinterpret as CP1252 or Latin-1 using iconv first.
  # Perform: UTF-8 -> legacy -> UTF-8 (round-trip to fix mojibake).
  for enc in WINDOWS-1252 ISO-8859-1; do
    out="$(printf '%s' "$s" \
      | iconv -f UTF-8 -t "$enc" 2>/dev/null \
      | iconv -f "$enc" -t UTF-8 2>/dev/null || true)"
    if [[ -n "$out" && "$out" != "$s" ]]; then
      moji_cache_put "$s" "$out"
      printf '%s' "$out"
      return 0
    fi
  done

  # Optional high-quality fallback using Python only in "full" mode.
  if [[ "${MOJIBAKE_MODE}" == "full" ]] && command -v python3 >/dev/null 2>&1; then
    out="$(python3 - "$s" <<'PY' || rc=$?
import sys, re
s = sys.argv[1]
cands = [s]
for enc in ('latin1', 'cp1252'):
    try:
        t = s.encode(enc).decode('utf-8')
        if t not in cands:
            cands.append(t)
    except Exception:
        pass
def score(u):
    pen = 0
    pen += u.count('\ufffd') * 10
    pen += len(re.findall(r'[ÂÃ]', u)) * 3
    pen += len(re.findall(r'â[€™“”•’—–‹›¢£¤¦§©«»°±²³µ¶·¸¹º¼½¾]', u)) * 2
    bonus = len(re.findall(r'[ÄÖÜäöüßáéíóúàèìòùâêîôûñçœæåø]', u))
    return pen - bonus
best = min(cands, key=score)
sys.stdout.write(best)
PY
)"
    if (( rc == 0 )) && [[ -n "$out" ]]; then
      moji_cache_put "$s" "$out"
      printf '%s' "$out"
      return 0
    fi
  fi

  moji_cache_put "$s" "$s"
  printf '%s' "$s"
}

# Trim leading/trailing whitespace and collapse internal whitespace to single spaces.
trim_collapse_ws() {
  sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g'
}

# Address parsing: extract email and display name from one address-spec.
# - Prefer angle-bracket form.
# - Otherwise, extract the first full email token anywhere without partial matches.
# - Print: email TAB display-name (name may be empty).
extract_email_and_name() {
  local spec="$1" email name
  email=$(sed -nE 's/.*<([^>]*)>.*/\1/p' <<< "$spec")
  if [[ -n "$email" ]]; then
    name=$(sed 's/<[^>]*>.*$//' <<< "$spec" | trim_collapse_ws)
    name="${name%\"}"; name="${name#\"}"
  else
    # Extract the first full email match; tolerate no-match under set -e -o pipefail.
    email=$(grep -Eo "$email_regexp" <<< "$spec" | head -n1 || true)
    name=""
  fi
  printf '%s\t%s\n' "$email" "$name"
}

# Sanitize alias from local-part:
# Keep locale alphanumerics (incl. umlauts/accents); collapse everything else to hyphens.
sanitize_alias() {
  local lp="$1" out
  out="$(to_lower "$lp")"
  out=$(sed -E 's/[^[:alnum:]]+/-/g; s/^-+//; s/-+$//; s/-{2,}/-/g' <<< "$out")
  printf '%s' "$out"
}

# Build alias from display name:
# - Reorder "Last, First Middle" => "First Middle Last" for derivation only.
# - Fold to ASCII, lowercase.
# - Use only first and last tokens for the alias: "first-last".
# - Preserve hyphens within tokens; drop other punctuation.
# - Collapse duplicate separators and trim edges.
alias_from_display_name() {
  local name="$1" norm out first last
  local -a tokens=()

  # Normalize spacing first.
  norm="$(printf '%s' "$name" | trim_collapse_ws)"

  # Reorder "Last, First Middle" to "First Middle Last" for alias derivation.
  if [[ "$norm" =~ ^([^,]+),[[:space:]]*([^,]+)$ ]]; then
    norm="${BASH_REMATCH[2]} ${BASH_REMATCH[1]}"
  fi

  # ASCII fold and lowercase to match requested behavior (e.g., "Jürgen" -> "jurgen").
  norm="$(ascii_fold "$norm")"
  norm="$(to_lower "$norm")"

  # Keep alnum and hyphens; turn everything else into spaces for tokenization.
  norm="$(sed -E 's/[^[:alnum:]-]+/ /g; s/[[:space:]]+/ /g; s/^[[:space:]]+//; s/[[:space:]]+$//' <<< "$norm")"

  # Tokenize; avoid set -e pitfalls by guarding empty input.
  if [[ -n "$norm" ]]; then
    IFS=' ' read -r -a tokens <<< "$norm" || true
  fi

  if (( ${#tokens[@]} >= 2 )); then
    first="${tokens[0]}"
    last="${tokens[${#tokens[@]}-1]}"
    out="${first}-${last}"
  elif (( ${#tokens[@]} == 1 )); then
    out="${tokens[0]}"
  else
    out=""
  fi

  # Final sanitize to ensure only [A-Za-z0-9-], collapse hyphens, trim.
  out="$(sed -E 's/[^[:alnum:]-]+/-/g; s/-+/-/g; s/^-+//; s/-+$//' <<< "$out")"
  printf '%s' "$out"
}

# Normalize display name for storage:
# - If KEEP_COMMA!=1 and name is "Last, First Middle", reorder to "First Middle Last".
# - Collapse whitespace; escape double quotes for safe storage.
normalize_display_name() {
  local name="$1" out
  out="$name"

  if [[ "${KEEP_COMMA:-0}" != "1" ]]; then
    if [[ "$out" =~ ^([^,]+),[[:space:]]*([^,]+)$ ]]; then
      out="${BASH_REMATCH[2]} ${BASH_REMATCH[1]}"
    fi
  fi

  out="$(printf '%s' "$out" | trim_collapse_ws)"
  out="${out//\"/\\\"}"
  printf '%s' "$out"
}

# Print the unfolded value of the first header NAME of mail file FILE.
# Uses POSIX awk only (no \s or \S, which mawk lacks).
header_value() {
  awk -v name="$1" '
    BEGIN { key = tolower(name) ":"; found = 0 }
    /^\r?$/ { exit }
    found && /^[ \t]/ { sub(/\r$/, ""); printf "%s", $0; next }
    found { exit }
    tolower(substr($0, 1, length(key))) == key {
      found = 1
      v = substr($0, length(key) + 1)
      sub(/^ /, "", v); sub(/\r$/, "", v)
      printf "%s", v
    }
  ' "$2"
}

# Define usage.
usage() {
  local status="${1:-1}" fd=2
  [ "$status" -ne 0 ] || fd=1
  cat >&"$fd" <<EOF
Usage: $0 [-a alias file] [-d days] [-p] [-f] [-F] [-b] [-n] [-C] DIRECTORIES
Built mutt aliases from maildir emails in DIRECTORIES.
OPTIONS:
  -a          alias file (default: value of \$alias_file in ~/.muttrc)
  -d          maximal number of days since last sent mail to (default: 0 = unlimited)
  -p          purge aliases previously added by $0
  -f          filter out added email addresses that are probably impersonal
  -F          filter out all email addresses that are probably impersonal
  -b          backup the current alias file (if it exists) to *.prev
  -n          create a new alias file instead of modifying the current one
  -C          keep commas in display names literally (default: reorder "Last, First ..." -> "First ... Last")
  -h          display this help and exit
EOF
  exit "$status"
}

# Parse options.
max_age=0
purge='false'
filter='false'
Filter='false'
backup='false'
new='false'
KEEP_COMMA=0

while getopts 'a:d:pfFbnhC' opt; do
  case "${opt}" in
    a) alias_file="$OPTARG" ;;
    d) max_age="$OPTARG" ;;
    p) purge='true' ;;
    f) filter='true' ;;
    F) Filter='true' ;;
    b) backup='true' ;;
    n) new='true' ;;
    C) KEEP_COMMA=1 ;;
    h) usage 0 ;;
    *) usage ;;
  esac
done
shift $((OPTIND-1))

[ $# -eq 0 ] && usage

case "$max_age" in
  ''|*[!0-9]*) echo "Option -d needs a number of days." >&2; exit 1 ;;
esac

# Resolve alias file if not provided (guard against nounset).
if [ -z "${alias_file:-}" ]; then
  if command -v mutt >/dev/null 2>&1; then
    alias_file="$(mutt -Q alias_file 2>/dev/null | sed -nE 's/^alias_file\s*=\s*//p')"
  elif command -v neomutt >/dev/null 2>&1; then
    alias_file="$(neomutt -Q alias_file 2>/dev/null | sed -nE 's/^alias_file\s*=\s*//p')"
  elif [ -f "$HOME/.muttrc" ]; then
    alias_file="$(sed -nE 's/^\s*set\s+alias_file\s*=\s*//p' "$HOME/.muttrc" | head -n1)"
  else
    alias_file=""
  fi
fi
alias_file="${alias_file%\"}"
alias_file="${alias_file#\"}"
# shellcheck disable=SC2088  # match a literal "~" as written in the muttrc
case "${alias_file:-}" in
  "~") alias_file="$HOME" ;;
  "~/"*) alias_file="$HOME/${alias_file:2}" ;;
esac

# Allow creation when -n is set; otherwise require existing file.
if ! [ -f "${alias_file:-}" ]; then
  if [ "$new" = 'true' ] && [ -n "${alias_file:-}" ]; then
    mkdir -p -- "$(dirname -- "$alias_file")"
    : > "$alias_file"
  else
    echo "No alias file found. Exiting!" >&2
    exit 1
  fi
fi

# Make backup.
alias_file_prev="${alias_file}.prev"
if [ "$backup" = 'true' ] && [ -f "${alias_file}" ]; then
  cp -- "${alias_file}" "${alias_file_prev}"
fi

touch "$alias_file"
echo "Using ${alias_file} to store aliases..."

# Make temporary copy of alias file.
alias_file_orig="${alias_file}"
TMPDIR=${TMPDIR:-/tmp}
tmp_dir=$(mktemp -d "$TMPDIR/mutt-alias.XXXXXXXXXX")
cleanup_tmp() { rm -rf -- "${tmp_dir}"; }
trap 'cleanup_tmp' EXIT
alias_file="${tmp_dir}/aliases"
alias_file_new="${tmp_dir}/aliases.new"
if [ "$new" = 'true' ]; then
  # Start from an empty database; the old file is replaced only at the end.
  : > "${alias_file}"
else
  cp -- "${alias_file_orig}" "${alias_file}"
fi
: > "${alias_file_new}"

if [ "$purge" = 'true' ]; then
  # Purge lines previously added by this tool, regardless of alias/local-part relation.
  tmp_purge="${tmp_dir}/aliases.purged"
  if ! grep -Eiv '^alias [^#]*# mutt-alias: e-mail sent on ' "${alias_file}" > "${tmp_purge}"; then
    : > "${tmp_purge}"
  fi
  mv "${tmp_purge}" "${alias_file}"
fi


# Preload seen email addresses from existing alias file to avoid duplicates.
if (( BASH_MAJOR >= 4 )); then
  # Associative-array path (Bash >= 4).
  declare -A SEEN_EMAILS
  while IFS= read -r _addr; do
    [[ -n "$_addr" ]] || continue
    _addr="$(to_lower "$_addr")"
    SEEN_EMAILS["$_addr"]=1
  done < <(sed -nE 's/.*<([^>]+)>.*/\1/p' "${alias_file}")
  seen_has() { local a; a="$(to_lower "$1")"; [[ -n "${SEEN_EMAILS[$a]:-}" ]]; }
  seen_add() { local a; a="$(to_lower "$1")"; SEEN_EMAILS["$a"]=1; }
else
  # File-backed path (Bash 3.x).
  seen_emails_file="${tmp_dir}/seen_emails"
  : > "$seen_emails_file"
  sed -nE 's/.*<([^>]+)>.*/\1/p' "${alias_file}" | while IFS= read -r _addr; do
    printf '%s\n' "$(to_lower "$_addr")"
  done >> "$seen_emails_file"
  seen_has() {
    local a; a="$(to_lower "$1")"
    # Return 0 if found, 1 otherwise.
    grep -Fqx -- "$a" "$seen_emails_file" >/dev/null 2>&1
  }
  seen_add() {
    local a; a="$(to_lower "$1")"
    printf '%s\n' "$a" >> "$seen_emails_file"
  }
fi

NOW=$(date +%s)
old_IFS=$IFS
for directory in "$@"; do
  # Restore IFS during loop body.
  IFS=${old_IFS}
  if [ ! -d "${directory}" ]; then
    echo "Skipping ${directory}: not a directory" >&2
    continue
  fi
  echo "Processing ${directory}"
  if [ "${max_age}" = "0" ]; then
    emails="$(find "${directory}" -type f -print)"
  else
    emails="$(find "${directory}" -type f -mtime "-${max_age}" -print)"
  fi

  [ -n "$emails" ] || continue
  for email in $emails; do
    # Parse "To:" and "Date:" (unfolded).
    in_to="$(header_value To "$email")"
    in_date="$(header_value Date "$email")"

    epoch=0
    out_age=0
    if [[ -n "$in_date" ]]; then
      epoch=$(date -ud "$in_date" +%s 2>/dev/null || echo 0)
    fi
    if [[ "$max_age" != "0" && $epoch -gt 0 ]]; then
      out_age=$(( (NOW - epoch) / 86400 ))
    fi
    if (( epoch > 0 )); then
      hr_out_date=$(date -ud "@$epoch" +%Y-%m-%d@%H:%M:%S)
    else
      hr_out_date="$in_date"
    fi

    # Robustly split To: into address-specs using a state machine.
    [ -n "$in_to" ] || continue
    while IFS= read -r each_to; do
      # Extract email and display name (raw, unescaped for alias derivation).
      IFS=$'\t' read -r out_to name_raw <<<"$(extract_email_and_name "$each_to")"

      # Skip if no valid email.
      if [[ -z "$out_to" ]]; then
        continue
      fi

      # Decode RFC 2047-encoded display names before alias generation.
      name_raw="$(decode_mime_header "$name_raw")"
      name_raw="$(maybe_fix_mojibake "$name_raw")"

      # Normalize case of email (mutt treats addresses case-insensitively).
      out_to="$(to_lower "$out_to")"

      # - If display name is present, build alias from it.
      # - Otherwise, use full local-part.
      if [[ -n "$name_raw" ]]; then
        alias_to="$(alias_from_display_name "$name_raw")"
      else
        alias_to="$(sanitize_alias "${out_to%@*}")"
      fi
      # Fallback to local-part if the result is empty after sanitization.
      if [[ -z "$alias_to" ]]; then
        alias_to="$(sanitize_alias "${out_to%@*}")"
      fi

      # Normalize decoded display name for storage (escaping, commas policy).
      name_to="$(normalize_display_name "$name_raw")"

      if [[ "$out_to" =~ ^${email_regexp}$ ]]; then
        # Apply age filter first, then duplicate filter.
        if [ "0" = "$max_age" ] || [ "$out_age" -lt "$max_age" ]; then
          if ! seen_has "$out_to"; then
            new_entry="alias ${alias_to} \"${name_to}\" <${out_to}> # mutt-alias: e-mail sent on ${hr_out_date}"
            echo "${new_entry}" >> "${alias_file_new}"
            seen_add "$out_to"
          fi
        fi
      fi
    done < <(split_addrlist "$in_to")
  done
done

# Restore IFS.
IFS=${old_IFS}

# ERE-compatible approximation of word-boundary for email-like tokens.
# This avoids GNU grep -P.
begin_ere='(^|[^[:alnum:]._%+-])'
end_ere='($|[^[:alnum:]._%+-])'
middle_ere='([[:alnum:]._%+-]*([0-9]{9,}|([0-9]+[a-z]+){3,}|\+|nicht-?antworten|ne-?pas-?repondre|not?[-_.]?reply|(un)?subscribe|MAILER-DAEMON)[[:alnum:]._%+-]*@([[:alnum:]-]+\.)+[[:alpha:]]{2,})'
filter_regexp="${begin_ere}${middle_ere}${end_ere}"

if [ "$filter" = 'true' ]; then
  if ! grep -Eiv -- "$filter_regexp" "${alias_file_new}" > "${alias_file_new}.filtered"; then
    : > "${alias_file_new}.filtered"
  fi
  mv "${alias_file_new}.filtered" "${alias_file_new}"
fi

# Append new entries to the alias file.
cat "${alias_file_new}" >> "${alias_file}"
rm -f "${alias_file_new}"

if [ "$Filter" = 'true' ]; then
  if ! grep -Eiv -- "$filter_regexp" "${alias_file}" > "${alias_file}.filtered"; then
    : > "${alias_file}.filtered"
  fi
  mv "${alias_file}.filtered" "${alias_file}"
fi

# Override alias file by temporary copy of alias file
# (written in place to keep permissions and a symlinked alias file).
cat -- "${alias_file}" > "${alias_file_orig}"

# Return time it took to run, removing leading zeros.
format_duration() {
  local s="$1"
  local h=$(( s / 3600 ))
  local m=$(( (s % 3600) / 60 ))
  local sec=$(( s % 60 ))
  printf '%02d:%02d:%02d' "$h" "$m" "$sec"
}
TOTALTIME=$(format_duration "$SECONDS" | sed -E 's/^0(0:(0)?)?//')
echo "Database updated in ${TOTALTIME}."
