# metrics.sh: the upload queue and the VFS cache of one rclone mount (nixosModules.rclone-volumes) as node_exporter textfile series.
#
#   metrics.sh render VOLUME STATS_JSON QUEUE_JSON CORE_TEXT [OLDEST [FREE]]   print the series (files, or - for an empty input); pure, tested by metrics.test.sh
#   metrics.sh oldest PATHMETA QUEUE_JSON                      print the epoch of the oldest last write among the queued files (see oldest_write); pure, tested
#   metrics.sh follow VOLUME UNIT RC_SOCKET METRICS_ADDR OUT   write OUT once, then again on every line of UNIT's journal that names the VFS cache
#   metrics.sh down VOLUME OUT                                 write OUT with rclone_volume_up 0 (the mount has stopped)
#
# EVENTS, no timer: rclone logs a line (log level INFO) for every file it queues, uploads or fails to upload, and its cache cleaner logs
# "vfs cache: cleaned:" every --vfs-cache-poll-interval (1 min by default); each such line refreshes the file from the remote control (vfs/stats,
# vfs/queue on its unix socket) and rclone's own /metrics page (--metrics-addr). Series (label volume):
#   rclone_volume_up                          1 when the remote control answered, 0 when not or when the mount stopped
#   rclone_volume_upload_queue_bytes          bytes of the files not yet uploaded (queued and uploading)
#   rclone_volume_uploads_queued              files waiting for an upload slot or for their write-back delay
#   rclone_volume_uploads_in_progress         files being uploaded (at most --transfers)
#   rclone_volume_upload_max_tries            the most tries of any queued file (rclone restarts a failed upload from byte 0)
#   rclone_volume_cache_bytes                 bytes the VFS cache holds (clean and dirty)
#   rclone_volume_cache_files                 files the VFS cache holds
#   rclone_volume_cache_errored_files         files rclone could not write back
#   rclone_volume_cache_out_of_space          1 while rclone finds the cache disk full
#   rclone_volume_cache_free_bytes            free bytes of the file system that holds the cache (rclone reports 1 PiB free to a writer, so a recording
#                                             cannot see its disk fill; this is the one number that can)
#   rclone_volume_upload_oldest_modified_timestamp_seconds
#                                             when the queued file that has waited longest was last written (0: nothing waits; absent: a queued file's
#                                             cache record could not be read). A recording is last written when it stops, so now minus this is how long
#                                             the oldest finished recording has waited for its upload, whatever the uplink
#   rclone_volume_stats_timestamp_seconds     when the file was written (stale = no event reached the writer)
#   rclone_*                                  rclone's own core counters (bytes_transferred_total, errors_total, ...), with the label volume added
set -uo pipefail

