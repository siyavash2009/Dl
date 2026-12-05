#!/data/data/com.termux/files/usr/bin/bash
# usage: bash dl.sh links.txt
# links.txt: one link per line. Optional header lines before links:
#   User-Agent: ...
#   Cookie: ...
#   Referer: ...   (if not set, Referer = link itself)

LIST="${1:-links.txt}"
OUT="${OUT_DIR:-$HOME/storage/downloads/audio}"
UA="Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Mobile Safari/537.36"
EXTRA=""
# audio pick: first try MATCH1 (istanbul), then MATCH2 (turkish). Case ignored.
MATCH1="${MATCH1:-stanbul}"
MATCH2="${MATCH2:-language=(tur|tr)(\||$)|turk|türk}"

[ -f "$LIST" ] || { echo "file $LIST not found"; exit 1; }
command -v ffmpeg >/dev/null || { echo "run: pkg install ffmpeg"; exit 1; }
TMPDIR="${TMPDIR:-${PREFIX:+$PREFIX/tmp}}"; TMPDIR="${TMPDIR:-/tmp}"; mkdir -p "$TMPDIR"
mkdir -p "$OUT" 2>/dev/null || { OUT="./out"; mkdir -p "$OUT"; }

# encoder: fdk if exists, else native aac
if ffmpeg -hide_banner -encoders 2>/dev/null | grep -q libfdk_aac; then
  ENC=(-c:a libfdk_aac -profile:a aac_he -b:a 56k -ac 2 -f adts)
else
  echo "WARN: libfdk_aac not in this ffmpeg. Use plain aac 56k."
  ENC=(-c:a aac -b:a 56k -ac 2 -f adts)
fi

# link is HLS playlist (x-mpegURL) without .m3u8 name: allow all segment types
HLS=(-allowed_extensions ALL -protocol_whitelist file,http,https,tcp,tls,crypto,data)
# newer ffmpeg has extra options. add only if this ffmpeg knows them.
HLSHELP=$(ffmpeg -hide_banner -h demuxer=hls 2>&1)
printf '%s' "$HLSHELP" | grep -q allowed_segment_extensions && HLS+=(-allowed_segment_extensions ALL)
printf '%s' "$HLSHELP" | grep -q extension_picky && HLS+=(-extension_picky 0)

fmt() { printf '%02d:%02d:%02d' $(($1/3600)) $(($1%3600/60)) $(($1%60)); }

# read ffmpeg -progress lines, draw bar. arg: total seconds (0 = unknown)
# terminal: one line bar. no terminal (CI log): one line every 10%
bar() {
  local total="$1" line us secs pct fill b e size=0 w last=-1 cols
  cols=$(tput cols 2>/dev/null || echo 60)
  w=$((cols-34)); [ "$w" -gt 28 ] && w=28; [ "$w" -lt 6 ] && w=6
  while IFS= read -r line; do
    case "$line" in
      total_size=*)
        size="${line#total_size=}"; [[ $size =~ ^[0-9]+$ ]] || size=0 ;;
      out_time_us=*)
        us="${line#out_time_us=}"; [[ $us =~ ^[0-9]+$ ]] || continue
        secs=$((us/1000000))
        if [ "$total" -gt 0 ]; then
          pct=$((secs*100/total)); [ "$pct" -gt 100 ] && pct=100
          if [ -t 1 ]; then
            fill=$((pct*w/100))
            b=$(printf '%*s' "$fill" '' | tr ' ' '#')
            e=$(printf '%*s' "$((w-fill))" '' | tr ' ' '-')
            printf '\r[%s%s] %3d%% %s/%s\033[K' "$b" "$e" "$pct" "$(fmt $secs)" "$(fmt $total)"
          elif [ $((pct/10)) -ne "$last" ]; then
            last=$((pct/10))
            echo "    ${pct}%  $(fmt $secs)/$(fmt $total)"
          fi
        else
          if [ -t 1 ]; then
            printf '\r%s  %s KB\033[K' "$(fmt $secs)" "$((size/1024))"
          elif [ $((secs/300)) -ne "$last" ]; then
            last=$((secs/300))
            echo "    $(fmt $secs)  $((size/1024)) KB"
          fi
        fi ;;
      progress=end) [ -t 1 ] && printf '\n' ;;
    esac
  done
}

# cookie header from a curl cookie jar (name=value; ...)
cookie_from_jar() {
  awk -F'\t' '/^#HttpOnly_/{sub(/^#HttpOnly_/,"")} !/^#/ && NF>=7 {printf "%s=%s; ",$6,$7}' "$1" 2>/dev/null | sed 's/; $//'
}

# show what the server answers (status + a few headers)
diag() {  # url referer cookie
  echo "    --- diag: $1"
  curl -sS -m 20 -o /dev/null -D - -A "$UA" -H "Referer: $2" ${3:+-H "Cookie: $3"} "$1" 2>&1 \
    | tr -d '\r' | grep -iE '^(HTTP|server|cf-|set-cookie|location|content-type|x-)|curl:' | head -n 12 | cut -c1-160 | sed 's/^/    /'
}

n=0; ok=0; fail=0

