#!/usr/bin/env bash
# bc250-cu-live-loo.sh — live (no-reboot) leave-one-out WGP defect finder for BC-250.
#
# Uses UMR to toggle the SPI dispatch mask per (SE,SH) at runtime. No kernel
# module reload, no initramfs rebuild, no reboot. ~10 minutes for all 21
# iterations (1 baseline + 20 WGP-disabled), versus ~30-60 min via reboot loo.
#
# Background:
#   The 40 CU unlock patch sets SPI_PG_ENABLE_STATIC_WGP_MASK and
#   RLC_PG_ALWAYS_ON_WGP_MASK to 0x1F (all 5 WGPs per SH enabled) at module
#   load. We can flip individual WGPs by writing the same SPI register live
#   via UMR. Dispatch picks up the new mask within a few wavefronts; old
#   in-flight waves finish on whatever WGP they're already on.
#
#   Per-SH SPI mask layout (5 bits):
#       bit N = WGP N enabled. 0x1F = all five enabled.
#       To leave-one-out WGP N: mask = 0x1F & ~(1<<N) = 0x1F ^ (1<<N).
#
# Driver coordination:
#   The amdgpu driver, after our 40 CU patch, believes all 20 WGPs are alive.
#   When we disable one WGP via SPI, dispatch units route around it; the
#   driver doesn't need to know. (The live-cu-manager tool refuses to do
#   this without driver coordination; we don't care for a one-shot test.)
#
# Recovery: on any exit (normal or interrupt), we restore SPI/RLC to all-1s.
# If the script is killed by SIGKILL or the system loses power mid-test,
# next reboot loads modprobe.d's bc250_cc_write_mode=3 which re-sets SPI=0x1F.
#
# Usage:
#   sudo bc250-cu-live-loo.sh         # runs all 21 iterations
#   sudo bc250-cu-live-loo.sh status  # print results so far
#   BC250_LIVE_LOO_PASSES=500 sudo bc250-cu-live-loo.sh   # bump test sensitivity

set -euo pipefail

STATE_DIR="${BC250_LIVE_LOO_STATE:-/var/lib/bc250-cu-live-loo}"
RESULTS="$STATE_DIR/results.tsv"
LOG="$STATE_DIR/run.log"
VERIFY="${BC250_LIVE_LOO_VERIFY:-/home/kioval/bc250-tools/bc250-graphics-verify.sh}"

# Test sensitivity. With ~26% flake rate per pass on a defective config, 200
# passes gives essentially 100% probability of catching at least one flake.
# On a "good" config we expect 0 flakes across all passes.
PASSES="${BC250_LIVE_LOO_PASSES:-200}"
ITERS="${BC250_LIVE_LOO_ITERS:-1024}"
VERIFY_TIMEOUT="${BC250_LIVE_LOO_TIMEOUT:-120}"

REG_SPI='*.gfx1013.mmSPI_PG_ENABLE_STATIC_WGP_MASK'
REG_RLC='*.gfx1013.mmRLC_PG_ALWAYS_ON_WGP_MASK'

die()  { echo "ERROR: $*" >&2; exit 1; }
log()  { printf '\033[0;32m[live-loo]\033[0m %s\n' "$*"; echo "[$(date '+%F %T')] $*" >>"$LOG" 2>/dev/null || true; }
warn() { printf '\033[0;33m[live-loo]\033[0m %s\n' "$*" >&2; echo "[$(date '+%F %T')] WARN: $*" >>"$LOG" 2>/dev/null || true; }

require_root() { [ "$(id -u)" = "0" ] || die "must run as root"; }

set_spi_mask() {
    local se="$1" sh="$2" mask="$3"
    local hex
    hex=$(printf '0x%x' "$mask")
    umr -w "$REG_SPI" "$hex" -b "$se" "$sh" 0xffffffff >>"$LOG" 2>&1 ||
        warn "umr SPI write failed (se=$se sh=$sh mask=$hex)"
}
set_rlc_mask() {
    local mask="$1"
    local hex
    hex=$(printf '0x%x' "$mask")
    umr -w "$REG_RLC" "$hex" >>"$LOG" 2>&1 || warn "umr RLC write failed (mask=$hex)"
}

