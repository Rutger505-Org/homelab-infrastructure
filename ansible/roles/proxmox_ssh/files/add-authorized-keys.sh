#!/bin/sh
# Appends the public keys on stdin that are missing from the file in $1 and
# prints each one. With $2 = check it only prints.
set -eu
file=$1
mode=${2:-write}

while read -r type key comment; do
  [ -n "$key" ] || continue
  if grep -qsF -- "$type $key" "$file"; then continue; fi
  echo "missing key: $comment"
  [ "$mode" = check ] && continue
  if [ -s "$file" ] && [ -n "$(tail -c1 "$file")" ]; then echo >> "$file"; fi
  echo "$type $key $comment" >> "$file"
done
