#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Envoy Benchmark 结果解析与机型对比
=================================
读取 envoy_benchmark.sh 产出的 results/ 目录（fetch 回来的），生成：
  - envoy_bench_report.html : 对比报告（表格 + 图表 + 有效性检查），可直接浏览器打开
  - envoy_bench_summary.xlsx: 明细数据（多 sheet）

用法:
  pip3 install pandas matplotlib openpyxl
  python3 envoy_bench_report.py results/ --baseline c7i.2xlarge
  python3 envoy_bench_report.py results/ --baseline c7i.2xlarge --prices prices.csv

prices.csv（可选，用于性价比；价格请按实际 Region 的 On-Demand 价格填写）:
  instance_type,usd_per_hour
  c7i.2xlarge,0.357
  c8g.2xlarge,0.31904

说明:
  - 每个 results/<SUT>_<时间戳>/ 视为一次运行；同一 SUT 有多次运行时，默认取最新一次（--all-runs 保留全部）
  - dool 数据默认按 --bytes 采集（网络 bytes/s，大写 K/M/G 按 1024；包数等计数列小写 k 按 1000）；
    没加 --bytes 的旧数据用 --bits-input
  - 兼容新版 dool 的 Unicode 分隔符 │ 和旧版 |；只取有流量的稳态样本，自动去掉压测前后的空闲行
  - 有效性检查：nginx / LoadGen CPU 过高、ENA allowance_exceeded 增长、Envoy overflow / 5xx，
    任何一项命中说明瓶颈可能不在 Envoy，结果需谨慎解读
