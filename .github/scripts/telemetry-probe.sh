#!/bin/sh
# Standardized cross-provider CI telemetry probe (POSIX sh).
# Records host hardware, per-phase wall timestamps, and /proc/stat CPU/steal deltas,
# emitting a single machine-parseable `BENCH_TELEMETRY={...}` JSON line to stdout.
#
# Usage:
#   sh telemetry-probe.sh init [provider] [job_name]
#   sh telemetry-probe.sh mark <phase>   # checkout_done | setup_done | exec_done | cache_save_done
#   sh telemetry-probe.sh emit

set -eu

STATE_DIR="${BENCH_TELEMETRY_DIR:-/tmp/bench-telemetry}"
CMD="${1:-}"

now_ms() {
  t="$(date +%s%3N 2>/dev/null || true)"
  case "$t" in
    *[!0-9]*|'')
      if command -v node >/dev/null 2>&1; then
        node -e 'process.stdout.write(String(Date.now()))'
      elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import time; print(int(time.time()*1000), end="")'
      else
        printf '%s000' "$(date +%s)"
      fi
      ;;
    *)
      printf '%s' "$t"
      ;;
  esac
}

read_cpu_line() {
  if [ -r /proc/stat ]; then
    awk '/^cpu / { printf "%s %s %s %s %s %s %s %s", $2, $3, $4, $5, $6, $7, $8, $9; exit }' /proc/stat
  else
    printf '0 0 0 0 0 0 0 0'
  fi
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\r\t' '   '
}

case "$CMD" in
  init)
    PROVIDER="${2:-${BENCH_PROVIDER:-unknown}}"
    JOB="${3:-${BENCH_JOB:-unknown}}"
    mkdir -p "$STATE_DIR"
    rm -f "$STATE_DIR"/phase_* "$STATE_DIR/meta" "$STATE_DIR/stat_start"

    START_MS="$(now_ms)"
    CPU_START="$(read_cpu_line)"

    if [ -r /proc/cpuinfo ]; then
      CPU_MODEL="$(awk -F: '/model name|Model Name|Hardware/ { gsub(/^[ \t]+/, "", $2); print $2; exit }' /proc/cpuinfo)"
    else
      CPU_MODEL="$(uname -m)"
    fi
    [ -n "$CPU_MODEL" ] || CPU_MODEL="$(uname -m)"

    if command -v nproc >/dev/null 2>&1; then
      NPROC="$(nproc)"
    elif [ -r /proc/cpuinfo ]; then
      NPROC="$(awk '/^processor/ { c++ } END { print c+0 }' /proc/cpuinfo)"
    else
      NPROC="0"
    fi

    if [ -r /proc/meminfo ]; then
      RAM_MB="$(awk '/^MemTotal:/ { printf "%d", $2 / 1024; exit }' /proc/meminfo)"
    else
      RAM_MB="0"
    fi

    HOST_NAME="$(hostname 2>/dev/null || printf 'unknown')"

    printf '%s\n' "$CPU_START" > "$STATE_DIR/stat_start"
    printf '%s\n' "$START_MS" > "$STATE_DIR/phase_job_start"
    cat > "$STATE_DIR/meta" <<EOF
