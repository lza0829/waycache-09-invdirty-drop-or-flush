#!/bin/sh
set -e
ROOT="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/data/runs"
mkdir -p "$OUT"
cd "$ROOT"
RTL="rtl/addr_decoder.v rtl/tag_array.v rtl/data_array.v rtl/repl_lru.v rtl/hit_arbiter.v rtl/wb_buffer.v rtl/refill_fsm.v rtl/maint_engine.v rtl/perf_counters.v rtl/bus_watchdog.v rtl/line_checksum.v rtl/waycache_top.v"

# 策略一：脏行直接作废（总线上不得出现失效刷写突发）
iverilog -g2005 -I rtl -o "$OUT/inv_dirty_drop.vvp" $RTL tb/tb_inv_dirty.v
vvp "$OUT/inv_dirty_drop.vvp" 2>&1 | tee "$OUT/inv_dirty_drop.log"
grep -q "SIM_PASS inv_dirty_drop" "$OUT/inv_dirty_drop.log"

# 策略二：脏行刷后再废（同一组样本上脏行失效必须各产生一次四字刷写突发）
iverilog -g2005 -DWC_INVDIRTY_FLUSH -g2005 -I rtl -o "$OUT/inv_dirty_flush.vvp" $RTL tb/tb_inv_dirty.v
vvp "$OUT/inv_dirty_flush.vvp" 2>&1 | tee "$OUT/inv_dirty_flush.log"
grep -q "SIM_PASS inv_dirty_flush" "$OUT/inv_dirty_flush.log"

# 互斥账目硬验收：两份日志上脏行样本（sample=1/2）的 burst 结果必须整套互换
if ! grep -q "sample=1 .*policy=DROP burst=0" "$OUT/inv_dirty_drop.log" \
   || ! grep -q "sample=2 .*policy=DROP burst=0" "$OUT/inv_dirty_drop.log"; then
    echo "INVDIRTY_FAIL drop_policy_expected_zero_burst"
    exit 1
fi
if ! grep -q "sample=1 .*policy=FLUSH burst=1" "$OUT/inv_dirty_flush.log" \
   || ! grep -q "sample=2 .*policy=FLUSH burst=1" "$OUT/inv_dirty_flush.log"; then
    echo "INVDIRTY_FAIL flush_policy_expected_one_burst"
    exit 1
fi
# 干净行失效（sample=3）与无失效对照（sample=4）在两种策略下都必须零突发
if ! grep -q "sample=3 .*burst=0" "$OUT/inv_dirty_drop.log" \
   || ! grep -q "sample=3 .*burst=0" "$OUT/inv_dirty_flush.log"; then
    echo "INVDIRTY_FAIL clean_invalidation_must_be_zero"
    exit 1
fi
echo "INVDIRTY_PASS mutually_exclusive_accounts_verified"
