#!/usr/bin/env bash
# export_public.sh: copy the project into a clean directory for pushing to GitHub, then scan it for anything that must not leak.
#
#   ./tools/export_public.sh [--list] <target-dir>
#
# - The target must not exist or must be empty. It never writes into the source folder (the script has no --delete).
# - Honours .gitignore (rsync dir-merge) and PUBLIC_EXCLUDE.txt; always drops node_modules, build, dist, .DS_Store...
# - Scans the target and ONLY prints "file:line  [kind]", never the value found. Any finding exits with code 1.
# - Lines/blocks marked "test-vector" (public test vectors) are skipped by the long-hex scan.
# - The public repo is English-only: any line with Vietnamese diacritics is a finding, except in the i18n files
#   (Localizable.xcstrings, InfoPlist/vi.lproj strings, src/i18n/vi.json), lines marked "vi-keyword", blocks between
#   "vi-begin" and "vi-end", and the author-name line of LICENSE.
# Needs: bash, rsync, perl (built into macOS). Optional: gitleaks.
set -euo pipefail

LIST=0
if [ "${1:-}" = "--list" ]; then LIST=1; shift; fi
DEST_ARG="${1:-}"
[ -n "$DEST_ARG" ] && [ $# -eq 1 ] || { echo "Usage: $0 [--list] <target-dir>" >&2; exit 2; }

die() { echo "ERROR: $*" >&2; exit 2; }

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
[ -f "$SRC/PUBLIC_EXCLUDE.txt" ] || die "not found: $SRC/PUBLIC_EXCLUDE.txt"
command -v rsync >/dev/null || die "rsync is required"
command -v perl  >/dev/null || die "perl is required"

# ---- Check the target directory -------------------------------------------------
case "$DEST_ARG" in .|..|/) die "invalid target: $DEST_ARG" ;; esac
if [ -e "$DEST_ARG" ] || [ -L "$DEST_ARG" ]; then
  [ -d "$DEST_ARG" ] || die "target exists but is not a directory"
  [ -z "$(ls -A "$DEST_ARG")" ] || die "target directory is not empty (remove it or pick another): $DEST_ARG"
  DEST="$(cd "$DEST_ARG" && pwd -P)"
else
  PARENT="$(dirname "$DEST_ARG")"
  [ -d "$PARENT" ] || die "parent directory of the target does not exist: $PARENT"
  DEST="$(cd "$PARENT" && pwd -P)/$(basename "$DEST_ARG")"
fi
case "$DEST/" in "$SRC/"*) die "target is inside the source folder" ;; esac
case "$SRC/" in "$DEST/"*) die "target contains the source folder (would overwrite the source)" ;; esac
mkdir -p "$DEST"

# ---- Copy --------------------------------------------------------------------
echo "Source: $SRC"
echo "Target: $DEST"
rsync -a --prune-empty-dirs \
  --filter=':- .gitignore' \
  --exclude-from="$SRC/PUBLIC_EXCLUDE.txt" \
  --exclude='node_modules' --exclude='build' --exclude='dist' \
  --exclude='.DS_Store' --exclude='xcuserdata' --exclude='__pycache__' \
  --exclude='Local.xcconfig' --exclude='.git' --exclude='.temp_*' \
  --exclude='/PUBLIC_EXCLUDE.txt' \
  "$SRC"/ "$DEST"/

COUNT=$(find "$DEST" -type f | wc -l | tr -d ' ')
echo "Copied $COUNT files."
if [ "$LIST" -eq 1 ]; then (cd "$DEST" && find . -type f | sed 's|^\./||' | LC_ALL=C sort); fi

# ---- Scan --------------------------------------------------------------------
# Patterns are written as [x] (or with \x{...} escapes) so this file does not match itself.
FINDINGS=0
echo "Scanning for anything sensitive (prints only file:line and kind)..."

# 1) Sensitive file types and symlinks
while IFS= read -r f; do
  echo "${f#"$DEST"/}:0  [sensitive file]"; FINDINGS=$((FINDINGS+1))
done < <(find "$DEST" \( -type l -o -type f \( -iname '*.sqlite' -o -iname '*.sqlite-shm' -o -iname '*.sqlite-wal' \
          -o -iname '*.db' -o -iname '*.db-shm' -o -iname '*.db-wal' -o -iname '*.pem' -o -iname '*.p12' -o -iname '*.p8' \
          -o -iname '*.rpk' -o -iname '*.zip' -o -iname '*.mobileprovision' \) \) -print | LC_ALL=C sort)