restore_baseline() {
    local se sh
    for se in 0 1; do for sh in 0 1; do
        set_spi_mask "$se" "$sh" 0x1f
    done; done
    set_rlc_mask 0x1f
    # Brief pause to let dispatch settle.
    sleep 0.5
}

# Reads back per-SH SPI masks for logging.
read_spi_state() {
    local out="" se sh
    for se in 0 1; do for sh in 0 1; do
        local v
        v=$(umr -r "$REG_SPI" -b "$se" "$sh" 0xffffffff 2>/dev/null |
            grep -oP '=> \K0x[0-9a-f]+' | head -1)
        out+="SE$se.SH$sh=$v "
    done; done
    echo "$out"
}

iter_to_tuple() {
    # in: iter (1..20).  out: SE SH WGP CU_a CU_b
    local i="$1"
    local idx=$((i-1))
    local se=$((idx / 10))
    local rest=$((idx % 10))
    local sh=$((rest / 5))
    local wgp=$((rest % 5))
    echo "$se $sh $wgp $((wgp*2)) $((wgp*2+1))"
}

run_verify_capture() {
    # Returns "errors int_errors fp_errors distinct_hashes status time_s".
    local t0 t1 dt out rc=0 status="ok"
    local errs=0 ie=0 fe=0 dh=0
    t0=$(date +%s.%N)
    out=$(timeout --kill-after=10 "$VERIFY_TIMEOUT" \
          "$VERIFY" --passes "$PASSES" --iters "$ITERS" 2>&1) || rc=$?
    t1=$(date +%s.%N)
    dt=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')

    local line
    line=$(echo "$out" | grep '^summary ' | tail -1 || true)
    if [ -n "$line" ]; then
        errs=$(echo "$line" | grep -oP 'errors=\K[0-9]+' | head -1)
        ie=$(  echo "$line" | grep -oP 'int_errors=\K[0-9]+')
        fe=$(  echo "$line" | grep -oP 'fp_errors=\K[0-9]+')
        dh=$(  echo "$line" | grep -oP 'distinct_hashes=\K[0-9]+')
    fi

    if [ "$rc" = "0" ]; then
        status="ok"
    elif [ "$rc" = "124" ] || [ "$rc" = "137" ]; then
        status="TIMEOUT"
    elif [ -n "$line" ]; then
        status="ERRORS"
    else
        status="FAIL($rc)"
    fi

    echo "===== verify output (iter=$CUR_ITER) =====" >>"$LOG"
    echo "$out" >>"$LOG"
    echo "===== end =====" >>"$LOG"

    echo "${errs:-0} ${ie:-0} ${fe:-0} ${dh:-0} $status $dt"
}

cmd_status() {
    if [ -f "$RESULTS" ]; then
        echo "Results so far:"
        column -t -s $'\t' "$RESULTS"
    else
        echo "No results yet."
    fi
}

