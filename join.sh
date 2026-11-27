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
#                                             (part 0: <seconds> from the start of the episode)
#   music <address> [gain]                    one score under the whole episode, in stereo, faded
#                                             out at the end
# While a voice line speaks, the parts' own sound and the score step back. A block without such
# lines is joined exactly as before.
#
# An edited episode uses "cut" lines instead of plain addresses: each one is a piece of a clip,
# from <in> to <out> seconds, and the pieces follow each other in the order written.
#   cut <address> <in> <out> [option=value ...]
#     x=<seconds>               dissolve from the cut before into this one (without it: a plain cut)
#     crop=<w>:<h>:<x>:<y>      keep only this window of the picture (it is enlarged to full size)
#     paint=<w>x<h>@<x>@<y>     paint a small thing out: the window is filled, row by row, with the
#                               colours on its left and right; <x> and <y> are its top left corner
#                               and may follow the thing with the clip's own time t
#     tone=<r>,<g>,<b>,<r+>,<g+>,<b+>,<saturation>   colour match: gain and offset per colour
#     sound=<address>@<in>      take the sound from another clip, from <in> seconds; sound=off: none
#     vol=<gain>                loudness of this cut's sound
#     hold=<seconds>            freeze the last frame for this long
#   finish [size=<w>x<h>] [fadein=<s>] [fadeout=<s>] [grain=<strength>]   for the whole episode
# An edited episode also leaves, next to the video, sheets of small frames (one per second) and
# one full-size frame from the middle of each cut, to check the cut without watching it.
#
# ONLY (optional): file names separated by spaces; only those episodes are built.
set -euo pipefail
set -f

: "${CLIPS:?the CLIPS secret is empty or missing}"
ONLY="${ONLY:-}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
VOICE_GAIN="1.0"
MUSIC_GAIN="0.4"

RE_URL='^https://[^[:space:]]+$'
RE_VOICE='^voice ([0-9]+) ([0-9]+(\.[0-9]+)?) (https://[^[:space:]]+)( ([0-9]+(\.[0-9]+)?))?$'
RE_MUSIC='^music (https://[^[:space:]]+)( ([0-9]+(\.[0-9]+)?))?$'
RE_CUT='^cut (https://[^[:space:]]+) ([0-9]+(\.[0-9]+)?) ([0-9]+(\.[0-9]+)?)(( [a-z]+=[^[:space:]]+)*)$'
RE_FINISH='^finish(( [a-z]+=[^[:space:]]+)*)$'
RE_NUM='^[0-9]+(\.[0-9]+)?$'
RE_PAINT='^([0-9]+)x([0-9]+)@([0-9a-z.+*/(),<>-]+)@([0-9a-z.+*/(),<>-]+)$'
RE_TONE='^(-?[0-9.]+),(-?[0-9.]+),(-?[0-9.]+),(-?[0-9.]+),(-?[0-9.]+),(-?[0-9.]+),([0-9.]+)$'
RE_CROP='^[0-9]+:[0-9]+:[0-9]+:[0-9]+$'
RE_SOUND='^(https://[^[:space:]@]+)@([0-9]+(\.[0-9]+)?)$'
RE_SIZE='^([0-9]+)x([0-9]+)$'

mkdir -p parts out
built=0
blocks=0

probe() { ffprobe -v error -select_streams "$1" -show_entries "stream=$2" -of csv=p=0 "$3" | head -n 1; }

fetch() { curl -fsSL --retry 3 --retry-delay 5 -o "$1" "$2" </dev/null; }

# opt <key> <options>: the value of key=value among the options of a cut or finish line
opt() {
  local kv
  for kv in $2; do
    if [ "${kv%%=*}" = "$1" ]; then printf '%s' "${kv#*=}"; return 0; fi
  done
  return 0
}