render() {
  local vol=$1 stats=$2 queue=$3 core=$4 oldest=${5:--} free=${6:--} now
  now=$(date +%s)
  [[ $oldest =~ ^[0-9]+$ ]] || oldest=-1
  [[ $free =~ ^[0-9]+$ ]] || free=-1
  [ "$stats" = - ] && stats=/dev/null
  [ "$queue" = - ] && queue=/dev/null
  [ "$core" = - ] && core=/dev/null
  jq -rn --arg v "$vol" --argjson now "$now" --argjson oldest "$oldest" --argjson free "$free" --slurpfile s "$stats" --slurpfile q "$queue" '
    def line(n; val): "\(n){volume=\"\($v)\"} \(val)";
    ($s[0].diskCache // null) as $d
    | ([ $q[0].queue[]?.size ] | add // 0) as $qb
    | ([ $q[0].queue[]?.tries ] | max // 0) as $qt
    | [ "# HELP rclone_volume_up 1 when the rclone remote control of the volume answered, 0 when not or when the mount stopped.",
        "# TYPE rclone_volume_up gauge",
        line("rclone_volume_up"; if $d == null then 0 else 1 end) ]
      + (if $d == null then [] else [
        "# HELP rclone_volume_upload_queue_bytes Bytes of the files of the volume not yet uploaded (queued and uploading).",
        "# TYPE rclone_volume_upload_queue_bytes gauge",
        line("rclone_volume_upload_queue_bytes"; $qb),
        "# HELP rclone_volume_uploads_queued Files of the volume waiting for an upload.",
        "# TYPE rclone_volume_uploads_queued gauge",
        line("rclone_volume_uploads_queued"; $d.uploadsQueued // 0),
        "# HELP rclone_volume_uploads_in_progress Files of the volume being uploaded.",
        "# TYPE rclone_volume_uploads_in_progress gauge",
        line("rclone_volume_uploads_in_progress"; $d.uploadsInProgress // 0),
        "# HELP rclone_volume_upload_max_tries The most upload tries of any queued file of the volume.",
        "# TYPE rclone_volume_upload_max_tries gauge",
        line("rclone_volume_upload_max_tries"; $qt),
        "# HELP rclone_volume_cache_bytes Bytes held by the VFS cache of the volume (clean and not yet uploaded).",
        "# TYPE rclone_volume_cache_bytes gauge",
        line("rclone_volume_cache_bytes"; $d.bytesUsed // 0),
        "# HELP rclone_volume_cache_files Files held by the VFS cache of the volume.",
        "# TYPE rclone_volume_cache_files gauge",
        line("rclone_volume_cache_files"; $d.files // 0),
        "# HELP rclone_volume_cache_errored_files Files of the volume rclone could not write back.",
        "# TYPE rclone_volume_cache_errored_files gauge",
        line("rclone_volume_cache_errored_files"; $d.erroredFiles // 0),
        "# HELP rclone_volume_cache_out_of_space 1 while rclone finds the cache disk of the volume full.",
        "# TYPE rclone_volume_cache_out_of_space gauge",
        line("rclone_volume_cache_out_of_space"; if $d.outOfSpace then 1 else 0 end) ]
        + (if $free < 0 then [] else [
        "# HELP rclone_volume_cache_free_bytes Free bytes of the file system that holds the VFS cache of the volume.",
        "# TYPE rclone_volume_cache_free_bytes gauge",
        line("rclone_volume_cache_free_bytes"; $free) ] end)
        + (if $oldest < 0 then [] else [
        "# HELP rclone_volume_upload_oldest_modified_timestamp_seconds When the queued file of the volume that has waited longest was last written (0: no file waits).",
        "# TYPE rclone_volume_upload_oldest_modified_timestamp_seconds gauge",
        line("rclone_volume_upload_oldest_modified_timestamp_seconds"; $oldest) ] end) end)
      + [ "# HELP rclone_volume_stats_timestamp_seconds When the series of the volume were written.",
          "# TYPE rclone_volume_stats_timestamp_seconds gauge",
          line("rclone_volume_stats_timestamp_seconds"; $now) ]
    | .[]' || return 1
  # rclone's own core counters: only the rclone_ families (its go_ and process_ families would collide with node_exporter's own), with the label volume
  awk -v v="$vol" '
    /^# (HELP|TYPE) rclone_/ { print; next }
    /^rclone_[a-zA-Z0-9_]*[{ ]/ {
      if (index($0, "{") && index($0, "{") < index($0, " ")) { sub(/\{/, "{volume=\"" v "\","); sub(/,\}/, "}") }
      else { sub(/ /, "{volume=\"" v "\"} ") }
      print
    }' "$core"
}

write() { # VOLUME OUT, the series on stdin: replace the file whole (the exporter never reads half a file)
  local out=$2
  cat > "$out.new" && mv -f "$out.new" "$out"
}

# The last write of the queued file that has waited longest, as epoch seconds: the item records of the VFS cache (pathMeta of vfs/stats, one JSON file
# per cached file, named like the file) hold ModTime, which rclone sets at every write (vfs/vfscache/item.go _dirty). 0 when the queue is empty, empty
# output when a queued file's record cannot be read (an unknown age is not reported as no age).
oldest_write() { # PATHMETA QUEUE_JSON
  local meta=$1 queue=$2 name stamp t best=0 n=0
  while IFS= read -r name; do
    n=$((n + 1))
    [ -n "$meta" ] && [ -f "$meta/$name" ] || continue
    stamp=$(jq -r '.ModTime // empty' "$meta/$name" 2>/dev/null) || continue
    t=$(date -d "$stamp" +%s 2>/dev/null) || continue
    if [ "$best" = 0 ] || [ "$t" -lt "$best" ]; then best=$t; fi
  done < <(jq -r '.queue[]?.name' "$queue" 2>/dev/null)
  if [ "$n" = 0 ]; then echo 0; elif [ "$best" != 0 ]; then echo "$best"; fi
}

refresh() { # VOLUME RC_SOCKET METRICS_ADDR OUT
  local vol=$1 sock=$2 addr=$3 out=$4 tmp ok=1 meta cache oldest free
  tmp=$(mktemp -d) || return 1
  curl -fsS --max-time 10 --unix-socket "$sock" -H 'Content-Type: application/json' -d '{}' http://rclone/vfs/stats > "$tmp/stats" 2>/dev/null || ok=0
  curl -fsS --max-time 10 --unix-socket "$sock" -H 'Content-Type: application/json' -d '{}' http://rclone/vfs/queue > "$tmp/queue" 2>/dev/null || ok=0
  curl -fsS --max-time 10 "http://$addr/metrics" > "$tmp/core" 2>/dev/null || : > "$tmp/core"
  if [ "$ok" = 1 ]; then
    meta=$(jq -r '.diskCache.pathMeta // empty' "$tmp/stats" 2>/dev/null)
    cache=$(jq -r '.diskCache.path // empty' "$tmp/stats" 2>/dev/null)
    oldest=$(oldest_write "$meta" "$tmp/queue")
    free=
    [ -n "$cache" ] && free=$(df -B1 --output=avail -- "$cache" 2>/dev/null | tail -n 1 | tr -d ' ')
    render "$vol" "$tmp/stats" "$tmp/queue" "$tmp/core" "${oldest:--}" "${free:--}" | write "$vol" "$out"
  else render "$vol" - - - | write "$vol" "$out"; fi
  rm -rf "$tmp"
}

case ${1:-} in
  render) shift; render "$@" ;;
  oldest) shift; oldest_write "$@" ;;
  down) render "$2" - - - | write "$2" "$3" ;;
  follow)
    vol=$2 unit=$3 sock=$4 addr=$5 out=$6
    refresh "$vol" "$sock" "$addr" "$out"
    # -n 0: only new lines; the loop ends when journalctl does (the unit then restarts with the mount, BindsTo)
    "${JOURNALCTL:-journalctl}" -f -n 0 -o cat -u "$unit" | while IFS= read -r line; do
      case $line in *"vfs cache"*) refresh "$vol" "$sock" "$addr" "$out" ;; esac
    done
    ;;
  *) echo "usage: metrics.sh render|oldest|follow|down ..." >&2; exit 64 ;;
esac