cmd_run() {
    require_root
    [ -x "$VERIFY" ] || die "verify script not found at $VERIFY"
    command -v umr >/dev/null || die "umr missing (paru -S umr)"
    mkdir -p "$STATE_DIR"

    log "=== bc250-cu-live-loo: START ==="
    log "verify=$VERIFY passes=$PASSES iters=$ITERS timeout=${VERIFY_TIMEOUT}s"
    log "initial SPI state: $(read_spi_state)"

    echo -e "iter\tSE\tSH\tWGP\tCU_a\tCU_b\tspi_mask\terrors\tint_errors\tfp_errors\tdistinct_hashes\tstatus\ttime_s" >"$RESULTS"

    trap restore_baseline EXIT INT TERM

    # ---- Iter 0: baseline (full 40 CU dispatch) ----
    CUR_ITER=0
    restore_baseline
    log "iter 0/20: baseline (all 20 WGPs enabled, full 40 CU)"
    log "SPI state: $(read_spi_state)"
    result=$(run_verify_capture)
    read -r errs ie fe dh status dt <<<"$result"
    log "  result: errors=$errs int=$ie fp=$fe dh=$dh status=$status time=${dt}s"
    echo -e "0\t-\t-\t-\t-\t-\t0x1f\t$errs\t$ie\t$fe\t$dh\t$status\t$dt" >>"$RESULTS"

    # ---- Iters 1..20: leave-one-out per WGP ----
    local iter se sh wgp cu_a cu_b mask mask_hex
    for iter in $(seq 1 20); do
        CUR_ITER="$iter"
        read -r se sh wgp cu_a cu_b < <(iter_to_tuple "$iter")
        mask=$(( 0x1f & ~(1 << wgp) ))
        mask_hex=$(printf '0x%02x' "$mask")

        restore_baseline
        set_spi_mask "$se" "$sh" "$mask"
        # RLC stays at 0x1f (global, no per-SH addressing) — the union across
        # all four SHs is still 0x1f because only this one SH is reduced.
        sleep 0.5

        log "iter $iter/20: disable WGP SE$se.SH$sh.W$wgp (CUs $cu_a,$cu_b), SPI[$se.$sh]=$mask_hex"
        log "SPI state: $(read_spi_state)"

        result=$(run_verify_capture)
        read -r errs ie fe dh status dt <<<"$result"
        log "  result: errors=$errs int=$ie fp=$fe dh=$dh status=$status time=${dt}s"
        echo -e "${iter}\t${se}\t${sh}\t${wgp}\t${cu_a}\t${cu_b}\t${mask_hex}\t${errs}\t${ie}\t${fe}\t${dh}\t${status}\t${dt}" >>"$RESULTS"
    done

    restore_baseline
    log "=== bc250-cu-live-loo: COMPLETE ==="
    log "final SPI state: $(read_spi_state)"

    echo
    cmd_show_results
}

cmd_show_results() {
    [ -f "$RESULTS" ] || die "no results file"
    echo "Results sorted by errors (defect-positive iterations first):"
    {
        head -1 "$RESULTS"
        tail -n +2 "$RESULTS" | sort -t$'\t' -k8,8n
    } | column -t -s $'\t'

    local baseline
    baseline=$(awk -F'\t' '$1=="0" {print $8; exit}' "$RESULTS" 2>/dev/null || echo "?")
    echo
    echo "Baseline errors (iter 0): $baseline"
    echo
    echo "Candidate WGPs (substantially fewer errors than baseline):"
    awk -F'\t' -v b="$baseline" '
        NR==1 {next}
        $1=="0" {next}
        b=="?" {next}
        b+0 == 0 && $8+0 == 0 {next}
        ($8+0) <= (b+0) / 3 || ($8+0) == 0 {
            printf "  iter %s  SE%s SH%s WGP%s  CUs %s,%s  spi=%s  errors=%s (vs baseline %s)\n",
                   $1, $2, $3, $4, $5, $6, $7, $8, b
        }
    ' "$RESULTS"
}

case "${1:-run}" in
    run)          cmd_run ;;
    status)       cmd_status ;;
    show-results) cmd_show_results ;;
    *)
        cat >&2 <<EOF
Usage: $0 {run|status|show-results}

  run            execute all 21 iterations (default; ~10 min)
  status         print results.tsv
  show-results   sorted view + candidate WGPs

Env:
  BC250_LIVE_LOO_PASSES   default 200
  BC250_LIVE_LOO_ITERS    default 1024
  BC250_LIVE_LOO_TIMEOUT  default 120 (seconds per iteration)
EOF
        exit 2 ;;
esac
