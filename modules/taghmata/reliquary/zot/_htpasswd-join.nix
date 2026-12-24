# zot-htpasswd-join: the combiner's assembly step (reliquary/zot `zot-auth`), as
# a package so checks.zot-htpasswd-join can run it on fake lines.
#
#   zot-htpasswd-join FILE...
#
# Prints every non-blank line of the files in order, one per line. Fails
# without printing any line content (they are password hashes) when a line is
# not `<user>:<bcrypt>`, a user appears twice, or a file is missing or holds no
# accepted line (empty or blank only, e.g. a seed whose source was empty). So
# a bad or clashing var cannot reach zot, and no holder silently drops out.
{ writeShellApplication, gawk }:
writeShellApplication {
  name = "zot-htpasswd-join";
  runtimeInputs = [ gawk ];
  text = ''
    if [ "$#" -eq 0 ]; then
      echo "zot-htpasswd-join: no input files" >&2
      exit 1
    fi
    for f in "$@"; do
      if [ ! -s "$f" ]; then
        echo "zot-htpasswd-join: $f is missing or empty" >&2
        exit 1
      fi
    done
    # awk reads each file's last line even without a trailing newline, and a
    # record never spans two files. ARGIND (gawk) is the current file's index,
    # for the per-file count.
    gawk '
      NF == 0 { next }
      !/^[a-z0-9][a-z0-9-]*:\$2[aby]\$[0-9][0-9]\$[.\/A-Za-z0-9]{53}$/ {
        printf "zot-htpasswd-join: %s line %d is not <user>:<bcrypt hash>\n", FILENAME, FNR > "/dev/stderr"
        bad = 1
        next
      }
      {
        user = substr($0, 1, index($0, ":") - 1)
        if (user in seen) {
          printf "zot-htpasswd-join: user %s appears twice (%s line %d)\n", user, FILENAME, FNR > "/dev/stderr"
          bad = 1
          next
        }
        seen[user] = 1
        accepted[ARGIND]++
        lines[++n] = $0
      }
      END {
        for (i = 1; i < ARGC; i++) {
          if (!(i in accepted)) {
            printf "zot-htpasswd-join: %s holds no accepted line\n", ARGV[i] > "/dev/stderr"
            bad = 1
          }
        }
        if (bad) exit 1
        for (i = 1; i <= n; i++) print lines[i]
      }
    ' "$@"
  '';
}
