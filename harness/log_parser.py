"""仿真事件日志解析：将仿真输出转换为结构化中文表格与波形轨道。"""

from __future__ import annotations

import re

_KV_RE = re.compile(r"([a-zA-Z0-9_]+)=([^\s]+)")

STATE_LABELS = {
    "0": "空闲待命",
    "1": "双路查表",
    "2": "装入写回行",
    "3": "发写回请求",
    "4": "等写回确认",
    "5": "发回填请求",
    "6": "等回填数据",
    "7": "回填落定",
    "8": "按址清行",
    "9": "全片扫描",
    "10": "扫描步进",
    "11": "异常收口",
}

OP_LABELS = {
    "0": "读取",
    "1": "写入",
    "2": "按址失效",
    "3": "全片冲刷",
    "READ": "读取",
    "WRITE": "写入",
}


def parse_tagged_lines(log: str, prefix: str) -> list[dict[str, str]]:
    items: list[dict[str, str]] = []
    token = prefix + " "
    for raw in (log or "").splitlines():
        line = raw.strip()
        if not line.startswith(token):
            continue
        pairs = dict(_KV_RE.findall(line[len(token):]))
        if pairs:
            items.append(pairs)
    return items


def parse_summary(log: str) -> dict[str, str]:
    rows = parse_tagged_lines(log, "SUMMARY")
    return rows[-1] if rows else {}


def parse_invdirty_logs(drop_log: str, flush_log: str) -> dict:
    """解析双策略脏行按址失效日志，核对互斥账目与三处账本一致性。"""
    drop_rows = parse_tagged_lines(drop_log, "INVDIRTY")
    flush_rows = parse_tagged_lines(flush_log, "INVDIRTY")
    drop_policy = parse_tagged_lines(drop_log, "INVDIRTY_POLICY")
    flush_policy = parse_tagged_lines(flush_log, "INVDIRTY_POLICY")

    def index_samples(rows: list[dict[str, str]]) -> dict[str, dict[str, str]]:
        return {r.get("sample", ""): r for r in rows if "sample" in r}

    drop_map = index_samples(drop_rows)
    flush_map = index_samples(flush_rows)

    sample_names = {
        "1": "S1 路零脏行按址失效",
        "2": "S2 路一脏行按址失效",
        "3": "S3 干净行按址失效对照",
        "4": "S4 无失效指令对照",
    }
    table_rows: list[list[str]] = []
    locked = True
    for sid in ("1", "2", "3", "4"):
        d = drop_map.get(sid, {})
        f = flush_map.get(sid, {})
        d_burst = d.get("burst", "—")
        f_burst = f.get("burst", "—")
        # 清行冲刷页计数钩与慢存回填页总线记录必须同数
        d_aligned = d.get("inv_wb") == d.get("bus_burst")
        f_aligned = f.get("inv_wb") == f.get("bus_burst")
        if not d_aligned or not f_aligned:
            locked = False
        # 脏行样本（S1/S2）两策略突发结果必须整套互换；对照档（S3/S4）恒为零
        if sid in ("1", "2"):
            swapped = d_burst == "0" and f_burst == "1"
        else:
            swapped = d_burst == "0" and f_burst == "0"
        if not swapped:
            locked = False
        table_rows.append(
            [
                sample_names[sid],
                f"直接作废 {d_burst} 次",
                f"刷后再废 {f_burst} 次",
                "整套互换" if swapped else "账目失配",
                "钩账一致" if (d_aligned and f_aligned) else "钩账脱节",
            ]
        )

    hook_ok = bool(drop_policy) and bool(flush_policy) and drop_policy[0].get(
        "hook"
    ) == "0" and flush_policy[0].get("hook") == "1"
    drop_ok = "SIM_PASS inv_dirty_drop" in drop_log
    flush_ok = "SIM_PASS inv_dirty_flush" in flush_log
    passed = locked and hook_ok and drop_ok and flush_ok

    drop_summary = parse_summary(drop_log)
    flush_summary = parse_summary(flush_log)
    return {
        "passed": passed,
        "table_rows": table_rows,
        "hook_ok": hook_ok,
        "drop_inv_wb": drop_summary.get("inv_wb", "0"),
        "flush_inv_wb": flush_summary.get("inv_wb", "0"),
        "drop_bus_bursts": drop_summary.get("bus_bursts", "0"),
        "flush_bus_bursts": flush_summary.get("bus_bursts", "0"),
        "drop_bus_beats": drop_summary.get("bus_beats", "0"),
        "flush_bus_beats": flush_summary.get("bus_beats", "0"),
    }


def parse_wave_tracks(log: str, limit: int = 48) -> tuple[list[dict], list[list[str]]]:
    samples = parse_tagged_lines(log, "WAVE")[:limit]
    if not samples:
        return [], []

    cycles = [int(s.get("cyc", "0")) for s in samples]
    track_specs = [
        ("处理器请求", "req", "#7C1D35"),
        ("控制器应答", "rsp", "#1E6B52"),
        ("双路命中", "hit", "#255C7A"),
        ("慢存总线忙", "mem_v", "#9A5B13"),
        ("脏行写回", "mem_w", "#B83227"),
        ("选中路号", "way", "#4A453F"),
    ]
    tracks = []
    for label, key, color in track_specs:
        tracks.append(
            {
                "label": label,
                "color": color,
                "values": [1 if s.get(key, "0") == "1" else 0 for s in samples],
                "cycles": cycles,
            }
        )

    event_rows: list[list[str]] = []
    prev_state = None
    for s in samples:
        st = s.get("state", "0")
        interesting = (
            st != prev_state
            or s.get("req") == "1"
            or s.get("rsp") == "1"
            or s.get("mem_v") == "1"
        )
        if interesting:
            event_rows.append(
                [
                    f"第 {s.get('cyc', '0')} 拍",
                    STATE_LABELS.get(st, f"状态 {st}"),
                    "发起" if s.get("req") == "1" else "空闲",
                    "返回" if s.get("rsp") == "1" else "无",
                    "命中" if s.get("hit") == "1" else "未中",
                    "写回" if s.get("mem_w") == "1" else ("回填" if s.get("mem_v") == "1" else "无"),
                    f"路 {s.get('way', '0')}",
                ]
            )
            prev_state = st

    return tracks, event_rows[:30]
