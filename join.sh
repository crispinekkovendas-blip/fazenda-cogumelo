#!/usr/bin/env bash
# Joins the parts of each episode into one video. Runs on GitHub (join-episodes.yml).
#
# The list of clips comes in the CLIPS variable (the repository secret of the same name), so that
# the clips' addresses are never in the code or in the log. Its format: one block per episode,
# blocks separated by an empty line; the first line of a block is the episode's file name, each
# following line is the address of one part, in order. A block with a single address is an episode
# that is already one clip: it is copied as it is, so the folder ends up with every episode.
#
# A block may also carry sound to lay over the joined picture (the parts keep their own sound
# under it):
#   voice <part> <seconds> <address> [gain]   a recorded line (a narrator, a character off screen)
#                                             that starts <seconds> into part number <part>
#   music <address> [gain]                    one score under the whole episode, in stereo, faded
#                                             out at the end
# While a voice line speaks, the parts' own sound and the score step back. A block without such
# lines is joined exactly as before.
#
# ONLY (optional): file names separated by spaces; only those episodes are built.
set -euo pipefail

: "${CLIPS:?the CLIPS secret is empty or missing}"
ONLY="${ONLY:-}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
VOICE_GAIN="1.0"
MUSIC_GAIN="0.4"

RE_URL='^https://[^[:space:]]+$'
RE_VOICE='^voice ([0-9]+) ([0-9]+(\.[0-9]+)?) (https://[^[:space:]]+)( ([0-9]+(\.[0-9]+)?))?$'
RE_MUSIC='^music (https://[^[:space:]]+)( ([0-9]+(\.[0-9]+)?))?$'

mkdir -p parts out
built=0
blocks=0

probe() { ffprobe -v error -select_streams "$1" -show_entries "stream=$2" -of csv=p=0 "$3" | head -n 1; }

fetch() { curl -fsSL --retry 3 --retry-delay 5 -o "$1" "$2" </dev/null; }

