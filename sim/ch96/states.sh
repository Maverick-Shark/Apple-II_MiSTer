#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
iverilog -g2012 -s tb_states -o "$work/states" rtl/savestates/*.sv sim/ch96/tb_states.sv
vvp "$work/states"