PROVIDER=$(json_escape "$PROVIDER")
JOB=$(json_escape "$JOB")
CPU_MODEL=$(json_escape "$CPU_MODEL")
NPROC=$NPROC
RAM_MB=$RAM_MB
HOST_NAME=$(json_escape "$HOST_NAME")
EOF
    ;;

  mark)
    PHASE="${2:-}"
    [ -n "$PHASE" ] || { echo "usage: $0 mark <phase>" >&2; exit 2; }
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$(now_ms)" > "$STATE_DIR/phase_${PHASE}"
    ;;

  emit)
    [ -r "$STATE_DIR/meta" ] || { echo "telemetry-probe: init was not called" >&2; exit 0; }
    END_MS="$(now_ms)"
    CPU_END="$(read_cpu_line)"
    CPU_START="$(cat "$STATE_DIR/stat_start" 2>/dev/null || printf '0 0 0 0 0 0 0 0')"

    PROVIDER="$(awk -F= '/^PROVIDER=/{sub(/^PROVIDER=/,""); print}' "$STATE_DIR/meta")"
    JOB="$(awk -F= '/^JOB=/{sub(/^JOB=/,""); print}' "$STATE_DIR/meta")"
    CPU_MODEL="$(awk -F= '/^CPU_MODEL=/{sub(/^CPU_MODEL=/,""); print}' "$STATE_DIR/meta")"
    NPROC="$(awk -F= '/^NPROC=/{print $2}' "$STATE_DIR/meta")"
    RAM_MB="$(awk -F= '/^RAM_MB=/{print $2}' "$STATE_DIR/meta")"
    HOST_NAME="$(awk -F= '/^HOST_NAME=/{sub(/^HOST_NAME=/,""); print}' "$STATE_DIR/meta")"

    get_phase() {
      if [ -r "$STATE_DIR/phase_$1" ]; then
        cat "$STATE_DIR/phase_$1"
      else
        printf 'null'
      fi
    }

    T_START="$(get_phase job_start)"
    T_CHECKOUT="$(get_phase checkout_done)"
    T_SETUP="$(get_phase setup_done)"
    T_EXEC="$(get_phase exec_done)"
    T_CACHE="$(get_phase cache_save_done)"

    CPU_JSON="$(awk -v s="$CPU_START" -v e="$CPU_END" 'BEGIN {
      split(s, a, " "); split(e, b, " ");
      du = (b[1]-a[1]) + (b[2]-a[2]);
      ds = (b[3]-a[3]) + (b[6]-a[6]) + (b[7]-a[7]);
      di = (b[4]-a[4]);
      dw = (b[5]-a[5]);
      dst = (b[8]-a[8]);
      tot = du + ds + di + dw + dst;
      if (tot <= 0) {
        printf "{\"user\":0,\"sys\":0,\"iowait\":0,\"steal\":0,\"idle\":0,\"total_jiffies\":0}";
      } else {
        printf "{\"user\":%.2f,\"sys\":%.2f,\"iowait\":%.2f,\"steal\":%.2f,\"idle\":%.2f,\"total_jiffies\":%d}",
          (du*100.0/tot), (ds*100.0/tot), (dw*100.0/tot), (dst*100.0/tot), (di*100.0/tot), tot;
      }
    }')"

    DUR_JSON="$(awk -v ts="$T_START" -v tc="$T_CHECKOUT" -v tsu="$T_SETUP" -v te="$T_EXEC" -v tcs="$T_CACHE" -v tend="$END_MS" 'BEGIN {
      fmt_diff = "";
      d_co = (tc != "null" && ts != "null") ? sprintf("%d", tc - ts) : "null";
      prev = (tc != "null") ? tc : ts;
      d_su = (tsu != "null" && prev != "null") ? sprintf("%d", tsu - prev) : "null";
      if (tsu != "null") prev = tsu;
      d_ex = (te != "null" && prev != "null") ? sprintf("%d", te - prev) : "null";
      if (te != "null") prev = te;
      d_cs = (tcs != "null" && prev != "null") ? sprintf("%d", tcs - prev) : "null";
      d_tot = (ts != "null") ? sprintf("%d", tend - ts) : "null";
      printf "{\"checkout\":%s,\"setup\":%s,\"exec\":%s,\"cache_save\":%s,\"total\":%s}",
        d_co, d_su, d_ex, d_cs, d_tot;
    }')"

    printf 'BENCH_TELEMETRY={"provider":"%s","job":"%s","cpu_model":"%s","nproc":%s,"ram_mb":%s,"hostname":"%s","phases_ms":{"job_start":%s,"checkout_done":%s,"setup_done":%s,"exec_done":%s,"cache_save_done":%s,"emit":%s},"durations_ms":%s,"cpu_pct":%s}\n' \
      "$PROVIDER" "$JOB" "$CPU_MODEL" "${NPROC:-0}" "${RAM_MB:-0}" "$HOST_NAME" \
      "$T_START" "$T_CHECKOUT" "$T_SETUP" "$T_EXEC" "$T_CACHE" "$END_MS" \
      "$DUR_JSON" "$CPU_JSON"
    ;;

  *)
    echo "usage: $0 {init [provider] [job]|mark <phase>|emit}" >&2
    exit 2
    ;;
esac