"""
import argparse, base64, io, re, sys
from pathlib import Path

import pandas as pd
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

plt.rcParams["font.sans-serif"] = ["PingFang SC", "Heiti SC", "Arial Unicode MS", "Noto Sans CJK SC", "DejaVu Sans"]
plt.rcParams["axes.unicode_minus"] = False

SWEEP_COLS = ["sut", "concurrency", "proto", "tls", "payload", "max_rps_at_slo"]
FIXED_COLS = ["sut", "concurrency", "proto", "tls", "payload", "target_rps", "actual_rps", "p50_ms", "p99_ms", "p999_ms"]
PAYLOAD_ORDER = {"1k": 0, "10k": 1, "100k": 2}
NGINX_CPU_WARN = 60.0    # nginx CPU 超过这个值，说明 upstream 可能是瓶颈
LOADGEN_CPU_WARN = 80.0  # LoadGen CPU 超过这个值，说明压测机可能是瓶颈


# ----------------------------- dool 解析 -------------------------------------
# 新版 dool（Python 实现）用 Unicode 制表符 │ ┬ ┼ ┤ 分隔列，旧版用 ASCII |，两种都兼容
SEP_RE = re.compile(r"[|│┃┬┼┤├]")
# dool 即使加了 --nocolor，在某些终端/版本下仍会输出 ANSI 控制码（如 \x1b[0;0m、\x1b[7l），解析前必须去掉
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Za-z0-9]|\x1b[=>]")
STEADY_FRAC = 0.8   # 稳态判定：网络 recv 达到峰值的 80% 才算，排除压测开始/结束的爬坡行
BYTES_MODE = True   # 脚本采集带 --bytes：网络为 bytes/s，大写 K/M/G 按 1024；--bits-input 时按 bits/s 且 1000 进位

def _num(tok, bytes_col=False):
    """'165M' -> 数值。
       bytes 列（网络/磁盘）：--bytes 模式下大写 K/M/G 按 1024 进位；
       计数列（包数、中断等，dool 用小写 k）：按 1000 进位"""
    m = re.fullmatch(r"(-?[\d.]+)([BbkKMGT]?)", tok.strip())
    if not m:
        return None
    v, u = float(m.group(1)), m.group(2)
    if u in ("", "B", "b"):
        return v
    base = 1024 if (bytes_col and BYTES_MODE and u.isupper()) else 1000
    return v * base ** {"k": 1, "K": 1, "M": 2, "G": 3, "T": 4}[u]

def parse_dool(path):
    """返回 dict：
       cpu_pct_avg / cpu_pct_max / usr_pct / sys_pct / sys_share（sys 占忙碌 CPU 的比例）
       net_recv_Bps / net_send_Bps（bytes/s）/ pkt_recv_ps / pkt_send_ps / steady_samples
       只统计稳态样本（网络 recv ≥ 峰值的 STEADY_FRAC，默认 80%），自动去掉压测开始前、结束后的空闲行"""
    try:
        lines = ANSI_RE.sub("", Path(path).read_text(errors="ignore")).replace("\r", "").splitlines()
    except Exception:
        return {}
    header, rows = None, []
    for ln in lines:
        if not SEP_RE.search(ln):
            continue
        segs = SEP_RE.split(ln)
        if any(re.search(r"\busr\b", x) and re.search(r"\bidl\b", x) for x in segs):
            if header is None:            # dool 会周期性重复打印表头，只取第一次
                header = [x.split() for x in segs]
            continue
        if header and len(segs) == len(header):
            rows.append([x.split() for x in segs])
    if not header or not rows:
        return {}
    cpu_i = next(i for i, h in enumerate(header) if "idl" in h)
    ch = header[cpu_i]
    net_i = next((i for i, h in enumerate(header) if h[:2] == ["recv", "send"]), None)
    pkt_i = next((i for i, h in enumerate(header) if len(h) >= 2 and h[0].startswith("#recv")), None)

    samples = []
    for r in rows:
        try:
            c = dict(zip(ch, (float(x) for x in r[cpu_i])))
        except (ValueError, IndexError):
            continue
        smp = {"usr": c.get("usr", 0.0), "sys": c.get("sys", 0.0), "idl": c.get("idl", 100.0)}
        if net_i is not None and len(r[net_i]) >= 2:
            smp["rx"], smp["tx"] = _num(r[net_i][0], True), _num(r[net_i][1], True)
        if pkt_i is not None and len(r[pkt_i]) >= 2:
            smp["prx"], smp["ptx"] = _num(r[pkt_i][0]), _num(r[pkt_i][1])
        samples.append(smp)
    if not samples:
        return {}
    rx = [x.get("rx") or 0 for x in samples]
    if max(rx) > 0:   # 按网络流量筛稳态，nginx 这种低 CPU 的角色也适用
        steady = [x for x in samples if (x.get("rx") or 0) >= max(rx) * STEADY_FRAC]
    else:             # 没有网络列时退回去掉首尾 10%
        n = len(samples); steady = samples[int(n * .1): max(int(n * .9), 1)]
    steady = steady or samples
    avg = lambda k: sum(x.get(k) or 0 for x in steady) / len(steady)
    busy = [100 - x["idl"] for x in steady]
    out = {"cpu_pct_avg": sum(busy) / len(busy), "cpu_pct_max": max(busy),
           "usr_pct": avg("usr"), "sys_pct": avg("sys"), "steady_samples": len(steady)}
    us = out["usr_pct"] + out["sys_pct"]
    out["sys_share"] = out["sys_pct"] / us if us > 0 else None
    if net_i is not None:
        out["net_recv_Bps"], out["net_send_Bps"] = avg("rx"), avg("tx")
    if pkt_i is not None:
        out["pkt_recv_ps"], out["pkt_send_ps"] = avg("prx"), avg("ptx")
    return out

def parse_ena(path):
    """ena_*.txt 是 before/after 两列 paste 的结果，返回 allowance_exceeded 的增量合计"""
    total, detail = 0, {}
    try:
        for ln in Path(path).read_text(errors="ignore").splitlines():
            m = re.findall(r"(\w+allowance_exceeded):\s*(\d+)", ln)
            if len(m) == 2:
                d = int(m[1][1]) - int(m[0][1])
                if d > 0:
                    detail[m[0][0]] = d; total += d
    except Exception:
        pass
    return total, detail

def parse_envoy_stats(path):
    """返回 overflow 和 5xx 计数之和（采集前已 reset_counters）"""
    s = 0
    try:
        for ln in Path(path).read_text(errors="ignore").splitlines():
            if re.search(r"overflow|_5xx|cx_connect_fail", ln) and ":" in ln:
                try:
                    s += int(ln.rsplit(":", 1)[1].strip())
                except ValueError:
                    pass
    except Exception:
        pass
    return s

def parse_lb(path):
    """返回两台 nginx rq_total 的偏差比例（max/min - 1）"""
    try:
        vals = [int(x) for x in re.findall(r"rq_total::(\d+)", Path(path).read_text())]
        vals = [v for v in vals if v > 0]
        return max(vals) / min(vals) - 1 if len(vals) >= 2 else None
    except Exception:
        return None

SLO_LIST = [1.0, 2.0, 5.0]   # 多档 SLO（ms），可用 --slos 覆盖

def parse_sweep_txt(case_dir, slos=None):
    """sweep.txt 每行: target_rps actual_rps p50 p99 p999 ok bad
       返回:
         sat_rps        饱和吞吐 = 所有档位里最大的实际 RPS
         saturated      最后一档实际 RPS < 目标 95%（真正压到了饱和）；否则是因 p99 超 SLO 停止，sat_rps 只是下限
         sweep_step     档位步长（结果精度）
         rps_at_p99_le_<X>ms  从低档往上，第一次出现 p99>X 或实际<95% 或有错误之前的最后一个目标 RPS"""
    f = Path(case_dir) / "sweep.txt"
    if not f.exists():
        return {}
    steps = []
    for ln in f.read_text(errors="ignore").splitlines():
        x = ln.split()
        if len(x) >= 7:
            try:
                steps.append((float(x[0]), float(x[1]), float(x[3]), float(x[6])))
            except ValueError:
                pass
    if not steps:
        return {}
    steps.sort()
    out = {"sat_rps": max(a for _, a, _, _ in steps)}
    t, a, _, b = steps[-1]
    out["saturated"] = bool(a < t * 0.95 or b > 0)
    if len(steps) > 1:
        out["sweep_step"] = steps[1][0] - steps[0][0]
    for slo in (slos or SLO_LIST):
        best = 0.0
        for t, a, p99, bad in steps:
            if p99 > slo or a < t * 0.95 or bad > 0:
                break
            best = t
        out[f"rps_at_p99_le_{slo:g}ms"] = best
    return out

def collect_host_metrics(d):
    """一个测试点目录（含 dool_<role>.txt 等）-> 指标 dict"""
    m = {}
    for role in ["envoy", "loadgen", "nginx1", "nginx2", "nginx3", "nginx4"]:
        f = d / f"dool_{role}.txt"
        if f.exists():
            for k, v in parse_dool(f).items():
                m[f"{role}_{k}"] = v
        e = d / f"ena_{role}.txt"
        if e.exists():
            m[f"{role}_ena_exceeded"] = parse_ena(e)[0]
    if (d / "envoy_stats.txt").exists():
        m["envoy_errors"] = parse_envoy_stats(d / "envoy_stats.txt")
    if (d / "envoy_lb_balance.txt").exists():
        m["lb_skew"] = parse_lb(d / "envoy_lb_balance.txt")
    return m


# ----------------------------- 读取运行目录 ----------------------------------
def parse_meta(run_dir):
    meta = {"run": run_dir.name}
    p = run_dir / "meta.txt"
    if not p.exists():
        return meta
    txt = p.read_text(errors="ignore")
    m = re.search(r"^sut=(\S+)", txt, re.M);                  meta["sut"] = m.group(1) if m else None
    m = re.search(r"envoy_image=(\S+)", txt);                 meta["envoy_image"] = m.group(1) if m else ""
    m = re.search(r"slo_p99_ms=([\d.]+)", txt);               meta["slo_p99_ms"] = m.group(1) if m else None
    m = re.search(r"^\[envoy\]\s+(\S+)\s+(\d+)vCPU", txt, re.M)
    if m:
        meta["arch"], meta["vcpu"] = m.group(1), int(m.group(2))
    return meta

def load_runs(root, all_runs=False, include_smoke=False):
    runs = []
    for d in sorted(Path(root).iterdir()):
        if not include_smoke and "_smoke" in d.name:   # 冒烟结果默认不进对比报告
            continue
        if d.is_dir() and ((d / "max_rps_at_slo.csv").exists() or (d / "fixed_load.csv").exists()):
            meta = parse_meta(d)
            meta["sut"] = meta.get("sut") or d.name.rsplit("_", 2)[0]
            meta["dir"] = d
            runs.append(meta)
    if not runs:
        sys.exit(f"在 {root} 下没有找到结果目录（需要含 max_rps_at_slo.csv 或 fixed_load.csv）")
    if not all_runs:  # 同一 SUT 取最新（目录名带时间戳，排序后最后一个最新）
        latest = {}
        for r in runs:
            latest[r["sut"]] = r
        runs = list(latest.values())
    return runs

def read_csv(path, cols):
    if not path.exists():
        return pd.DataFrame(columns=cols)
    df = pd.read_csv(path, header=None, names=cols)
    if len(df) and str(df.iloc[0, 0]) == cols[0]:  # 兼容带表头的情况
        df = df.iloc[1:]
    return df

def build_frames(runs):
    sweep, fixed = [], []
    for r in runs:
        d, label = r["dir"], r["sut"] if len(runs) == len({x["sut"] for x in runs}) else f'{r["sut"]}@{r["run"]}'
        s = read_csv(d / "max_rps_at_slo.csv", SWEEP_COLS)
        for _, row in s.iterrows():
            rec = row.to_dict(); rec["sut"] = label
            rec.update({"arch": r.get("arch"), "vcpu": r.get("vcpu"), "envoy_image": r.get("envoy_image"),
                        "slo_p99_ms": r.get("slo_p99_ms")})
            case = d / f'sweep_c{row.concurrency}_{row.proto}_{row.tls}_{row.payload}'
            rec.update(collect_host_metrics(case))
            rec.update(parse_sweep_txt(case))
            sweep.append(rec)
        f = read_csv(d / "fixed_load.csv", FIXED_COLS)
        for _, row in f.iterrows():
            rec = row.to_dict(); rec["sut"] = label
            rec.update({"arch": r.get("arch"), "vcpu": r.get("vcpu")})
            case = d / f'fixed_{row.target_rps}_c{row.concurrency}_{row.proto}_{row.tls}_{row.payload}'
            ms = [collect_host_metrics(x) for x in sorted(case.glob("r*")) if x.is_dir()]
            if ms:  # 多次重复取平均
                for k in {k for m in ms for k in m}:
                    vals = [m[k] for m in ms if m.get(k) is not None]
                    if vals:
                        rec[k] = max(vals) if k.endswith(("_ena_exceeded", "errors")) else sum(vals) / len(vals)
            fixed.append(rec)
    sw, fx = pd.DataFrame(sweep), pd.DataFrame(fixed)
    for df, num in ((sw, ["concurrency", "max_rps_at_slo", "vcpu", "sat_rps", "sweep_step"]
                         + [c for c in sw.columns if str(c).startswith("rps_at_p99_le_")]),
                    (fx, ["concurrency", "target_rps", "actual_rps", "p50_ms", "p99_ms", "p999_ms", "vcpu"])):
        for c in num:
            if c in df:
                df[c] = pd.to_numeric(df[c], errors="coerce")
    return sw, fx

def scen(df):
    return df["proto"].astype(str) + "/" + df["tls"].astype(str) + "/" + df["payload"].astype(str)

def scen_key(s):
    p, t, pl = s.split("/")
    return (t != "plain", p, PAYLOAD_ORDER.get(pl, 9))


# ----------------------------- 有效性检查 ------------------------------------
def validity(df, kind):
    issues = []
    for _, r in df.iterrows():
        where = f'{kind} {r["sut"]} c{int(r["concurrency"])} {r["proto"]}/{r["tls"]}/{r["payload"]}'
        for role in ["envoy", "loadgen", "nginx1", "nginx2"]:
            v = r.get(f"{role}_cpu_pct_avg")
            if v is None or pd.isna(v):
                issues.append((where, f"未解析到 {role} 的 dool 数据（文件缺失或格式无法识别），该测试点的有效性检查不完整"))
        for role in ["nginx1", "nginx2", "nginx3", "nginx4"]:
            v = r.get(f"{role}_cpu_pct_avg")
            if pd.notna(v) and v > NGINX_CPU_WARN:
                issues.append((where, f"{role} CPU 平均 {v:.0f}%（>{NGINX_CPU_WARN:.0f}%），upstream 可能是瓶颈"))
        v = r.get("loadgen_cpu_pct_avg")
        if pd.notna(v) and v > LOADGEN_CPU_WARN:
            issues.append((where, f"LoadGen CPU 平均 {v:.0f}%（>{LOADGEN_CPU_WARN:.0f}%），压测机可能是瓶颈"))
        for c in [c for c in df.columns if c.endswith("_ena_exceeded")]:
            v = r.get(c)
            if pd.notna(v) and v > 0:
                issues.append((where, f'{c.replace("_ena_exceeded", "")} 网卡 allowance_exceeded 增加 {int(v)}，网络带宽/PPS 可能先到上限'))
        v = r.get("envoy_errors")
        if pd.notna(v) and v > 0:
            issues.append((where, f"Envoy overflow/5xx/连接失败计数 {int(v)}"))
        v = r.get("lb_skew")
        if pd.notna(v) and v > 0.1:
            issues.append((where, f"两台 nginx 请求量相差 {v*100:.0f}%（>10%），负载不均"))
    return pd.DataFrame(issues, columns=["测试点", "问题"])


# ----------------------------- 图表 ------------------------------------------
def fig_b64(fig):
    buf = io.BytesIO(); fig.savefig(buf, format="png", dpi=130, bbox_inches="tight"); plt.close(fig)
    return base64.b64encode(buf.getvalue()).decode()

def chart_max_rps(sw, conc):
    d = sw[sw.concurrency == conc].copy(); d["scenario"] = scen(d)
    pv = d.pivot_table(index="scenario", columns="sut", values="max_rps_at_slo", aggfunc="max")
    pv = pv.loc[sorted(pv.index, key=scen_key)]
    fig, ax = plt.subplots(figsize=(max(8, len(pv) * 0.9), 4.5))
    pv.plot.bar(ax=ax, width=0.8)
    ax.set_title(f"Max RPS @ p99 SLO (Envoy concurrency={conc})"); ax.set_ylabel("RPS"); ax.set_xlabel("")
    ax.grid(axis="y", alpha=.3); plt.xticks(rotation=30, ha="right")
    return fig_b64(fig)

def chart_slo_ladder(sw, conc, slo_cols):
    d = sw[sw.concurrency == conc].copy(); d["scenario"] = scen(d)
    metrics = slo_cols + (["sat_rps"] if "sat_rps" in d else [])
    labels = [f"p99<={c.split('_le_')[1]}" for c in slo_cols] + (["saturation"] if "sat_rps" in d else [])
    scens = sorted(d.scenario.unique(), key=scen_key)
    fig, axes = plt.subplots(1, len(scens), figsize=(max(6, 4.5 * len(scens)), 4), squeeze=False)
    for ax, sc in zip(axes[0], scens):
        g = d[d.scenario == sc].set_index("sut")[metrics]
        g.columns = labels
        g.T.plot.bar(ax=ax, width=0.75)
        ax.set_title(sc, fontsize=10); ax.set_ylabel("RPS"); ax.grid(axis="y", alpha=.3)
        ax.tick_params(axis="x", rotation=0)
    fig.suptitle(f"Max RPS by latency target (Envoy concurrency={conc})", y=1.02)
    fig.tight_layout()
    return fig_b64(fig)

def chart_scaling(sw):
    d = sw.copy(); d["scenario"] = scen(d)
    scens = sorted(d["scenario"].unique(), key=scen_key)
    n = len(scens); cols = min(3, n); rows = (n + cols - 1) // cols
    fig, axes = plt.subplots(rows, cols, figsize=(5 * cols, 3.6 * rows), squeeze=False)
    for i, s in enumerate(scens):
        ax = axes[i // cols][i % cols]
        for sut, g in d[d.scenario == s].groupby("sut"):
            g = g.sort_values("concurrency")
            ax.plot(g.concurrency, g.max_rps_at_slo, marker="o", label=sut)
        ax.set_title(s, fontsize=10); ax.set_xlabel("Envoy concurrency"); ax.grid(alpha=.3)
        ax.set_xticks(sorted(d.concurrency.unique()))
    for j in range(n, rows * cols):
        axes[j // cols][j % cols].axis("off")
    axes[0][0].legend(fontsize=8)
    fig.suptitle("Worker scaling (Max RPS@SLO)", y=1.01)
    fig.tight_layout()
    return fig_b64(fig)

def chart_latency(fx):
    d = fx.copy(); d["scenario"] = scen(d)
    pv = d.pivot_table(index="scenario", columns="sut", values="p99_ms", aggfunc="mean")
    pv = pv.loc[sorted(pv.index, key=scen_key)]
    fig, ax = plt.subplots(figsize=(max(8, len(pv) * 0.9), 4.5))
    pv.plot.bar(ax=ax, width=0.8)
    rps = int(d.target_rps.iloc[0]) if len(d) else 0
    ax.set_title(f"p99 latency @ fixed {rps:,} RPS (lower is better)"); ax.set_ylabel("ms"); ax.set_xlabel("")
    ax.grid(axis="y", alpha=.3); plt.xticks(rotation=30, ha="right")
    return fig_b64(fig)


# ----------------------------- 表格 ------------------------------------------
def ratio_table(df, value, baseline):
    d = df.copy(); d["scenario"] = scen(d)
    pv = d.pivot_table(index=["scenario", "concurrency"], columns="sut", values=value, aggfunc="max")
    pv = pv.loc[sorted(pv.index, key=lambda k: (scen_key(k[0]), k[1]))]
    out = pv.copy()
    if baseline and baseline in pv.columns:
        for c in pv.columns:
            if c == baseline:
                continue
            r = pv[c] / pv[baseline]
            out[f"{c} vs {baseline}"] = r
    return pv, out

def style_html(out, baseline, decimals=0, higher_better=True):
    def cell(v, col):
        if pd.isna(v):
            return "<td class='na'>-</td>"
        if " vs " in str(col):
            good = (v >= 1) if higher_better else (v <= 1)
            cls = "good" if good else "bad"
            return f"<td class='{cls}'>{v:.2f}x</td>"
        return f"<td>{v:,.{decimals}f}</td>"
    h = ["<table><tr><th>场景</th><th>conc</th>" + "".join(f"<th>{c}</th>" for c in out.columns) + "</tr>"]
    for idx, row in out.iterrows():
        sc, cc = idx if isinstance(idx, tuple) else (idx, "")
        h.append(f"<tr><td>{sc}</td><td>{cc}</td>" + "".join(cell(row[c], c) for c in out.columns) + "</tr>")
    h.append("</table>")
    return "\n".join(h)

def price_perf(sw, prices, baseline):
    if sw.empty or not prices:
        return None
    top = sw.concurrency.max()
    d = sw[sw.concurrency == top].copy(); d["scenario"] = scen(d)
    d["base_type"] = d["sut"].str.split("@").str[0]
    d["usd_per_hour"] = d["base_type"].map(prices)
    d = d.dropna(subset=["usd_per_hour"])
    if d.empty:
        return None
    d["rps_per_usd_hr"] = d.max_rps_at_slo / d.usd_per_hour
    pv = d.pivot_table(index="scenario", columns="sut", values="rps_per_usd_hr", aggfunc="max")
    pv = pv.loc[sorted(pv.index, key=scen_key)]
    if baseline in pv.columns:
        for c in list(pv.columns):
            if c != baseline and " vs " not in c:
                pv[f"{c} vs {baseline}"] = pv[c] / pv[baseline]
    return pv, top


# ----------------------------- 主流程 ----------------------------------------
CSS = """
body{font-family:-apple-system,"PingFang SC",Segoe UI,sans-serif;margin:24px 40px;color:#222;max-width:1400px}
h1{font-size:22px}h2{font-size:18px;border-bottom:2px solid #f90;padding-bottom:4px;margin-top:36px}
table{border-collapse:collapse;font-size:13px;margin:10px 0}th,td{border:1px solid #ddd;padding:4px 10px;text-align:right}
th{background:#232f3e;color:#fff}td:first-child{text-align:left}.good{background:#e6f4ea;color:#137333;font-weight:600}
.bad{background:#fce8e6;color:#c5221f;font-weight:600}.na{color:#aaa}.warn{color:#b06000}.note{color:#666;font-size:12px}
img{max-width:100%;border:1px solid #eee;margin:8px 0}
h4{font-size:14px;margin:14px 0 4px}h3{font-size:15px;margin:22px 0 6px}
.missing{background:#fff8e1;border-left:4px solid #f9a825;padding:8px 12px;margin:8px 0;font-size:13px;line-height:1.7}
code{background:#f3f3f3;padding:1px 5px;border-radius:3px;font-size:12px}
"""

SKIPPED = []   # 本次未生成的章节，最后打印到终端

def missing_html(num, title, need, how):
    """缺数据的章节：保留标题，说明缺什么、怎么补"""
    SKIPPED.append(f"{num}. {title}")
    return (f"<h2>{num}. {title}</h2><div class='missing'><b>本节未生成：</b>{need}<br>"
            f"<b>如何补充：</b>{how}</div>")

def partial_html(what, labels):
    return (f"<div class='missing'><b>部分机型缺数据：</b>{'、'.join(sorted(labels))} 没有{what}，"
            "表中对应列为空，比值不可用</div>")

def main():
    ap = argparse.ArgumentParser(description="Envoy benchmark 结果解析与机型对比")
    ap.add_argument("results", help="fetch 回来的 results 目录")
    ap.add_argument("--baseline", help="基线机型（比值 = 其他机型 / 基线），如 c7i.2xlarge")
    ap.add_argument("--prices", help="价格 CSV：instance_type,usd_per_hour")
    ap.add_argument("--out", default=None, help="输出目录，默认 results 目录")
    ap.add_argument("--all-runs", action="store_true", help="同一 SUT 的多次运行全部保留")
    ap.add_argument("--include-smoke", action="store_true", help="把 _smoke 冒烟结果也纳入报告（默认排除）")
    ap.add_argument("--bits-input", action="store_true", help="dool 采集时没加 --bytes（网络单位为 bits/s）")
    ap.add_argument("--slos", default="1,2,5", help="多档 p99 SLO（ms），逗号分隔，默认 1,2,5")
    a = ap.parse_args()
    global SLO_LIST
    SLO_LIST = [float(x) for x in str(a.slos).split(",") if x.strip()]
    global BYTES_MODE
    BYTES_MODE = not a.bits_input

    runs = load_runs(a.results, a.all_runs, a.include_smoke)
    sw, fx = build_frames(runs)
    suts = sorted({r["sut"] for r in runs})
    baseline = a.baseline or next((s for s in suts if re.search(r"\d+[ia]\.", s)), suts[0])
    prices = {}
    if a.prices:
        p = pd.read_csv(a.prices)
        prices = dict(zip(p.iloc[:, 0].astype(str), p.iloc[:, 1].astype(float)))
    out_dir = Path(a.out or a.results); out_dir.mkdir(parents=True, exist_ok=True)

    print(f"找到 {len(runs)} 次运行：{', '.join(suts)}；基线 = {baseline}")
    html = [f"<html><head><meta charset='utf-8'><title>Envoy Benchmark 对比</title><style>{CSS}</style></head><body>",
            "<h1>Envoy L7 Proxy Benchmark 机型对比</h1>"]
    # 环境
    html.append("<h2>1. 测试环境</h2><table><tr><th>SUT</th><th>架构</th><th>vCPU</th><th>Envoy 镜像</th><th>结果目录</th></tr>")
    for r in sorted(runs, key=lambda x: x["sut"]):
        html.append(f"<tr><td>{r['sut']}</td><td>{r.get('arch','')}</td><td>{r.get('vcpu','')}</td>"
                    f"<td>{r.get('envoy_image','')}</td><td>{r['run']}</td></tr>")
    html.append("</table>")
    imgs = {r.get("envoy_image") for r in runs if r.get("envoy_image")}
    if len(imgs) > 1:
        html.append(f"<p class='warn'>⚠ 各机型 Envoy 镜像不一致：{', '.join(imgs)}，结果不可直接对比</p>")

    xl = {}
    # 吞吐
    if not sw.empty:
        top = int(sw.concurrency.max())
        all_labels_sw = set(sw.sut)
        html.append("<h2>2. 吞吐上限：Max RPS @ p99 SLO（越高越好）</h2>")
        html.append(f"<img src='data:image/png;base64,{chart_max_rps(sw, top)}'>")
        pv, out = ratio_table(sw, "max_rps_at_slo", baseline)
        slo_run = sorted({str(x) for x in sw.get("slo_p99_ms", pd.Series(dtype=str)).dropna()}) or ["sweep 设定值"]
        html.append(f"<h3>2.1 Max RPS @ sweep 停止 SLO（p99 ≤ {', '.join(slo_run)} ms）</h3>")
        html.append(style_html(out, baseline))
        xl["max_rps_at_slo"] = out

        # 2.2 饱和吞吐
        if "sat_rps" in sw and sw.sat_rps.notna().any():
            _, out = ratio_table(sw, "sat_rps", baseline)
            html.append("<h3>2.2 饱和吞吐：sweep 中实际达到的最大 RPS（越高越好）</h3>"
                        "<p class='note'>反映 CPU 打满时的处理能力，不考虑延迟。"
                        "标 * 的测试点 sweep 是因为 p99 超过 SLO 停下的，没有真正压到饱和，数值只是下限</p>")
            unsat = sw[(sw.saturated == False) & sw.sat_rps.notna()] if "saturated" in sw else sw.iloc[0:0]
            tbl = style_html(out, baseline)
            for _, r in unsat.iterrows():   # 在未饱和的格子后面标 *
                v = f"{r.sat_rps:,.0f}"
                tbl = tbl.replace(f"<td>{v}</td>", f"<td>{v} *</td>", 1)
            html.append(tbl)
            xl["saturation_rps"] = out
        else:
            html.append(missing_html("2.2", "饱和吞吐", "没有找到 <code>sweep_*/sweep.txt</code>",
                                     "确认 fetch 时把 sweep_* 目录完整拉回来了"))

        # 2.3 多档 SLO
        run_slos = [float(x) for x in sw.get("slo_p99_ms", pd.Series(dtype=str)).dropna()]
        slo_cap = min(run_slos) if run_slos else float("inf")   # sweep 在这个 SLO 停下，更宽的阈值数据不完整
        slo_cols = [f"rps_at_p99_le_{x:g}ms" for x in SLO_LIST
                    if f"rps_at_p99_le_{x:g}ms" in sw and x <= slo_cap]
        if slo_cols:
            step = sw.sweep_step.dropna().max() if "sweep_step" in sw else None
            html.append("<h3>2.3 不同延迟要求下的最大 RPS（越高越好）</h3>"
                        "<p class='note'>按 sweep 各档位重新判定：从低档往上，第一次 p99 超过阈值、实际 RPS 不到目标 95% "
                        "或出现错误之前的最后一档。"
                        + (f"精度受 sweep 步长限制（本次 {step:,.0f} RPS）。" if step else "")
                        + "阈值大于 sweep 设定的 SLO 时结果不完整，不展示</p>")
            for c in slo_cols:
                x = float(c.split("_le_")[1].rstrip("ms"))
                _, out = ratio_table(sw, c, baseline)
                html.append(f"<h4>p99 ≤ {x:g} ms</h4>" + style_html(out, baseline))
                xl[f"rps_p99_le_{x:g}ms"] = out
            html.append(f"<img src='data:image/png;base64,{chart_slo_ladder(sw, top, slo_cols)}'>")
        if sw.concurrency.nunique() > 1:
            html.append("<h2>3. worker 数扩展性</h2>")
            html.append(f"<img src='data:image/png;base64,{chart_scaling(sw)}'>")
            d = sw.copy()
            base1 = d[d.concurrency == d.concurrency.min()].set_index(["sut", "proto", "tls", "payload"]).max_rps_at_slo
            d["scaling_eff"] = d.apply(lambda r: r.max_rps_at_slo / (base1.get((r.sut, r.proto, r.tls, r.payload), float("nan"))
                                        * r.concurrency / d.concurrency.min()), axis=1)
            _, eff = ratio_table(d[d.concurrency == top], "scaling_eff", None)
            html.append(f"<p class='note'>扩展效率 = RPS(c={top}) ÷ (RPS(c={int(d.concurrency.min())}) × {top // int(d.concurrency.min())})，1.0 为完全线性</p>")
            html.append(style_html(eff, None, 2))
            xl["scaling_efficiency"] = eff
        else:
            concs = sorted({int(x) for x in sw.concurrency.dropna()})
            html.append(missing_html(3, "worker 数扩展性",
                f"需要 sweep 至少包含 2 种 Envoy concurrency，本次只有 <code>{concs}</code>",
                '<code>ENVOY_CONCURRENCY_LIST="1 2 4 8" ./envoy_benchmark.sh sweep</code>；'
                "报告默认每个机型只取最新一次运行，分开跑的话出报告时加 <code>--all-runs</code>"))
        # CPU 效率
        has_cpu = ("envoy_cpu_pct_avg" in sw and sw.envoy_cpu_pct_avg.notna().any()
                   and "vcpu" in sw and sw.vcpu.notna().any())
        if has_cpu:
            lack = all_labels_sw - set(sw[sw.envoy_cpu_pct_avg.notna()].sut)
            if lack:
                html.append(partial_html("Envoy 的 dool CPU 数据", lack))
            d = sw[sw.concurrency == top].copy()
            busy_vcpu = d.envoy_cpu_pct_avg / 100 * d.vcpu
            d["rps_per_busy_vcpu"] = d.max_rps_at_slo / busy_vcpu
            d["cpu_us_per_req"] = busy_vcpu * 1e6 / d.max_rps_at_slo
            html.append("<h2>4. CPU 效率（sweep 最佳 RPS 点的 Envoy 稳态 CPU）</h2>")
            html.append(f"<p class='note'>concurrency={top}。每请求 CPU 时间 = 实际忙碌 vCPU × 10⁶ ÷ RPS，"
                        "与机型规格大小无关，最适合跨架构对比</p>")
            _, out = ratio_table(d, "cpu_us_per_req", baseline)
            html.append("<h3>每请求 CPU 时间 µs（越低越好）</h3>" + style_html(out, baseline, 1, higher_better=False))
            xl["cpu_us_per_req"] = out
            _, out = ratio_table(d, "rps_per_busy_vcpu", baseline)
            html.append("<h3>每个实际使用的 vCPU 承载的 RPS（越高越好）</h3>" + style_html(out, baseline))
            xl["rps_per_busy_vcpu"] = out
            if "envoy_sys_share" in d and d.envoy_sys_share.notna().any():
                d["sys_share_pct"] = d.envoy_sys_share * 100
                _, out = ratio_table(d, "sys_share_pct", None)
                html.append("<h3>Envoy CPU 中 sys（内核网络栈）占比 %</h3>"
                            "<p class='note'>sys 占比高说明内核收发包开销大，可关注 IRQ 亲和、RPS/RFS、ENA 队列数</p>"
                            + style_html(out, None, 1))
                xl["envoy_sys_share_pct"] = out
        else:
            html.append(missing_html(4, "CPU 效率",
                "没有解析到 Envoy 的 dool CPU 数据（<code>sweep_*/dool_envoy.txt</code> 缺失或格式无法识别），"
                "或 <code>meta.txt</code> 里缺少 <code>[envoy] ... NvCPU</code> 这一行",
                "检查结果目录里的 <code>dool_envoy.txt</code> 和 <code>meta.txt</code>；"
                "可以用 <code>python3 -c 'exec(open(\"envoy_bench_report.py\").read()); print(parse_dool(\"&lt;文件&gt;\"))'</code> 单独测试解析"))
        # 性价比
        pp = price_perf(sw, prices, baseline)
        if pp:
            pv, t = pp
            html.append("<h2>5. 性价比：每美元/小时可承载的 RPS（越高越好）</h2>")
            html.append(f"<p class='note'>Max RPS@SLO（concurrency={t}）÷ On-Demand 小时价，价格来自 {a.prices}</p>")
            html.append(style_html(pv, baseline))
            xl["price_performance"] = pv
            lack = {x.split("@")[0] for x in all_labels_sw} - set(prices)
            if lack:
                html.append(partial_html("价格", lack))
        elif not prices:
            html.append(missing_html(5, "性价比：每美元/小时可承载的 RPS",
                "运行时没有传 <code>--prices</code>",
                "新建 <code>prices.csv</code>，两列 <code>instance_type,usd_per_hour</code>，"
                "按测试 Region 的 On-Demand 价格填写，然后加 <code>--prices prices.csv</code> 重新生成"))
        else:
            html.append(missing_html(5, "性价比：每美元/小时可承载的 RPS",
                f"价格表里没有这些机型：<code>{', '.join(sorted({x.split('@')[0] for x in all_labels_sw}))}</code>",
                f"在 <code>{a.prices}</code> 里补上对应机型的价格，机型名要和 meta 里的 <code>sut=</code> 完全一致"))

    else:
        html.append(missing_html("2–5", "吞吐上限 / 扩展性 / CPU 效率 / 性价比",
            "没有找到 <code>max_rps_at_slo.csv</code>，本次没有跑 sweep",
            "<code>./envoy_benchmark.sh sweep</code>（或 <code>bench</code> / <code>batch</code>）"))

    all_labels = set(sw.sut) if not sw.empty else set()
    all_labels |= set(fx.sut) if not fx.empty else set()

    # 固定负载
    if not fx.empty:
        lack = all_labels - set(fx.sut)
        if lack:
            html.append(partial_html("固定负载数据", lack))
        html.append("<h2>6. 固定负载下的延迟与 CPU（越低越好）</h2>")
        html.append(f"<img src='data:image/png;base64,{chart_latency(fx)}'>")
        if "envoy_cpu_pct_avg" in fx and fx.vcpu.notna().any():
            fx["cpu_us_per_req"] = fx.envoy_cpu_pct_avg / 100 * fx.vcpu * 1e6 / fx.actual_rps
        for metric, title in [("p50_ms", "p50 (ms)"), ("p99_ms", "p99 (ms)"), ("p999_ms", "p999 (ms)"),
                              ("envoy_cpu_pct_avg", "Envoy CPU 平均 (%)"), ("cpu_us_per_req", "每请求 CPU 时间 (µs)")]:
            if metric in fx and fx[metric].notna().any():
                _, out = ratio_table(fx, metric, baseline)
                html.append(f"<h3>{title}</h3>" + style_html(out, baseline, 2, higher_better=False))
                xl[f"fixed_{metric}"] = out
        under = fx[fx.actual_rps < fx.target_rps * 0.95]
        if len(under):
            html.append("<p class='warn'>⚠ 以下测试点的实际 RPS 不到目标的 95%，延迟数据偏乐观或机型已过载：</p>")
            html.append(under[["sut", "concurrency", "proto", "tls", "payload", "target_rps", "actual_rps"]].to_html(index=False))

    else:
        html.append(missing_html(6, "固定负载下的延迟与 CPU",
            "没有找到 <code>fixed_load.csv</code>，本次只跑了 sweep，没有跑固定负载测试",
            "<code>ENVOY_CONCURRENCY_LIST=8 FIXED_RPS=70000 REPEAT=3 ./envoy_benchmark.sh fixed</code>；"
            "所有机型要用同一个 <code>FIXED_RPS</code>，建议选在较弱机型的延迟拐点之后、较强机型的线性区内"))

    # 有效性
    html.append("<h2>7. 有效性检查</h2>")
    issues = pd.concat([validity(sw, "sweep") if not sw.empty else pd.DataFrame(),
                        validity(fx, "fixed") if not fx.empty else pd.DataFrame()], ignore_index=True)
    if issues.empty:
        html.append("<p class='good' style='display:inline-block;padding:4px 10px'>✔ 未发现 upstream / LoadGen / 网卡 / Envoy 错误方面的问题，瓶颈在 Envoy</p>")
    else:
        html.append(f"<p class='warn'>共 {len(issues)} 项，命中的测试点需谨慎解读：</p>" + issues.to_html(index=False))
    html.append(f"<p class='note'>检查阈值：nginx CPU &gt; {NGINX_CPU_WARN:.0f}%，LoadGen CPU &gt; {LOADGEN_CPU_WARN:.0f}%，"
                "ENA allowance_exceeded 增加，Envoy overflow/5xx &gt; 0，两台 nginx 请求量相差 &gt; 10%</p>")
    html.append("</body></html>")

    rpt = out_dir / "envoy_bench_report.html"
    rpt.write_text("\n".join(html), encoding="utf-8")
    xlsx = out_dir / "envoy_bench_summary.xlsx"
    with pd.ExcelWriter(xlsx) as w:
        for name, df in xl.items():
            df.to_excel(w, sheet_name=name[:31])
        if not sw.empty: sw.to_excel(w, sheet_name="raw_sweep", index=False)
        if not fx.empty: fx.to_excel(w, sheet_name="raw_fixed", index=False)
        if not issues.empty: issues.to_excel(w, sheet_name="validity", index=False)
    print(f"报告: {rpt}\n明细: {xlsx}\n有效性问题: {len(issues)} 项")
    if SKIPPED:
        print("未生成的章节（报告里有说明和补充方法）: " + "；".join(SKIPPED))

if __name__ == "__main__":
    main()
