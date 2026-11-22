#!/usr/bin/env bash
# Joins the parts of each Fazenda Cogumelo episode into one video. Runs on GitHub (join-episodes.yml).
#
# The list of clips comes in the CLIPS variable (the repository secret of the same name), so that
# the clips' addresses are never in the code or in the log. Its format: one block per episode,
# blocks separated by an empty line; the first line of a block is the episode's file name, each
# following line is the address of one part, in order. A block with a single address is an episode
# that is already one clip: it is copied as it is, so the folder ends up with every episode.
#
# ONLY (optional): file names separated by spaces; only those episodes are built.
set -euo pipefail

: "${CLIPS:?the CLIPS secret is empty or missing}"
ONLY="${ONLY:-}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

mkdir -p parts out
built=0
blocks=0

probe() { ffprobe -v error -select_streams "$1" -show_entries "stream=$2" -of csv=p=0 "$3" | head -n 1; }

build() {
  local name="$1"; shift
  local count=$#
  blocks=$((blocks + 1))
  # Nothing read from the list is ever printed unless it has been checked first: a line that is
  # not what it should be could be (part of) a clip address, and the log of this repo is public.
  if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "::error::block $blocks of the list: its first line is not a file name (letters, digits, dot, dash)"; exit 1
  fi
  # GitHub hides every line of the secret in the log, the file names included, so the name is
  # printed with spaces in place of its dashes.
  local label="${name//-/ }"
  if [ "$count" -eq 0 ]; then
    echo "::error::block $blocks ($label) has no clip address"; exit 1
  fi
  if [ -n "$ONLY" ] && ! grep -qw -- "$name" <<<"$ONLY"; then
    return
  fi

  local files=() i=0 url f
  for url in "$@"; do
    i=$((i + 1))
    if [[ "$url" != https://* ]]; then
      echo "::error::block $blocks ($label), part $i: the line is not an https address"; exit 1
    fi
    echo "::add-mask::$url"
    f="parts/${name}-part${i}.mp4"
    if ! curl -fsSL --retry 3 --retry-delay 5 -o "$f" "$url" </dev/null; then
      echo "::error::$label: part $i could not be downloaded"; exit 1
    fi
    files+=("$f")
  done

  local out="out/${name}.mp4"
  if [ "$count" -eq 1 ]; then
    cp "${files[0]}" "$out"
  else
    # every part takes the frame rate and the size of part 1, so the cut between them is clean
    local fps w h
    fps=$(probe v:0 r_frame_rate "${files[0]}")
    w=$(probe v:0 width "${files[0]}")
    h=$(probe v:0 height "${files[0]}")
    local inputs=() filter="" idx
    for idx in "${!files[@]}"; do
      if [ -z "$(probe a:0 codec_name "${files[$idx]}")" ]; then
        echo "::error::$label: part $((idx + 1)) has no sound, so it cannot be joined"; exit 1
      fi
      inputs+=(-i "${files[$idx]}")
      filter+="[${idx}:v:0]fps=${fps},scale=${w}:${h},setsar=1,format=yuv420p[v${idx}];"
      filter+="[${idx}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[a${idx}];"
    done
    for idx in "${!files[@]}"; do
      filter+="[v${idx}][a${idx}]"
    done
    filter+="concat=n=${count}:v=1:a=1[v][a]"
    # -nostdin: without it ffmpeg reads the keyboard input, which here is the rest of the clip
    # list, and the episodes after the first one were lost (the first run, 2026-11-22).
    ffmpeg -nostdin -hide_banner -loglevel error -y "${inputs[@]}" -filter_complex "$filter" \
      -map "[v]" -map "[a]" \
      -c:v libx264 -preset slow -crf 17 -pix_fmt yuv420p \
      -c:a aac -b:a 192k -movflags +faststart "$out"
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
