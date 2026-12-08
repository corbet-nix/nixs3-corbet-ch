#!/usr/bin/env bash
# metrics.test.sh: the pure half of metrics.sh (render) against recorded shapes of rclone 1.76's vfs/stats, vfs/queue and /metrics. Needs bash, jq, awk.
# Usage: bash nix/rclone-volume/metrics.test.sh
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
fail() { echo "metrics.test: $*" >&2; exit 1; }
cat > "$t/stats" <<'J'
{"diskCache":{"bytesUsed":19327352832,"erroredFiles":0,"files":7,"hashType":1,"outOfSpace":false,"path":"/c/vfs/MEDIA","pathMeta":"/c/vfsMeta/MEDIA","uploadsInProgress":1,"uploadsQueued":2},"fs":"MEDIA:","inUse":1,"metadataCache":{"dirs":3,"files":9}}
J
cat > "$t/queue" <<'J'
{"queue":[{"name":"recordings/cam-a/a.mp4","id":1,"size":9663676416,"expiry":-3.5,"tries":3,"delay":5,"uploading":true},{"name":"recordings/cam-a/b.mp4","id":2,"size":4831838208,"expiry":2.1,"tries":0,"delay":5,"uploading":false},{"name":"projects/x/c.mov","id":3,"size":1024,"expiry":9.9,"tries":1,"delay":5,"uploading":false}]}
J
cat > "$t/core" <<'J'
# HELP go_goroutines Number of goroutines that currently exist.
# TYPE go_goroutines gauge
go_goroutines 42
# HELP rclone_bytes_transferred_total Total transferred bytes since the start of the Rclone process
# TYPE rclone_bytes_transferred_total counter
rclone_bytes_transferred_total 123456
# HELP rclone_errors_total Number of errors thrown
# TYPE rclone_errors_total counter
rclone_errors_total 2
rclone_example{kind="a"} 1
J
out=$(bash "$here/metrics.sh" render media "$t/stats" "$t/queue" "$t/core")
want() { grep -qxF -- "$1" <<<"$out" || fail "missing line: $1"; }
want 'rclone_volume_up{volume="media"} 1'
want 'rclone_volume_upload_queue_bytes{volume="media"} 14495515648'
want 'rclone_volume_uploads_queued{volume="media"} 2'
want 'rclone_volume_uploads_in_progress{volume="media"} 1'
want 'rclone_volume_upload_max_tries{volume="media"} 3'
want 'rclone_volume_cache_bytes{volume="media"} 19327352832'
want 'rclone_volume_cache_files{volume="media"} 7'
want 'rclone_volume_cache_errored_files{volume="media"} 0'
want 'rclone_volume_cache_out_of_space{volume="media"} 0'
want 'rclone_bytes_transferred_total{volume="media"} 123456'
want 'rclone_errors_total{volume="media"} 2'
want 'rclone_example{volume="media",kind="a"} 1'
grep -q '^go_' <<<"$out" && fail "a go_ family leaked (it collides with node_exporter's own)"
grep -q '^rclone_volume_stats_timestamp_seconds{volume="media"} [0-9]\+$' <<<"$out" || fail "no timestamp"
# an empty queue and an unanswered remote control
echo '{"queue":[]}' > "$t/q0"
out=$(bash "$here/metrics.sh" render media "$t/stats" "$t/q0" -)
want 'rclone_volume_upload_queue_bytes{volume="media"} 0'
want 'rclone_volume_upload_max_tries{volume="media"} 0'
out=$(bash "$here/metrics.sh" render media - - -)
want 'rclone_volume_up{volume="media"} 0'
grep -q 'upload_queue_bytes' <<<"$out" && fail "a down volume must not report a queue (the last known value is not today's)"
# every sample line is valid exposition text: name{labels} number
bad=$(bash "$here/metrics.sh" render media "$t/stats" "$t/queue" "$t/core" | grep -v '^#' | grep -vE '^[a-zA-Z_:][a-zA-Z0-9_:]*\{[^}]*\} -?[0-9.e+]+$' || true)
[ -z "$bad" ] || fail "malformed lines: $bad"
echo "metrics.test: ok"
