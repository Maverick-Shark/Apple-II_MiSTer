#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=${1:-$(mktemp -d)}
mkdir -p "$work"
work=$(cd "$work" && pwd)
if [ "$#" = 0 ]; then trap 'rm -rf -- "$work"' EXIT; fi
# Use Quartus' generated date when available, otherwise use a fixture
# that meets Main's minimum WOZ build version (July 2026).
if [[ -f build_id.v ]]; then
    cp build_id.v "$work/build_id.v"
else
    printf '\x60define BUILD_DATE "260701"\n' > "$work/build_id.v"
fi

# Verilator scopes the anonymous generate block nets locally. Select
# the HALF_DEPTH=0 branch at module scope just for this simulation.
python3 - "$work" <<'PY'
from pathlib import Path
import sys
mixer=Path('template/sys/video_mixer.sv').read_text()
a=mixer.index('generate\n\tif(GAMMA && HALF_DEPTH)')
b=mixer.index('endgenerate',a)+len('endgenerate')
plain=mixer[a:b].split('end else begin')[1].split('end')[0]
assert plain.count('wire [DWIDTH:0]')==3
Path(sys.argv[1],'video_mixer.sv').write_text(mixer[:a]+plain+mixer[b:])
PY
# With PS2DIV=0 the physical PS/2 interfaces aren't generated.
sed '/wire        io_strobe=/i\
reg kbd_we, kbd_rd, mouse_we, mouse_rd;\
reg [7:0] kbd_data, mouse_data;\
wire [8:0] kbd_data_host, mouse_data_host;' template/sys/hps_io.sv > "$work/hps_io.sv"
mapfile -t rtl < <(tr -d '\r"' < files.qip | awk '$3 ~ /^(SYSTEMVERILOG_FILE|VERILOG_FILE)$/ && $4 !~ /mockingboard|mouse\/|ssc\// {print $4}')
# GHDL requires explicit case widths and a single driver for the
# sector buffer. Merge the two synchronous processes for simulation.
extra=()
if [[ ${HDV:-0} == 1 ]]; then
    sed -e 's/: unsigned := X"/: unsigned(7 downto 0) := X"/' \
        -e 's/rom : entity work.hdd_rom/slot_rom : entity work.hdd_rom/' \
        -e '/end if; -- RESET/,/if rising_edge(CLK_14M) then/{/end if; -- RESET/!d;}' \
        rtl/hdd.vhd > "$work/hdd.vhd"
    ghdl synth --std=08 --out=verilog rtl/hdd_rom.vhd "$work/hdd.vhd" -e hdd > "$work/hdd.v"
    extra=(-DSIM_FAST_HDD "$work/hdd.v")
fi
verilator --cc --exe --build -j 1 --output-split 999999 -O2 --top-module boot --Mdir "$work/obj" \
    -Wno-fatal -Wno-BLKANDNBLK -Wno-PROCASSWIRE -Wno-PINMISSING -Wno-WIDTH -Wno-TIMESCALEMOD \
    -I"$work" -I"$PWD" -DMISTER_CHAMELEON96 -DJOY_TO_KEY=1 -DSIM_FAST \
    sim/ch96/boot.sv "${extra[@]}" "${rtl[@]}" "$work/video_mixer.sv" "$work/hps_io.sv" \
    template/sys/{math,video_freak,video_freezer,gamma_corr,hq2x}.sv template/sys/scandoubler.v \
    "$PWD/sim/ch96/boot.cpp"
if [[ ${HDV:-0} == 1 ]]; then
    "$work/obj/Vboot" hdv
else
    "$work/obj/Vboot" disk
    "$work/obj/Vboot" floppy
    "$work/obj/Vboot"
fi