build() {
  local name="$1"; shift
  blocks=$((blocks + 1))
  # Nothing read from the list is ever printed unless it has been checked first: a line that is
  # not what it should be could be (part of) a clip address, and the log of this repo is public.
  if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "::error::block $blocks of the list: its first line is not a file name (letters, digits, dot, dash)"; exit 1
  fi
  # GitHub hides every line of the secret in the log, the file names included, so the name is
  # printed with spaces in place of its dashes.
  local label="${name//-/ }"
  if [ "$#" -eq 0 ]; then
    echo "::error::block $blocks ($label) has no clip address"; exit 1
  fi
  if [ -n "$ONLY" ] && ! grep -qw -- "$name" <<<"$ONLY"; then
    return
  fi

  # the block's lines: clip addresses, voice lines, at most one music line
  local urls=() voices=() music="" line n=1
  for line in "$@"; do
    n=$((n + 1))
    if [[ "$line" =~ $RE_URL ]]; then
      urls+=("$line")
    elif [[ "$line" =~ $RE_VOICE ]]; then
      voices+=("${BASH_REMATCH[1]}|${BASH_REMATCH[2]}|${BASH_REMATCH[6]:-$VOICE_GAIN}|${BASH_REMATCH[4]}")
    elif [[ "$line" =~ $RE_MUSIC ]]; then
      if [ -n "$music" ]; then
        echo "::error::block $blocks ($label), line $n: a second music line"; exit 1
      fi
      music="${BASH_REMATCH[3]:-$MUSIC_GAIN}|${BASH_REMATCH[1]}"
    else
      echo "::error::block $blocks ($label), line $n: not an https address, a voice line or a music line"; exit 1
    fi
  done
  local count=${#urls[@]}
  local nvoices=${#voices[@]}
  if [ "$count" -eq 0 ]; then
    echo "::error::block $blocks ($label) has no clip address"; exit 1
  fi

  local files=() i=0 url f
  for url in "${urls[@]}"; do
    i=$((i + 1))
    echo "::add-mask::$url"
    f="parts/${name}-part${i}.mp4"
    if ! fetch "$f" "$url"; then
      echo "::error::$label: part $i could not be downloaded"; exit 1
    fi
    files+=("$f")
  done

  local out="out/${name}.mp4"
  if [ "$count" -eq 1 ] && [ "$nvoices" -eq 0 ] && [ -z "$music" ]; then
    cp "${files[0]}" "$out"
  else
    # every part takes the frame rate and the size of part 1, so the cut between them is clean
    local fps w h
    fps=$(probe v:0 r_frame_rate "${files[0]}")
    w=$(probe v:0 width "${files[0]}")
    h=$(probe v:0 height "${files[0]}")
    local inputs=() filter="" idx
    # where each part starts in the joined video, for the voice lines
    local starts=() total="0" d
    for idx in "${!files[@]}"; do
      if [ -z "$(probe a:0 codec_name "${files[$idx]}")" ]; then
        echo "::error::$label: part $((idx + 1)) has no sound, so it cannot be joined"; exit 1
      fi
      inputs+=(-i "${files[$idx]}")
      filter+="[${idx}:v:0]fps=${fps},scale=${w}:${h},setsar=1,format=yuv420p[v${idx}];"
      filter+="[${idx}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[a${idx}];"
      starts+=("$total")
      d=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "${files[$idx]}")
      total=$(awk -v a="$total" -v b="$d" 'BEGIN { printf "%.3f", a + b }')
    done
    for idx in "${!files[@]}"; do
      filter+="[v${idx}][a${idx}]"
    done
    filter+="concat=n=${count}:v=1:a=1[v]"

    if [ "$nvoices" -eq 0 ] && [ -z "$music" ]; then
      filter+="[a]"
    else
      # the parts' own sound is the bed; the voice lines and the score are mixed over it
      filter+="[bed];"
      local ai=$count j part secs gain ms vlabels="" padto fade
      local duck="threshold=0.03:attack=40:release=600"
      padto=$(awk -v t="$total" 'BEGIN { printf "%.3f", t + 2 }')
      fade=$(awk -v t="$total" 'BEGIN { s = t - 3; if (s < 0) s = 0; printf "%.3f", s }')
      for j in "${!voices[@]}"; do
        IFS='|' read -r part secs gain url <<<"${voices[$j]}"
        part=$((10#$part))
        if [ "$part" -lt 1 ] || [ "$part" -gt "$count" ]; then
          echo "::error::$label: voice line $((j + 1)) names part $part, and there are $count part(s)"; exit 1
        fi
        echo "::add-mask::$url"
        f="parts/${name}-voice$((j + 1)).snd"
        if ! fetch "$f" "$url"; then
          echo "::error::$label: voice line $((j + 1)) could not be downloaded"; exit 1
        fi
        inputs+=(-i "$f")
        ms=$(awk -v a="${starts[$((part - 1))]}" -v b="$secs" 'BEGIN { printf "%d", (a + b) * 1000 }')
        # a voice sits in the middle: brought to one channel, then put on both sides alike
        filter+="[${ai}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=mono,pan=stereo|c0=c0|c1=c0,volume=${gain},adelay=${ms}|${ms}[vo${j}];"
        vlabels+="[vo${j}]"
        ai=$((ai + 1))
      done
      # all the voice lines as one track, as long as the video, so that it can also be the signal
      # that makes the bed and the score step back
      if [ "$nvoices" -eq 1 ]; then
        filter+="[vo0]apad=whole_dur=${padto}[voices];"
      elif [ "$nvoices" -gt 1 ]; then
        filter+="${vlabels}amix=inputs=${nvoices}:duration=longest:normalize=0,apad=whole_dur=${padto}[voices];"
      fi
      if [ -n "$music" ]; then
        IFS='|' read -r gain url <<<"$music"
        echo "::add-mask::$url"
        f="parts/${name}-music.snd"
        if ! fetch "$f" "$url"; then
          echo "::error::$label: the music could not be downloaded"; exit 1
        fi
        inputs+=(-i "$f")
        filter+="[${ai}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume=${gain},atrim=end=${total},afade=t=in:st=0:d=1,afade=t=out:st=${fade}:d=3[mus0];"
        if [ "$nvoices" -gt 0 ]; then
          filter+="[voices]asplit=3[vmix][bkey][mkey];"
          filter+="[bed][bkey]sidechaincompress=${duck}:ratio=3[bedd];"
          filter+="[mus0][mkey]sidechaincompress=${duck}:ratio=2[mus];"
          filter+="[bedd][vmix][mus]amix=inputs=3:duration=first:normalize=0"
        else
          filter+="[bed][mus0]amix=inputs=2:duration=first:normalize=0"
        fi
      else
        filter+="[voices]asplit=2[vmix][bkey];"
        filter+="[bed][bkey]sidechaincompress=${duck}:ratio=3[bedd];"
        filter+="[bedd][vmix]amix=inputs=2:duration=first:normalize=0"
      fi
      filter+=",alimiter=limit=0.95:level=0[a]"
      echo "$label: laid over the picture: $nvoices voice line(s), music: $([ -n "$music" ] && echo yes || echo no)"
    fi

    # -nostdin: without it ffmpeg reads the keyboard input, which here is the rest of the clip
    # list, and the episodes after the first one were lost (the first run, 2026-11-22).
    ffmpeg -nostdin -hide_banner -loglevel error -y "${inputs[@]}" -filter_complex "$filter" \
      -map "[v]" -map "[a]" \
      -c:v libx264 -preset slow -crf 14 -pix_fmt yuv420p \
      -c:a aac -b:a 320k -movflags +faststart "$out"
  fi

  local seconds size
  seconds=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$out")
  size=$(du -h "$out" | cut -f1)
  printf '%s: %s part(s), %.1f s, %s\n' "$label" "$count" "$seconds" "$size"
  printf '| %s | %s | %.1f s | %s |\n' "$label" "$count" "$seconds" "$size" >>"$SUMMARY"
  built=$((built + 1))
}

{
  echo "| Episode | Parts | Length | Size |"
  echo "|---|---|---|---|"
} >>"$SUMMARY"

# The list is read on its own channel (3), so that no program started inside the loop can take
# lines from it.
block=()
while IFS= read -r -u 3 line || [ -n "$line" ]; do
  line="${line%$'\r'}"
  if [ -z "$line" ]; then
    if [ "${#block[@]}" -gt 0 ]; then build "${block[@]}"; block=(); fi
  else
    block+=("$line")
  fi
done 3<<<"$CLIPS"
if [ "${#block[@]}" -gt 0 ]; then build "${block[@]}"; fi

if [ "$built" -eq 0 ]; then
  echo "::error::no episode was built (check the names given in 'only')"; exit 1
fi
echo "$built episode(s) ready in out/"