while IFS= read -r line <&3 || [ -n "$line" ]; do
  line="${line%$'\r'}"
  line="$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [ -z "$line" ] && continue
  case "$line" in \#*) continue ;; esac

  case "$line" in
    [Uu]ser-[Aa]gent:*) UA="$(printf '%s' "${line#*:}" | sed 's/^[[:space:]]*//')"; continue ;;
    http*) ;;
    *:*) EXTRA+="$line"$'\r\n'; continue ;;
  esac

  url="$line"
  n=$((n+1))

  # name from show id + season + episode
  show=""
  [[ $url =~ (tt[0-9]+) ]] && show="${BASH_REMATCH[1]}_"
  if [[ $url =~ /[sS]([0-9]+)/[eE]([0-9]+) ]]; then
    name=$(printf '%sS%02dE%02d' "$show" $((10#${BASH_REMATCH[1]})) $((10#${BASH_REMATCH[2]})))
  else
    name="${show}item$n"
  fi
  file="$OUT/$name.aac"

  if [ -s "$file" ]; then
    echo "[$n] skip (exists): $name.aac"
    continue
  fi

  # headers: link itself as Referer + its Origin
  origin=$(printf '%s' "$url" | sed -E 's#^(https?://[^/]+).*#\1#')

  # master link: .../mm/tt../s1/e01/... -> .../vs/tt../s1/e01
  # open it first: take its cookies, use it as Referer
  ref="$url"; cookie=""; master=""
  if [[ $url =~ ^(https?://[^/]+)/mm/(tt[0-9]+/[sS][0-9]+/[eE][0-9]+)/ ]]; then
    master="${BASH_REMATCH[1]}/vs/${BASH_REMATCH[2]}"
    ref="$master"
    if command -v curl >/dev/null; then
      jar="$TMPDIR/cookies.txt"; : > "$jar"
      curl -sS -L -m 30 -o /dev/null -D "$TMPDIR/master_hdr.txt" -c "$jar" \
           -A "$UA" -H "Referer: $master" "$master" 2>/dev/null
      cookie=$(cookie_from_jar "$jar")
      echo "    master: $(tr -d '\r' < "$TMPDIR/master_hdr.txt" | grep -m1 '^HTTP' | cut -c1-40)  cookies: $(printf '%s' "$cookie" | tr ';' '\n' | grep -c '=')"
    fi
  fi

  H=""
  printf '%s' "$EXTRA" | grep -qi '^referer:' || H+="Referer: $ref"$'\r\n'
  printf '%s' "$EXTRA" | grep -qi '^origin:'  || H+="Origin: $origin"$'\r\n'
  if [ -n "$cookie" ] && ! printf '%s' "$EXTRA" | grep -qi '^cookie:'; then
    H+="Cookie: $cookie"$'\r\n'
  fi
  H+="$EXTRA"

  echo "[$n] $name  <-  $url"

  # list audio tracks only, read tags (language/title)
  info=$(ffprobe -hide_banner -v error -user_agent "$UA" -headers "$H" "${HLS[@]}" \
      -select_streams a \
      -show_entries stream=index:stream_tags=language,title,name,handler_name:format=duration \
      -of compact=p=0 "$url" 2>"$TMPDIR/ffp_err.txt" </dev/null)

  dur=$(printf '%s\n' "$info" | sed -nE 's/^duration=([0-9]+).*/\1/p' | head -1)
  dur="${dur:-0}"

  pick() { printf '%s\n' "$info" | grep -iE "$1" | head -1 | sed -nE 's/^index=([0-9]+).*/\1/p'; }
  idx=$(pick "$MATCH1")
  [ -z "$idx" ] && idx=$(pick "$MATCH2")
  MAP="0:$idx"
  # direct audio playlist (...index-a1.gif): it is audio only, take first audio
  if [ -z "$idx" ] && [[ $url =~ -a[0-9]+\.[A-Za-z0-9]+$ ]]; then
    idx="direct"; MAP="0:a:0"
  fi

  if [ -z "$idx" ]; then
    echo "FAIL: no Turkish/Istanbul audio tag found. Audio tracks:"
    printf '%s\n' "$info" | sed 's/^/    /'
    echo "    ffprobe error:"
    tail -n 12 "$TMPDIR/ffp_err.txt" | cut -c1-200 | sed 's/^/    /'
    echo "    (set MATCH1='regex' to pick by tag)"
    fail=$((fail+1))
    continue
  fi
  echo "    audio map: $MAP"

  # map only this audio track. Video not opened, not downloaded.
  ffmpeg -nostdin -hide_banner -loglevel error -nostats -progress pipe:1 -y \
      -user_agent "$UA" -headers "$H" "${HLS[@]}" \
      -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 \
      -i "$url" -vn -map "$MAP" "${ENC[@]}" "$file.part" \
      2>"$TMPDIR/ff_err.txt" | bar "$dur"
  rc=${PIPESTATUS[0]}

  if [ "$rc" -eq 0 ] && [ -s "$file.part" ]; then
    mv "$file.part" "$file"
    echo "    saved: $(du -h "$file" | cut -f1)"
    ok=$((ok+1))
  else
    rm -f "$file.part"
    echo "FAIL: $url"
    tail -n 5 "$TMPDIR/ff_err.txt" | cut -c1-200 | sed 's/^/    /'
    if [ -z "$DIAG_DONE" ] && command -v curl >/dev/null; then
      DIAG_DONE=1
      [ -n "$master" ] && diag "$master" "$master" ""
      diag "$url" "$ref" "$cookie"
    fi
    fail=$((fail+1))
  fi
done 3< "$LIST"

echo "done. ok=$ok fail=$fail  dir=$OUT"
[ "$fail" -eq 0 ]
