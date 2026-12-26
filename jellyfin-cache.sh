#!/bin/bash
# License: MIT - Copyright (c) 2026 liponcio
set -euo pipefail

exec 9>/tmp/jellyfin_cache.lock
flock -n 9 || exit 0

START_TS="${EPOCHREALTIME:-$SECONDS}"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# --- General ---
SILENT=false                # true = suppress logs, false = print logs

# --- Jellyfin connection ---
JELLYFIN_URL="http://YOUR_JELLYFIN_IP:JELLYFIN_PORT"
JELLYFIN_API="YOUR_JELLYFIN_API_KEY"

# --- Paths ---
ARRAY_ROOT="/mnt/user0"             # Array root (bypassing cache)
CACHE_POOL_MOUNT="/mnt/appdata_pool" # Cache pool mount point
CACHE_PATH="jellyfin_cache"         # Folder name inside CACHE_POOL_MOUNT

# --- Cache limits & rules ---
MIN_FREE_GB=50              # Minimum free space to keep on the pool (in GB)
PREFETCH_EPISODES=2         # Upcoming episodes to prefetch for series
MAX_INACTIVE_DAYS=20        # Days of inactivity before ignoring a user
LATEST_MAX_AGE_DAYS=10      # Maximum age (days) for Latest items
DEFAULT_LIBRARY_LIMIT=3     # Helper default for LIBRARY_CONFIG below

# --- Users to ignore ---
# Space-separated (NO commas). Leave empty as () to ignore no users.
# Example: IGNORED_USERS=("root" "guest")
IGNORED_USERS=("root")

# --- Path mappings ---
# Format: "container_prefix|host_relative_prefix" (NO trailing slashes needed)
PATH_MAPPINGS=(
  "/data/tvshows|data/media/tv"
  "/data/movies|data/media/movies"
)

# --- Libraries to check for Latest items ---
# Format: ["Exact Jellyfin Name"]="limit|priority" (priority: 1 to 3)
# Case-sensitive and accent-sensitive.
# MUST keep 'declare -A'. To disable Latest items: declare -A LIBRARY_CONFIG=()
declare -A LIBRARY_CONFIG=(
  ["Series"]="${DEFAULT_LIBRARY_LIMIT}|1"
  ["Movies"]="${DEFAULT_LIBRARY_LIMIT}|1"
)

# ---------------------------------------------------------------------------
# END Configuration
# Do not edit below this line
# ---------------------------------------------------------------------------

# Normalize paths/URL to avoid double slashes if a user adds leading/trailing "/"
CACHE_POOL_MOUNT="${CACHE_POOL_MOUNT%/}"
CACHE_PATH="${CACHE_PATH#/}"
CACHE_PATH="${CACHE_PATH%/}"
ARRAY_ROOT="${ARRAY_ROOT%/}"
JELLYFIN_URL="${JELLYFIN_URL%/}"

if [[ -z "$CACHE_POOL_MOUNT" || -z "$CACHE_PATH" ]]; then
  echo "ERROR: CACHE_POOL_MOUNT and CACHE_PATH cannot be empty." >&2
  exit 1
fi

CACHE_ROOT="${CACHE_POOL_MOUNT}/${CACHE_PATH}"
if [[ "$CACHE_ROOT" == "/" || "$CACHE_ROOT" == "$ARRAY_ROOT" ]]; then
  echo "ERROR: Invalid CACHE_ROOT (${CACHE_ROOT})." >&2
  exit 1
fi

