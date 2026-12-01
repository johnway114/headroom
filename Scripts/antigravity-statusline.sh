#!/bin/sh
# Captures Antigravity CLI statusLine quota snapshots for Headroom without printing to stdout.
cache_dir="${HOME}/Library/Caches/com.johnconway.headroom"
dest="${cache_dir}/antigravity.json"
mkdir -p "$cache_dir" 2>/dev/null || exit 0
tmp="${cache_dir}/.antigravity.$$.tmp"
if cat > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
  if grep -q '"quota"' "$tmp" && grep -q '"remaining_' "$tmp"; then
    mv -f "$tmp" "$dest" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
else
  rm -f "$tmp"
fi
exit 0
