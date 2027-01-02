# The ARTEX files that this flake follows, where they differ between two sources of ARTEX:
#   upstream-changes.sh <old source> <new source> <upstream-files
old=$1 new=$2
while IFS= read -r path; do
  if [[ ! -e $new/$path ]]; then
    echo "- \`$path\` (gone)"
  elif ! diff -rq "$old/$path" "$new/$path" >/dev/null; then
    echo "- \`$path\`"
  fi
done