AUTH_HEADER="Authorization: MediaBrowser Client=\"CacheScript\", Device=\"Unraid\", DeviceId=\"unraid-cache\", Version=\"1.0\", Token=\"${JELLYFIN_API}\""
MIN_FREE_BYTES=$(( MIN_FREE_GB * 1024 * 1024 * 1024 ))

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log() {
  if [[ "$SILENT" == "true" ]]; then
    return 0
  fi
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

check_dependencies() {
  local missing=()
  local cmd
  for cmd in curl jq flock df stat date find sort cp mv rm mkdir awk ionice; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    echo "ERROR: Missing required commands: ${missing[*]}" >&2
    exit 1
  fi
}

api_get() {
  local endpoint="$1"
  curl -sfS --max-time 20 \
    -H "$AUTH_HEADER" \
    -H "Accept: application/json" \
    "${JELLYFIN_URL}${endpoint}"
}

free_space_bytes() {
  local target="$CACHE_ROOT"
  [[ -e "$target" ]] || target="$(dirname -- "$target")"
  df -B1 --output=avail -- "$target" | tail -n 1 | tr -d ' '
}

to_rel_path() {
  local container_path="$1"
  [[ -z "$container_path" ]] && return 1
  local mapping c_prefix h_rel c_norm rel
  for mapping in "${PATH_MAPPINGS[@]}"; do
    c_prefix="${mapping%%|*}"
    h_rel="${mapping#*|}"
    h_rel="${h_rel#/}"
    h_rel="${h_rel%/}"
    c_norm="${c_prefix%/}"
    if [[ "$container_path" == "$c_norm" || "$container_path" == "${c_norm}/"* ]]; then
      rel="${container_path#"$c_norm"}"
      rel="${rel#/}"
      printf '%s/%s' "$h_rel" "$rel"
      return 0
    fi
  done
  return 1
}

# jq snippet to safely convert ISO-8601 timestamps (including fractional seconds) to epoch seconds
JQ_PARSE_TS='
  def to_epoch:
    if . == null or . == "" then 0
    else
      (gsub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | try fromdateiso8601 catch 0)
    end;
'

# Target metadata associative arrays
declare -A TARGET_PRIO=()
declare -A TARGET_TS=()
declare -A TARGET_SIZE=()
declare -A ACTIVE_SESSIONS=()
declare -A IGNORED_USER_IDS=()
declare -A SEEN_LATEST_LIBS=()
declare -A SERIES_CACHE=()

record_item() {
  local rel="$1"
  local prio="$2"
  local ts="${3:-0}"
  local size="${4:-0}"
  [[ -z "$rel" ]] && return 0
  if [[ -z "${TARGET_PRIO[$rel]+x}" ]]; then
    TARGET_PRIO["$rel"]="$prio"
    TARGET_TS["$rel"]="$ts"
    TARGET_SIZE["$rel"]="$size"
  else
    if (( prio < TARGET_PRIO["$rel"] )); then
      TARGET_PRIO["$rel"]="$prio"
    fi
    if (( ts > TARGET_TS["$rel"] )); then
      TARGET_TS["$rel"]="$ts"
    fi
    if (( size > ${TARGET_SIZE[$rel]:-0} )); then
      TARGET_SIZE["$rel"]="$size"
    fi
  fi
}

# Extract video path (with API size) + external subtitle paths from a Jellyfin item JSON
# Optional 4th arg "1" also records paths in ACTIVE_SESSIONS
add_item_with_subtitles() {
  local item_json="$1"
  local prio="$2"
  local ts="$3"
  local mark_session="${4:-0}"

  local entry p sz rel
  while IFS= read -r -d '' entry; do
    p="${entry%$'\t'*}"
    sz="${entry##*$'\t'}"
    if [[ -z "$sz" || ! "$sz" =~ ^[0-9]+$ ]]; then
      sz=0
    fi
    if rel="$(to_rel_path "$p")"; then
      record_item "$rel" "$prio" "$ts" "$sz"
      if [[ "$mark_session" == "1" ]]; then
        ACTIVE_SESSIONS["$rel"]=1
      fi
    fi
  done < <(
    printf '%s' "$item_json" | jq -j '
      (.Path // "") as $item_path
      | [
          (
            if $item_path != "" then
              {
                path: $item_path,
                size: (
                  ((.MediaSources // []) | map(select(.Path == $item_path and (.Size // 0) > 0)) | .[0].Size)
                  // (.MediaSources[0]?.Size // 0)
                )
              }
            else empty end
          ),
          (
            ((.MediaStreams // []) + ([.MediaSources[]?.MediaStreams[]?] // []))[]
            | select(.Type == "Subtitle" and .IsExternal == true and (.Path // "") != "")
            | { path: .Path, size: 0 }
          )
        ]
      | group_by(.path)
      | map({ path: .[0].path, size: (map(.size // 0) | max) })[]
      | (.path + "\t" + (.size | tostring) + "\u0000")
    '
  )
}

add_prefetch_episodes() {
  local series_id="$1"
  local current_item_id="$2"
  local uid="$3"
  local prio="$4"

  if [[ -z "${SERIES_CACHE[$series_id]+x}" ]]; then
    local eps_raw
    if eps_raw="$(api_get "/Shows/${series_id}/Episodes?UserId=${uid}&Fields=Path,DateCreated,MediaSources")"; then
      SERIES_CACHE["$series_id"]="$(
        printf '%s' "$eps_raw" | jq -c '
          (.Items // []) | sort_by((.ParentIndexNumber // 0), (.IndexNumber // 0))
        '
      )"
    else
      log "Error fetching episodes for series ${series_id}"
      SERIES_CACHE["$series_id"]="[]"
    fi
  fi

  local nxt_json nxt_ts
  while IFS= read -r -d '' nxt_json; do
    nxt_ts="$(printf '%s' "$nxt_json" | jq -r "${JQ_PARSE_TS} (.DateCreated | to_epoch)")"
    add_item_with_subtitles "$nxt_json" "$prio" "$nxt_ts"
  done < <(
    printf '%s' "${SERIES_CACHE[$series_id]}" | jq -j --arg cid "$current_item_id" --argjson n "$PREFETCH_EPISODES" '
      . as $eps
      | ($eps | map(.Id) | index($cid)) as $idx
      | if $idx != null then $eps[($idx + 1):($idx + 1 + $n)][] | (@json + "\u0000") else empty end
    '
  )
}

cleanup_empty_dirs() {
  local root_dir="$1"
  [[ -d "$root_dir" ]] || return 0
  find "$root_dir" -mindepth 1 -type d -empty -delete 2>/dev/null || true
}

free_space_for() {
  local needed_bytes="$1"
  local current_prio="$2"

  local avail
  avail="$(free_space_bytes)"
  if (( avail - needed_bytes >= MIN_FREE_BYTES )); then
    return 0
  fi

  # Scan and sort deletion candidates once (lowest priority / highest number first, then largest size)
  local candidates=()
  local top cache_dir f rel prio fsize entry
  while IFS= read -r -d '' entry; do
    candidates+=("$entry")
  done < <(
    for top in "${MAPPED_ROOTS[@]}"; do
      cache_dir="${CACHE_ROOT}/${top}"
      [[ -d "$cache_dir" ]] || continue
      while IFS= read -r -d '' f; do
        [[ "$f" == *.tmp ]] && continue
        rel="${f#"${CACHE_ROOT}/"}"
        if [[ -n "${ACTIVE_SESSIONS[$rel]+x}" ]]; then
          continue
        fi
        prio="${TARGET_PRIO[$rel]:-3}"
        if (( prio > current_prio )); then
          fsize="$(stat -c%s -- "$f" 2>/dev/null || echo 0)"
          printf '%d\t%d\t%s\t%s\0' "$prio" "$fsize" "$f" "$rel"
        fi
      done < <(find "$cache_dir" -type f -print0)
    done | sort -z -t$'\t' -k1,1nr -k2,2nr
  )

  local c_prio c_size c_file c_rel size_gb
  for entry in "${candidates[@]}"; do
    c_prio="${entry%%$'\t'*}"
    entry="${entry#*$'\t'}"
    c_size="${entry%%$'\t'*}"
    entry="${entry#*$'\t'}"
    c_file="${entry%%$'\t'*}"
    c_rel="${entry#*$'\t'}"

    size_gb="$(awk -v b="$c_size" 'BEGIN { printf "%.2f", b / 1073741824 }')"
    log "Freeing space (Prio ${c_prio}): ${c_rel} (${size_gb} GB)"
    rm -f -- "$c_file"
    avail="$(free_space_bytes)"
    if (( avail - needed_bytes >= MIN_FREE_BYTES )); then
      return 0
    fi
  done

  return 1
}

# ---------------------------------------------------------------------------
# Init
# ---------------------------------------------------------------------------
check_dependencies
log "Starting Jellyfin cache sync (cache: ${CACHE_ROOT}, min free: ${MIN_FREE_GB} GB)"
mkdir -p -- "$CACHE_ROOT"

NOW_EPOCH="$(date -u +%s)"
USER_CUTOFF=$(( NOW_EPOCH - MAX_INACTIVE_DAYS * 86400 ))
LATEST_CUTOFF=$(( NOW_EPOCH - LATEST_MAX_AGE_DAYS * 86400 ))

# Build lowercase lookup set for ignored users (safe for empty array or blank entries)
declare -A IGNORED_USERS_LOWER=()
for u in "${IGNORED_USERS[@]}"; do
  u_trim="$(printf '%s' "$u" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [[ -n "$u_trim" ]]; then
    IGNORED_USERS_LOWER["${u_trim,,}"]=1
  fi
done

# Build unique mapped root directories (e.g. "data")
declare -A MAPPED_ROOTS_SET=()
for mapping in "${PATH_MAPPINGS[@]}"; do
  h_rel="${mapping#*|}"
  h_rel="${h_rel#/}"
  h_rel="${h_rel%/}"
  top="${h_rel%%/*}"
  if [[ -n "$top" ]]; then
    MAPPED_ROOTS_SET["$top"]=1
  fi
done
MAPPED_ROOTS=()
for top in "${!MAPPED_ROOTS_SET[@]}"; do
  MAPPED_ROOTS+=("$top")
done

# ---------------------------------------------------------------------------
# 1. Active users
# ---------------------------------------------------------------------------
log "Step 1/6: Fetching Jellyfin users..."
ALL_USERS_JSON="$(api_get "/Users")"
ACTIVE_USER_IDS=()
ACTIVE_USER_NAMES=()
SKIPPED_USERS=0

while IFS= read -r -d '' u_json; do
  {
    IFS= read -r -d '' uid
    IFS= read -r -d '' uname
    IFS= read -r -d '' last_ts
  } < <(
    printf '%s' "$u_json" | jq -j "${JQ_PARSE_TS} (.Id // \"\") + \"\u0000\" + (.Name // \"\") + \"\u0000\" + (((.LastActivityDate // .LastLoginDate) | to_epoch) | tostring) + \"\u0000\""
  )

  uname_trim="$(printf '%s' "$uname" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  uname_lower="${uname_trim,,}"

  if [[ -n "$uname_lower" && -n "${IGNORED_USERS_LOWER[$uname_lower]+x}" ]]; then
    if [[ -n "$uid" ]]; then
      IGNORED_USER_IDS["$uid"]=1
    fi
    SKIPPED_USERS=$(( SKIPPED_USERS + 1 ))
    continue
  fi

  if (( last_ts == 0 || last_ts < USER_CUTOFF )); then
    SKIPPED_USERS=$(( SKIPPED_USERS + 1 ))
    continue
  fi

  ACTIVE_USER_IDS+=("$uid")
  ACTIVE_USER_NAMES+=("${uname:-${uid:-?}}")
done < <(printf '%s' "$ALL_USERS_JSON" | jq -j '.[] | (@json + "\u0000")')

JOINED_NAMES="$(IFS=', '; echo "${ACTIVE_USER_NAMES[*]:-}")"
log "Active users in the last ${MAX_INACTIVE_DAYS} days: ${#ACTIVE_USER_IDS[@]} {${JOINED_NAMES}} | Ignored: ${SKIPPED_USERS}"

# ---------------------------------------------------------------------------
# 2. Active sessions (Priority 0)
# ---------------------------------------------------------------------------
log "Step 2/6: Checking active playback sessions..."
if SESSIONS_JSON="$(api_get "/Sessions")"; then
  while IFS= read -r -d '' s_json; do
    {
      IFS= read -r -d '' s_uid
      IFS= read -r -d '' s_uname
      IFS= read -r -d '' np_path
      IFS= read -r -d '' np_json
    } < <(
      printf '%s' "$s_json" | jq -j '(.UserId // .User.Id // "") + "\u0000" + (.UserName // "") + "\u0000" + (.NowPlayingItem?.Path // "") + "\u0000" + (if .NowPlayingItem != null then (.NowPlayingItem | @json) else "" end) + "\u0000"'
    )

    s_uname_lower="$(printf '%s' "$s_uname" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | tr '[:upper:]' '[:lower:]')"
    if [[ -n "$s_uid" && -n "${IGNORED_USER_IDS[$s_uid]+x}" ]] || \
       [[ -n "$s_uname_lower" && -n "${IGNORED_USERS_LOWER[$s_uname_lower]+x}" ]]; then
      continue
    fi
    if [[ -n "$np_json" && -n "$np_path" ]]; then
      log "Active session item (Prio 0): ${np_path}"
      add_item_with_subtitles "$np_json" 0 "$NOW_EPOCH" 1
    fi
  done < <(printf '%s' "$SESSIONS_JSON" | jq -j '.[] | (@json + "\u0000")')
  log "Protected active session files: ${#ACTIVE_SESSIONS[@]}"
else
  log "Warning reading /Sessions"
fi

# ---------------------------------------------------------------------------
# 3. Resume, NextUp, Favorites, Latest per active user
# ---------------------------------------------------------------------------
log "Step 3/6: Collecting user items and Latest from ${#LIBRARY_CONFIG[@]} libraries..."
for i in "${!ACTIVE_USER_IDS[@]}"; do
  uid="${ACTIVE_USER_IDS[$i]}"
  uname="${ACTIVE_USER_NAMES[$i]}"
  log "Processing user: ${uname}"

  # Resume & NextUp (Priority 1)
  for ep in \
    "/Users/${uid}/Items/Resume?Fields=Path,DateCreated,MediaSources" \
    "/Shows/NextUp?UserId=${uid}&Fields=Path,DateCreated,MediaSources"; do
    if ep_json="$(api_get "$ep")"; then
      ep_count="$(printf '%s' "$ep_json" | jq '(.Items // []) | length')"
      ep_label="Resume"
      if [[ "$ep" == *"/NextUp"* ]]; then
        ep_label="NextUp"
      fi
      log "Checking ${ep_count} assets for ${ep_label}"

      while IFS= read -r -d '' item_json; do
        {
          IFS= read -r -d '' ts
          IFS= read -r -d '' itype
          IFS= read -r -d '' sid
          IFS= read -r -d '' iid
        } < <(
          printf '%s' "$item_json" | jq -j "${JQ_PARSE_TS} ((.DateCreated | to_epoch) | tostring) + \"\u0000\" + (.Type // \"\") + \"\u0000\" + (.SeriesId // \"\") + \"\u0000\" + (.Id // \"\") + \"\u0000\""
        )
        add_item_with_subtitles "$item_json" 1 "$ts"
        if [[ "$itype" == "Episode" && -n "$sid" ]]; then
          add_prefetch_episodes "$sid" "$iid" "$uid" 1
        fi
      done < <(printf '%s' "$ep_json" | jq -j '(.Items // [])[] | (@json + "\u0000")')
    else
      log "Error reading ${ep}"
    fi
  done

  # Favorites (Priority 1)
  if fav_json="$(api_get "/Users/${uid}/Items?IsFavorite=true&Recursive=true&IncludeItemTypes=Movie,Episode&Fields=Path,DateCreated,MediaSources")"; then
    fav_count="$(printf '%s' "$fav_json" | jq '(.Items // []) | length')"
    log "Checking ${fav_count} assets for Favorites"

    while IFS= read -r -d '' item_json; do
      ts="$(printf '%s' "$item_json" | jq -r "${JQ_PARSE_TS} (.DateCreated | to_epoch)")"
      add_item_with_subtitles "$item_json" 1 "$ts"
    done < <(printf '%s' "$fav_json" | jq -j '(.Items // [])[] | (@json + "\u0000")')
  else
    log "Error reading favorites for ${uid}"
  fi

  # Latest per configured library
  if (( ${#LIBRARY_CONFIG[@]} > 0 )); then
    if views_json="$(api_get "/Users/${uid}/Views")"; then
      while IFS= read -r -d '' v_json; do
        {
          IFS= read -r -d '' lib_name
          IFS= read -r -d '' lib_id
        } < <(
          printf '%s' "$v_json" | jq -j '(.Name // "") + "\u0000" + (.Id // "") + "\u0000"'
        )
        [[ -z "$lib_name" || -z "${LIBRARY_CONFIG[$lib_name]+x}" ]] && continue
        [[ -z "$lib_id" || -n "${SEEN_LATEST_LIBS[$lib_id]+x}" ]] && continue
        SEEN_LATEST_LIBS["$lib_id"]=1

        cfg="${LIBRARY_CONFIG[$lib_name]}"
        lib_limit="${cfg%%|*}"
        lib_prio="${cfg#*|}"
        fetch_limit=$(( lib_limit * 3 ))

        if latest_json="$(api_get "/Users/${uid}/Items/Latest?ParentId=${lib_id}&Limit=${fetch_limit}&IncludeItemTypes=Movie,Episode&Fields=Path,DateCreated,MediaSources")"; then
          recent_items="$(
            printf '%s' "$latest_json" | jq -c --argjson cutoff "$LATEST_CUTOFF" --argjson lim "$lib_limit" "
              ${JQ_PARSE_TS}
              if type == \"array\" then
                map(. + {_ts: (.DateCreated | to_epoch)})
                | map(select(._ts >= \$cutoff))
                | sort_by(-._ts)
                | .[:\$lim]
                | map(del(._ts))
              else [] end
            "
          )"
          recent_count="$(printf '%s' "$recent_items" | jq 'length')"
          log "Checking ${recent_count} assets for ${lib_name}"

          while IFS= read -r -d '' item_json; do
            {
              IFS= read -r -d '' ts
              IFS= read -r -d '' itype
              IFS= read -r -d '' sid
              IFS= read -r -d '' iid
            } < <(
              printf '%s' "$item_json" | jq -j "${JQ_PARSE_TS} ((.DateCreated | to_epoch) | tostring) + \"\u0000\" + (.Type // \"\") + \"\u0000\" + (.SeriesId // \"\") + \"\u0000\" + (.Id // \"\") + \"\u0000\""
            )
            add_item_with_subtitles "$item_json" "$lib_prio" "$ts"
            if [[ "$itype" == "Episode" && -n "$sid" ]]; then
              add_prefetch_episodes "$sid" "$iid" "$uid" "$lib_prio"
            fi
          done < <(printf '%s' "$recent_items" | jq -j '.[] | (@json + "\u0000")')
        fi
      done < <(printf '%s' "$views_json" | jq -j '(.Items // [])[] | (@json + "\u0000")')
    else
      log "Error reading Latest for ${uid}"
    fi
  fi
done

log "Total active files (videos + subtitles): ${#TARGET_PRIO[@]}"

# ---------------------------------------------------------------------------
# 4. Remove stale and temporary files from cache
# ---------------------------------------------------------------------------
log "Step 4/6: Cleaning stale and temporary files from cache..."
DELETED_COUNT=0
for top in "${MAPPED_ROOTS[@]}"; do
  cache_dir="${CACHE_ROOT}/${top}"
  [[ -d "$cache_dir" ]] || continue
  while IFS= read -r -d '' f; do
    if [[ "$f" == *.tmp ]]; then
      log "Deleting temp file: ${f#"${CACHE_ROOT}/"}"
      rm -f -- "$f"
      DELETED_COUNT=$(( DELETED_COUNT + 1 ))
      continue
    fi
    rel="${f#"${CACHE_ROOT}/"}"
    if [[ -z "${TARGET_PRIO[$rel]+x}" && -z "${ACTIVE_SESSIONS[$rel]+x}" ]]; then
      log "Deleting from cache (inactive): ${rel}"
      rm -f -- "$f"
      DELETED_COUNT=$(( DELETED_COUNT + 1 ))
    fi
  done < <(find "$cache_dir" -type f -print0)
  cleanup_empty_dirs "$cache_dir"
done
log "Cleanup done (removed files: ${DELETED_COUNT})"

# ---------------------------------------------------------------------------
# 5. Copy missing files ordered by (priority ASC, created_ts DESC, rel ASC)
# ---------------------------------------------------------------------------
log "Step 5/6: Checking and copying missing files to cache..."
COPIED_COUNT=0
SKIPPED_SPACE_COUNT=0
if (( ${#TARGET_PRIO[@]} > 0 )); then
  while IFS= read -r -d '' entry; do
    # Strip sort prefix: "prio\tneg_ts\trel"
    prio="${entry%%$'\t'*}"
    rest="${entry#*$'\t'}"
    rel="${rest#*$'\t'}"

    src="${ARRAY_ROOT}/${rel}"
    dst="${CACHE_ROOT}/${rel}"

    # Check destination (SSD) first to avoid touching HDDs for cached files
    if [[ ! -e "$dst" ]]; then
      api_bytes="${TARGET_SIZE[$rel]:-0}"
      if (( api_bytes > 0 )); then
        src_gb="$(awk -v b="$api_bytes" 'BEGIN { printf "%.2f", b / 1073741824 }')"
        if ! free_space_for "$api_bytes" "$prio"; then
          log "Skipping [Prio ${prio}] ${rel} (${src_gb} GB) - insufficient space to keep ${MIN_FREE_GB} GB free."
          SKIPPED_SPACE_COUNT=$(( SKIPPED_SPACE_COUNT + 1 ))
          continue
        fi
      fi

      if [[ -f "$src" ]]; then
        src_bytes="$api_bytes"
        if (( src_bytes == 0 )); then
          src_bytes="$(stat -c%s -- "$src")"
          src_gb="$(awk -v b="$src_bytes" 'BEGIN { printf "%.2f", b / 1073741824 }')"
          if ! free_space_for "$src_bytes" "$prio"; then
            log "Skipping [Prio ${prio}] ${rel} (${src_gb} GB) - insufficient space to keep ${MIN_FREE_GB} GB free."
            SKIPPED_SPACE_COUNT=$(( SKIPPED_SPACE_COUNT + 1 ))
            continue
          fi
        fi
        mkdir -p -- "$(dirname -- "$dst")"
        tmp_dst="${dst}.tmp"
        log "Copying [Prio ${prio}] (${src_gb} GB): ${rel}"
        ionice -c 3 cp -p -- "$src" "$tmp_dst"
        mv -f -- "$tmp_dst" "$dst"
        COPIED_COUNT=$(( COPIED_COUNT + 1 ))
      fi
    fi
  done < <(
    for rel in "${!TARGET_PRIO[@]}"; do
      p="${TARGET_PRIO[$rel]}"
      t="${TARGET_TS[$rel]}"
      printf '%d\t%d\t%s\0' "$p" "$(( -t ))" "$rel"
    done | sort -z -t$'\t' -k1,1n -k2,2n -k3,3
  )
fi
log "Copy phase done (copied: ${COPIED_COUNT}, skipped for space: ${SKIPPED_SPACE_COUNT})"

# ---------------------------------------------------------------------------
# 6. Final empty directory cleanup & elapsed time
# ---------------------------------------------------------------------------
log "Step 6/6: Final empty directory cleanup..."
for top in "${MAPPED_ROOTS[@]}"; do
  cleanup_empty_dirs "${CACHE_ROOT}/${top}"
done

END_TS="${EPOCHREALTIME:-$SECONDS}"
DURATION_STR="$(awk -v s="$START_TS" -v e="$END_TS" '
  BEGIN {
    elapsed = e - s
    if (elapsed >= 60) {
      mins = int(elapsed / 60)
      secs = int(elapsed % 60)
      printf "%d min %d s", mins, secs
    } else {
      printf "%.1f s", elapsed
    }
  }
')"
log "Completed in ${DURATION_STR}."