# Lays the block's voice lines and its score over [bed] and leaves the result in [a]. It works on
# the variables of build(): filter, inputs, voices, music, starts, total, count, name, label, tail.
lay_over() {
  local nvoices=${#voices[@]}
  if [ "$nvoices" -eq 0 ] && [ -z "$music" ]; then
    filter+="[bed]anull${tail}[a]"
    return 0
  fi
  local ai=$(( ${#inputs[@]} / 2 )) j part secs gain url f ms base vlabels="" padto fade
  local duck="threshold=0.03:attack=40:release=600"
  padto=$(awk -v t="$total" 'BEGIN { printf "%.3f", t + 2 }')
  fade=$(awk -v t="$total" 'BEGIN { s = t - 3; if (s < 0) s = 0; printf "%.3f", s }')
  for j in "${!voices[@]}"; do
    IFS='|' read -r part secs gain url <<<"${voices[$j]}"
    part=$((10#$part))
    if [ "$part" -gt "$count" ]; then
      echo "::error::$label: voice line $((j + 1)) names part $part, and there are $count part(s)"; exit 1
    fi
    base="0"
    if [ "$part" -gt 0 ]; then base="${starts[$((part - 1))]}"; fi
    echo "::add-mask::$url"
    f="parts/${name}-voice$((j + 1)).snd"
    if ! fetch "$f" "$url"; then
      echo "::error::$label: voice line $((j + 1)) could not be downloaded"; exit 1
    fi
    inputs+=(-i "$f")
    ms=$(awk -v a="$base" -v b="$secs" 'BEGIN { printf "%d", (a + b) * 1000 }')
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
  filter+=",alimiter=limit=0.95:level=0${tail}[a]"
  echo "$label: laid over the picture: $nvoices voice line(s), music: $([ -n "$music" ] && echo yes || echo no)"
}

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

  # the block's lines: clip addresses or cuts, voice lines, at most one music line, a finish line
  local urls=() cuts=() voices=() music="" finish="" line n=1
  for line in "$@"; do
    n=$((n + 1))
    if [[ "$line" =~ $RE_URL ]]; then
      urls+=("$line")
    elif [[ "$line" =~ $RE_CUT ]]; then
      cuts+=("${BASH_REMATCH[1]}|${BASH_REMATCH[2]}|${BASH_REMATCH[4]}|${BASH_REMATCH[6]# }")
    elif [[ "$line" =~ $RE_VOICE ]]; then
      voices+=("${BASH_REMATCH[1]}|${BASH_REMATCH[2]}|${BASH_REMATCH[6]:-$VOICE_GAIN}|${BASH_REMATCH[4]}")
    elif [[ "$line" =~ $RE_MUSIC ]]; then
      if [ -n "$music" ]; then
        echo "::error::block $blocks ($label), line $n: a second music line"; exit 1
      fi
      music="${BASH_REMATCH[3]:-$MUSIC_GAIN}|${BASH_REMATCH[1]}"
    elif [[ "$line" =~ $RE_FINISH ]]; then
      finish="${BASH_REMATCH[1]# }"
    else
      echo "::error::block $blocks ($label), line $n: not an https address, a cut, a voice line, a music line or a finish line"; exit 1
    fi
  done
  local ncuts=${#cuts[@]}
  local count=${#urls[@]}
  local nvoices=${#voices[@]}
  if [ "$ncuts" -gt 0 ] && [ "$count" -gt 0 ]; then
    echo "::error::block $blocks ($label) mixes plain addresses and cuts"; exit 1
  fi
  if [ "$ncuts" -eq 0 ] && [ "$count" -eq 0 ]; then
    echo "::error::block $blocks ($label) has no clip address"; exit 1
  fi

  local out="out/${name}.mp4"
  local inputs=() filter="" starts=() total="0" tail="" f url i=0 idx d
  local quality=(-preset slow -crf 14)

  if [ "$ncuts" -gt 0 ]; then
    # ---------------------------------------------------------------- an edited episode
    count=$ncuts
    local k cin cout copts src
    # every clip is downloaded once, however many cuts use it
    local -A fileof=()
    local wanted=() nfile=0
    for k in "${!cuts[@]}"; do
      IFS='|' read -r url cin cout copts <<<"${cuts[$k]}"
      wanted+=("$url")
      src=$(opt sound "$copts")
      if [ -n "$src" ] && [ "$src" != "off" ]; then
        if ! [[ "$src" =~ $RE_SOUND ]]; then
          echo "::error::$label: cut $((k + 1)): sound= is not <address>@<seconds> or off"; exit 1
        fi
        wanted+=("${BASH_REMATCH[1]}")
      fi
    done
    for url in "${wanted[@]}"; do
      if [ -z "${fileof[$url]:-}" ]; then
        nfile=$((nfile + 1))
        echo "::add-mask::$url"
        f="parts/${name}-clip${nfile}.mp4"
        if ! fetch "$f" "$url"; then
          echo "::error::$label: clip $nfile could not be downloaded"; exit 1
        fi
        fileof[$url]="$f"
      fi
    done

    IFS='|' read -r url cin cout copts <<<"${cuts[0]}"
    local first="${fileof[$url]}" fps w h
    fps=$(probe v:0 r_frame_rate "$first" | awk -F/ '{ printf "%.6f", $1 / ($2 ? $2 : 1) }')
    w=$(probe v:0 width "$first")
    h=$(probe v:0 height "$first")
    local fsize ffadein ffadeout fgrain
    fsize=$(opt size "$finish"); ffadein=$(opt fadein "$finish"); ffadeout=$(opt fadeout "$finish"); fgrain=$(opt grain "$finish")
    if [ -n "$fsize" ]; then
      if ! [[ "$fsize" =~ $RE_SIZE ]]; then echo "::error::$label: finish size= is not <w>x<h>"; exit 1; fi
      w=${BASH_REMATCH[1]}; h=${BASH_REMATCH[2]}
    fi
    for d in "$ffadein" "$ffadeout" "$fgrain"; do
      if [ -n "$d" ] && ! [[ "$d" =~ $RE_NUM ]]; then echo "::error::$label: a finish value is not a number"; exit 1; fi
    done

    # first pass: where each cut starts and how long it lasts, counted in whole frames
    local sfs=() nfs=() xs=() holds=() durs=() sf ef nf x hold dur start prevdur="0"
    for k in "${!cuts[@]}"; do
      IFS='|' read -r url cin cout copts <<<"${cuts[$k]}"
      sf=$(awk -v t="$cin" -v r="$fps" 'BEGIN { printf "%d", t * r + 0.5 }')
      ef=$(awk -v t="$cout" -v r="$fps" 'BEGIN { printf "%d", t * r + 0.5 }')
      nf=$((ef - sf))
      if [ "$nf" -le 0 ]; then echo "::error::$label: cut $((k + 1)) ends before it starts"; exit 1; fi
      x=$(opt x "$copts"); x=${x:-0}
      hold=$(opt hold "$copts"); hold=${hold:-0}
      if ! [[ "$x" =~ $RE_NUM ]] || ! [[ "$hold" =~ $RE_NUM ]]; then
        echo "::error::$label: cut $((k + 1)): x= or hold= is not a number"; exit 1
      fi
      if [ "$k" -eq 0 ]; then x=0; fi
      dur=$(awk -v n="$nf" -v r="$fps" -v h="$hold" 'BEGIN { printf "%.6f", n / r + h }')
      if ! awk -v x="$x" -v a="$prevdur" -v b="$dur" -v k="$k" 'BEGIN { exit !(k == 0 || (x < a && x < b)) }'; then
        echo "::error::$label: cut $((k + 1)): the dissolve is longer than one of the two cuts"; exit 1
      fi
      start=$(awk -v a="$total" -v x="$x" 'BEGIN { printf "%.6f", a - x }')
      total=$(awk -v s="$start" -v d="$dur" 'BEGIN { printf "%.6f", s + d }')
      sfs+=("$sf"); nfs+=("$nf"); xs+=("$x"); holds+=("$hold"); durs+=("$dur"); starts+=("$start")
      prevdur="$dur"
    done

    # second pass: the picture and the sound of each cut
    local cur="" chain vi ai nau=0 alabels="" paint tone crop sound vol pw ph px py as ae alen fin fout fost ms nextx
    for k in "${!cuts[@]}"; do
      IFS='|' read -r url cin cout copts <<<"${cuts[$k]}"
      f="${fileof[$url]}"
      sf=${sfs[$k]}; nf=${nfs[$k]}; ef=$((sf + nf)); x=${xs[$k]}; hold=${holds[$k]}; start=${starts[$k]}
      vi=$(( ${#inputs[@]} / 2 ))
      inputs+=(-i "$f")
      chain="[${vi}:v:0]fps=${fps}"
      paint=$(opt paint "$copts")
      if [ -n "$paint" ]; then
        if ! [[ "$paint" =~ $RE_PAINT ]]; then echo "::error::$label: cut $((k + 1)): paint= is not <w>x<h>@<x>@<y>"; exit 1; fi
        pw=${BASH_REMATCH[1]}; ph=${BASH_REMATCH[2]}; px=${BASH_REMATCH[3]}; py=${BASH_REMATCH[4]}
        filter+="${chain},format=gbrp,split=3[p${k}b][p${k}l][p${k}r];"
        # the two columns just left of the window, and the two just right of it, each averaged to
        # one column and stretched over the window; the blend then goes from the one to the other
        filter+="[p${k}l]crop=w=2:h=${ph}:x='(${px})-2':y='${py}':exact=1,scale=1:${ph}:flags=area,scale=${pw}:${ph}:flags=neighbor[p${k}L];"
        filter+="[p${k}r]crop=w=2:h=${ph}:x='(${px})+${pw}':y='${py}':exact=1,scale=1:${ph}:flags=area,scale=${pw}:${ph}:flags=neighbor[p${k}R];"
        filter+="[p${k}L][p${k}R]blend=all_expr='A*(1-(X+0.5)/W)+B*(X+0.5)/W'[p${k}p];"
        filter+="[p${k}b][p${k}p]overlay=x='${px}':y='${py}':eval=frame:format=gbrp[p${k}o];"
        chain="[p${k}o]null"
      fi
      # fps again after setpts: setpts may leave the frame rate unknown, and a dissolve needs it
      chain+=",trim=start_frame=${sf}:end_frame=${ef},setpts=PTS-STARTPTS,fps=${fps}"
      if [ "$hold" != "0" ]; then chain+=",tpad=stop_mode=clone:stop_duration=${hold}"; fi
      crop=$(opt crop "$copts")
      if [ -n "$crop" ]; then
        if ! [[ "$crop" =~ $RE_CROP ]]; then echo "::error::$label: cut $((k + 1)): crop= is not <w>:<h>:<x>:<y>"; exit 1; fi
        chain+=",crop=${crop}"
      fi
      chain+=",scale=${w}:${h}:flags=lanczos,setsar=1"
      tone=$(opt tone "$copts")
      if [ -n "$tone" ]; then
        if ! [[ "$tone" =~ $RE_TONE ]]; then echo "::error::$label: cut $((k + 1)): tone= is not seven numbers"; exit 1; fi
        chain+=",lutrgb=r='clip(val*${BASH_REMATCH[1]}+(${BASH_REMATCH[4]}),0,255)':g='clip(val*${BASH_REMATCH[2]}+(${BASH_REMATCH[5]}),0,255)':b='clip(val*${BASH_REMATCH[3]}+(${BASH_REMATCH[6]}),0,255)',eq=saturation=${BASH_REMATCH[7]}"
      fi
      filter+="${chain},format=yuv420p[c${k}];"
      if [ "$k" -eq 0 ]; then
        cur="c0"
      elif [ "$x" = "0" ]; then
        filter+="[${cur}][c${k}]concat=n=2:v=1:a=0,fps=${fps}[j${k}];"
        cur="j${k}"
      else
        filter+="[${cur}][c${k}]xfade=transition=fade:duration=${x}:offset=${start}[j${k}];"
        cur="j${k}"
      fi

      sound=$(opt sound "$copts")
      vol=$(opt vol "$copts"); vol=${vol:-1}
      if ! [[ "$vol" =~ $RE_NUM ]]; then echo "::error::$label: cut $((k + 1)): vol= is not a number"; exit 1; fi
      if [ "$sound" != "off" ]; then
        if [ -z "$sound" ]; then
          ai=$vi
          as=$(awk -v n="$sf" -v r="$fps" 'BEGIN { printf "%.6f", n / r }')
        else
          [[ "$sound" =~ $RE_SOUND ]]
          f="${fileof[${BASH_REMATCH[1]}]}"
          as="${BASH_REMATCH[2]}"
          ai=$(( ${#inputs[@]} / 2 ))
          inputs+=(-i "$f")
        fi
        if [ -z "$(probe a:0 codec_name "$f")" ]; then
          echo "::error::$label: cut $((k + 1)): its clip has no sound (write sound=off)"; exit 1
        fi
        alen=$(awk -v n="$nf" -v r="$fps" 'BEGIN { printf "%.6f", n / r }')
        ae=$(awk -v a="$as" -v b="$alen" 'BEGIN { printf "%.6f", a + b }')
        # the sound fades in and out over the dissolves; at a plain cut, just enough not to click
        nextx="0"
        if [ "$k" -lt $((ncuts - 1)) ]; then nextx=${xs[$((k + 1))]}; elif [ "$hold" != "0" ]; then nextx="0.6"; fi
        fin=$(awk -v x="$x" 'BEGIN { printf "%.3f", (x > 0.04) ? x : 0.04 }')
        fout=$(awk -v x="$nextx" 'BEGIN { printf "%.3f", (x > 0.04) ? x : 0.04 }')
        fost=$(awk -v a="$alen" -v b="$fout" 'BEGIN { s = a - b; if (s < 0) s = 0; printf "%.3f", s }')
        ms=$(awk -v s="$start" 'BEGIN { printf "%d", s * 1000 + 0.5 }')
        filter+="[${ai}:a:0]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,atrim=start=${as}:end=${ae},asetpts=PTS-STARTPTS,volume=${vol},afade=t=in:st=0:d=${fin},afade=t=out:st=${fost}:d=${fout},adelay=${ms}|${ms}[s${k}];"
        alabels+="[s${k}]"
        nau=$((nau + 1))
      fi
    done

    # the whole picture: fades at both ends, a light film grain
    local post=""
    if [ -n "$ffadein" ]; then post+="fade=t=in:st=0:d=${ffadein},"; fi
    if [ -n "$ffadeout" ]; then
      post+="fade=t=out:st=$(awk -v t="$total" -v d="$ffadeout" 'BEGIN { printf "%.3f", t - d }'):d=${ffadeout},"
      # the sound goes out over the last second at most, so that a voice line still speaking
      # while the picture fades is not turned down with it
      tail=$(awk -v t="$total" -v d="$ffadeout" 'BEGIN { if (d > 1) d = 1; printf ",afade=t=out:st=%.3f:d=%.3f", t - d, d }')
    fi
    if [ -n "$fgrain" ]; then post+="noise=c0s=${fgrain}:c0f=t+u,"; fi
    filter+="[${cur}]${post}format=yuv420p[v];"

    # the cuts' own sound, each at its place, is the bed
    if [ "$nau" -eq 0 ]; then
      filter+="anullsrc=r=48000:cl=stereo,atrim=duration=${total}[bed];"
    elif [ "$nau" -eq 1 ]; then
      filter+="${alabels}apad=whole_dur=${total},atrim=duration=${total}[bed];"
    else
      filter+="${alabels}amix=inputs=${nau}:duration=longest:normalize=0,apad=whole_dur=${total},atrim=duration=${total}[bed];"
    fi
    lay_over
    quality=(-preset medium -crf 16 -maxrate 16M -bufsize 32M)
    echo "$label: edited: $ncuts cut(s), $nfile clip(s)"
  else
    # ---------------------------------------------------------------- parts joined whole
    local files=()
    for url in "${urls[@]}"; do
      i=$((i + 1))
      echo "::add-mask::$url"
      f="parts/${name}-part${i}.mp4"
      if ! fetch "$f" "$url"; then
        echo "::error::$label: part $i could not be downloaded"; exit 1
      fi
      files+=("$f")
    done
    if [ "$count" -eq 1 ] && [ "$nvoices" -eq 0 ] && [ -z "$music" ]; then
      cp "${files[0]}" "$out"
    else
      # every part takes the frame rate and the size of part 1, so the cut between them is clean
      local fps w h
      fps=$(probe v:0 r_frame_rate "${files[0]}")
      w=$(probe v:0 width "${files[0]}")
      h=$(probe v:0 height "${files[0]}")
      # where each part starts in the joined video, for the voice lines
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
      # the parts' own sound is the bed; the voice lines and the score are mixed over it
      filter+="concat=n=${count}:v=1:a=1[v][bed];"
      lay_over
    fi
  fi

  if [ -n "$filter" ]; then
    # -nostdin: without it ffmpeg reads the keyboard input, which here is the rest of the clip
    # list, and the episodes after the first one were lost (the first run, 2026-11-22).
    ffmpeg -nostdin -hide_banner -loglevel error -y "${inputs[@]}" -filter_complex "$filter" \
      -map "[v]" -map "[a]" \
      -c:v libx264 "${quality[@]}" -pix_fmt yuv420p \
      -c:a aac -b:a 320k -movflags +faststart "$out"
  fi
  if [ "$ncuts" -gt 0 ]; then
    # to check the cut without watching it: one small frame per second, twenty to a sheet, and
    # one full-size frame from the middle of each cut
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$out" \
      -vf "fps=1,scale=384:216,tile=5x4" -q:v 3 "out/${name}-frames-%d.jpg"
    local sel="" mid k2
    for k2 in "${!cuts[@]}"; do
      mid=$(awk -v s="${starts[$k2]}" -v d="${durs[$k2]}" -v r="$fps" 'BEGIN { printf "%d", (s + d / 2) * r }')
      sel+="${sel:++}eq(n,${mid})"
    done
    ffmpeg -nostdin -hide_banner -loglevel error -y -i "$out" \
      -vf "select='${sel}'" -fps_mode vfr -q:v 3 "out/${name}-cut-%02d.jpg"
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
