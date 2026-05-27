#!/usr/bin/env bash
# bc250-mask-apply.sh — apply per-SH WGP masks live, then return.
# Usage:
#   sudo bc250-mask-apply.sh SE0SH0 SE0SH1 SE1SH0 SE1SH1
#   sudo bc250-mask-apply.sh show
#   sudo bc250-mask-apply.sh restore   # all 0x1F
#
# Each mask is a 5-bit hex value: 0x1f = all 5 WGPs on, 0x00 = SH off.
# Examples:
#   sudo bc250-mask-apply.sh 0x1f 0x1f 0x00 0x00   # disable SE1 entirely (20 CU)
#   sudo bc250-mask-apply.sh 0x1f 0x1f 0x1f 0x00   # disable SE1.SH1 only (30 CU)
#   sudo bc250-mask-apply.sh 0x03 0x03 0x03 0x03   # 2 WGPs per SH (16 CU)

set -euo pipefail
REG_SPI='*.gfx1013.mmSPI_PG_ENABLE_STATIC_WGP_MASK'
REG_RLC='*.gfx1013.mmRLC_PG_ALWAYS_ON_WGP_MASK'

[ "$(id -u)" = "0" ] || { echo "must run as root" >&2; exit 1; }

show() {
    local total=0
    for se in 0 1; do for sh in 0 1; do
        local v
        v=$(umr -r "$REG_SPI" -b "$se" "$sh" 0xffffffff 2>/dev/null |
            grep -oP '=> \K0x[0-9a-f]+' | head -1)
        local bits=$(( ${v:-0} ))
        local n=0; for b in 0 1 2 3 4; do (( (bits>>b) & 1 )) && n=$((n+1)); done
        total=$((total + n*2))
        printf "  SE%d.SH%d = %s  (%d WGPs, %d CU)\n" "$se" "$sh" "$v" "$n" "$((n*2))"
    done; done
    echo "  total: ${total} CU enabled"
}

case "${1:-show}" in
    show) show ;;
    restore)
        for se in 0 1; do for sh in 0 1; do
            umr -w "$REG_SPI" 0x1f -b "$se" "$sh" 0xffffffff >/dev/null
        done; done
        umr -w "$REG_RLC" 0x1f >/dev/null
        sleep 0.3
        echo "Restored to baseline (0x1F all SHs, 40 CU):"
        show ;;
    *)
        [ $# -eq 4 ] || { echo "Usage: $0 SE0SH0 SE0SH1 SE1SH0 SE1SH1  (or show / restore)" >&2; exit 2; }
        m00="$1"; m01="$2"; m10="$3"; m11="$4"
        umr -w "$REG_SPI" "$m00" -b 0 0 0xffffffff >/dev/null
        umr -w "$REG_SPI" "$m01" -b 0 1 0xffffffff >/dev/null
        umr -w "$REG_SPI" "$m10" -b 1 0 0xffffffff >/dev/null
        umr -w "$REG_SPI" "$m11" -b 1 1 0xffffffff >/dev/null
        sleep 0.3
        echo "Applied:"
        show ;;
esac