# 2) Contents of text files
SCAN_OUT="$(find "$DEST" -type f -print0 | perl -0ne '
  chomp; my $f = $_;
  next unless -T $f;
  open(my $h, "<:raw", $f) or next;
  (my $rel = $f) =~ s{^\Q'"$DEST"'\E/}{};
  my $skipwords = ($rel eq "tools/export_public.sh" || $rel eq "PUBLIC_EXCLUDE.txt");
  # i18n files may hold Vietnamese text (the vi localisation); everything else must be English-only.
  my $skipvi = ($rel =~ m{(?:^|/)(?:Localizable|InfoPlist)\.xcstrings$} || $rel =~ m{(?:^|/)vi\.lproj/} || $rel =~ m{(?:^|/)i18n/vi\.json$});
  my $vi = 0;
  my $blk = 0; my $n = 0;
  local $/ = "\n";
  while (my $l = <$h>) {
    $n++;
    if    ($l =~ /^\s*<!--\s*test-vector\s*-->\s*$/)  { $blk = 1; next }
    elsif ($l =~ /^\s*<!--\s*\/test-vector\s*-->\s*$/) { $blk = 0; next }
    my $tv = ($blk || $l =~ /test-vector/);
    # Vietnamese diacritics (Latin letters with Vietnamese marks, precomposed or combining); escapes keep this file ASCII.
    if    ($l =~ /^\s*(?:\/\/|\/\*|#|<!--)\s*vi-begin\b/) { $vi = 1 }
    elsif ($l =~ /^\s*(?:\/\/|\/\*|#|<!--)\s*vi-end\b/)   { $vi = 0; next }
    unless ($skipvi || $vi || $l =~ /vi-keyword/ || ($rel eq "LICENSE" && $l =~ /^Copyright \(C\) \d{4} Phan T/)) {
      my $u = $l; utf8::decode($u);
      print "$rel:$n  [Vietnamese diacritics]\n" if $u =~ /[\x{C0}-\x{C3}\x{C8}-\x{CA}\x{CC}\x{CD}\x{D2}-\x{D5}\x{D9}\x{DA}\x{DD}\x{E0}-\x{E3}\x{E8}-\x{EA}\x{EC}\x{ED}\x{F2}-\x{F5}\x{F9}\x{FA}\x{FD}\x{102}\x{103}\x{110}\x{111}\x{128}\x{129}\x{168}\x{169}\x{1A0}\x{1A1}\x{1AF}\x{1B0}\x{300}-\x{303}\x{309}\x{323}\x{1EA0}-\x{1EF9}]/;
    }
    unless ($skipwords) {
      print "$rel:$n  [mentions third-party app (G Navigation)]\n" if $l =~ /G ?Navigation/i;
      print "$rel:$n  [mentions gnav]\n"                         if $l =~ /gnav/i;
      print "$rel:$n  [mentions APK]\n"                          if $l =~ /\bAPK\b/i;
      print "$rel:$n  [mentions private folder]\n"                if $l =~ m{Documents/private}i;
    }
    print "$rel:$n  [absolute machine path]\n" if $l =~ m{/Use[r]s/};
    print "$rel:$n  [DEVELOPMENT_TEAM has a value]\n"  if $l =~ /DEVELOPMENT_TEA[M]\s*=\s*(?!X+\b)[A-Z0-9]/;
    print "$rel:$n  [private key]\n"                if $l =~ /BEGIN .*PRIVATE KE[Y]/;
    print "$rel:$n  [encryptKey with a value]\n"      if $l =~ /encryptKe[y]["\x27]?\s*[:=]\s*["\x27][A-Za-z0-9+\/=_-]{16,}["\x27]/
                                                     || $l =~ /encryptKe[y]<\/key>\s*<string>[^<]{16,}/;
    unless ($tv) {
      while ($l =~ /(?<![0-9A-Fa-f])([0-9A-Fa-f]{32,})(?![0-9A-Fa-f])/g) {
        my ($len, $pre) = (length($1), substr($l, 0, $-[1]));
        next if $len == 40 && $pre =~ /(?:commit|blob\/|commits?\/|tree\/|sha1?)[\s`\x27":=]*$/i;
        print "$rel:$n  [long hex string ($len chars)]\n"; last;
      }
    }
  }
')"
if [ -n "$SCAN_OUT" ]; then
  printf '%s\n' "$SCAN_OUT"
  FINDINGS=$((FINDINGS + $(printf '%s\n' "$SCAN_OUT" | wc -l | tr -d ' ')))
fi

# 2b) Machine-specific values (Team ID from Local.xcconfig) appearing anywhere in the target, including prose.
LOCAL_XC="$SRC/ios-app/BandNavTest/Config/Local.xcconfig"
if [ -f "$LOCAL_XC" ]; then
  LOCAL_TEAM="$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*\([A-Za-z0-9]*\).*/\1/p' "$LOCAL_XC" | head -1)"
  if [ -n "$LOCAL_TEAM" ] && [ "$LOCAL_TEAM" != "XXXXXXXXXX" ]; then
    LOCAL_OUT="$(grep -rIn -F -e "$LOCAL_TEAM" "$DEST" 2>/dev/null | cut -d: -f1,2 | sed -e "s|^$DEST/||" -e 's|$|  [local Team ID]|' || true)"
    if [ -n "$LOCAL_OUT" ]; then
      printf '%s\n' "$LOCAL_OUT"
      FINDINGS=$((FINDINGS + $(printf '%s\n' "$LOCAL_OUT" | wc -l | tr -d ' ')))
    fi
  fi
  unset LOCAL_TEAM
fi

# 3) gitleaks (if installed)
if command -v gitleaks >/dev/null 2>&1; then
  echo "Running gitleaks..."
  if ! gitleaks detect --no-git --redact -s "$DEST"; then
    echo "gitleaks reported findings (see above)."; FINDINGS=$((FINDINGS+1))
  fi
else
  echo "Hint: gitleaks is not installed; consider installing and running it too:  brew install gitleaks"
fi

if [ "$FINDINGS" -gt 0 ]; then
  echo "FAILED: $FINDINGS findings. Fix the source and run again; do not push publicly yet." >&2
  exit 1
fi
echo "PASSED: no findings. Target: $DEST ($COUNT files)."
