"""Command line (spec Section 7.1).

    python -m flatubi run --config config.yaml [--scenario phase1] [--no-mtr]
    python -m flatubi solve-rate --config config.yaml
    python -m flatubi compare --configs a.yaml b.yaml
    python -m flatubi baseline-check --config config.yaml
    python -m flatubi behavior --config configs/v3.yaml --scenario v3_step5
"""

from __future__ import annotations

import argparse
import pickle
import sys
import time
from pathlib import Path

import pandas as pd

from flatubi.config import load_config
from flatubi.config_v2 import V2_SCENARIOS, V3_SCENARIOS

SCENARIO_CHOICES = ["steady_state", "phase1", "custom", *V2_SCENARIOS, *V3_SCENARIOS]
from flatubi.run import ROOT


def _log(msg: str) -> None:
    print(msg, flush=True)


def out_dir_for(cfg: dict, scenario: str | None) -> Path:
    """outputs/<scenario>_<year>/, or outputs/<output_name>/ if the config sets it."""
    scen = scenario or cfg.get("scenario", "steady_state")
    name = cfg.get("output_name") or f"{scen}_{cfg.get('year', 2026)}"
    return ROOT / cfg.get("output_dir", "outputs") / name


def _apply_overrides(cfg: dict, args) -> dict:
    """--flat-rate and --output-name from the command line win over the config."""
    if getattr(args, "flat_rate", None) is not None:
        cfg["tax"]["flat_rate"] = float(args.flat_rate)
    if getattr(args, "output_name", None):
        cfg["output_name"] = args.output_name
    return cfg


def _run(cfg_path: str, scenario: str | None, mtr: bool, args=None):
    from flatubi import run as runmod

    cfg = _apply_overrides(load_config(cfg_path), args)
    res = runmod.run(cfg, scenario=scenario, mtr=mtr, log=_log)
    out_dir = out_dir_for(cfg, res.policy.scenario)
    out_dir.mkdir(parents=True, exist_ok=True)
    with open(out_dir / "result.pkl", "wb") as f:
        pickle.dump(res, f)
    tables, solve, path = _finish(res, out_dir)
    return res, tables, solve, path


def _finish(res, out_dir):
    """Tables, solver and report from a finished run (no simulation)."""
    from flatubi import outputs, report, solver

    solve = solver.solve_rate(res)
    if outputs.is_v2(res) and solve.converged:
        # Spec v2: everything, including poverty, is exact at any rate, so all
        # tables are at the revenue-neutral rate. The run-rate budget is kept.
        run_budget = outputs.budget_table(res)
        mismatch = outputs.check_poverty_recompute(res)
        res = outputs.with_rate(res, solve.rate)
        res.meta["poverty_check_mismatch"] = mismatch
        tables = outputs.all_tables(res)
        tables["budget_at_run_rate"] = run_budget
        path = report.write_outputs(res, tables, solve, out_dir)
        return tables, solve, path
    tables = outputs.all_tables(res)
    if solve.converged:
        at = outputs.with_rate(res, solve.rate)
        h = outputs.household_frame(at)
        tables["distribution_decile_at_solved_rate"] = outputs.distribution_by_decile(h)
        tables["losers_at_solved_rate"] = outputs.biggest_losers(h)
        tables["budget_at_solved_rate"] = outputs.budget_table(at)
    path = report.write_outputs(res, tables, solve, out_dir)
    return tables, solve, path


def cmd_run(args) -> int:
    t = time.time()
    res, tables, solve, path = _run(args.config, args.scenario, not args.no_mtr, args)
    b = tables["budget"].set_index("item")
    _log("")
    _log(tables["budget"].to_string(index=False))
    _log("")
    _log(f"Net budget effect: {b.loc['Net budget effect (revenue minus spending)', 'difference']:+,.1f} B")
    _log(f"Revenue-neutral rate: {solve.rate_pct:.2f}% (converged: {solve.converged})")
    _log(f"Report: {path}  ({time.time() - t:.0f}s)")
    return 0


def _load_or_run(cfg_path: str, scenario: str | None):
    cfg = load_config(cfg_path)
    pkl = out_dir_for(cfg, scenario) / "result.pkl"
    if pkl.exists():
        with open(pkl, "rb") as f:
            res = pickle.load(f)
        # Use the current config's solver, corporate and behavior settings.
        res.policy.raw = cfg
        if res.policy.flat_rate == float(cfg["tax"]["flat_rate"]):
            return res
    from flatubi import run as runmod

    return runmod.run(cfg, scenario=scenario, mtr=False, log=_log)


def cmd_report(args) -> int:
    cfg = load_config(args.config)
    out_dir = out_dir_for(cfg, args.scenario)
    with open(out_dir / "result.pkl", "rb") as f:
        res = pickle.load(f)
    flat = res.policy.flat_rate
    res.policy.raw = cfg
    if float(cfg["tax"]["flat_rate"]) != flat:
        _log(f"Note: the saved run used flat_rate {flat}; the config now says {cfg['tax']['flat_rate']}.")
    _, solve, path = _finish(res, out_dir)
    _log(f"Report: {path}")
    return 0


def cmd_behavior(args) -> int:
    """Spec v2/v3: the saved static run again, with the rough work response
    (outputs.work_response_v2). No new simulation: it needs the result.pkl
    of `run` (with MTRs) and takes seconds. Writes <output_dir>_behavior/."""
    cfg = load_config(args.config)
    src = out_dir_for(cfg, args.scenario)
    with open(src / "result.pkl", "rb") as f:
        res = pickle.load(f)
    if "mtr" not in res.reform.person or "mtr" not in res.baseline.person:
        _log(f"{src}/result.pkl has no MTRs (run without --no-mtr): no work response.")
        return 1
    b = cfg.setdefault("behavior", {})
    b["enabled"] = True
    for key, value in [
        ("elasticity_low_income", args.e_low),
        ("elasticity_high_income", args.e_high),
        ("elasticity_income", args.e_income),
    ]:
        if value is not None:
            b[key] = value
    res.policy.raw = cfg
    name = src.name if not args.output_name else args.output_name
    out_dir = ROOT / (args.output_dir or f"{cfg.get('output_dir', 'outputs')}_behavior") / name
    out_dir.mkdir(parents=True, exist_ok=True)
    tables, solve, path = _finish(res, out_dir)
    budget = tables["budget"].set_index("item")
    earn = budget.loc["Work response: change in earnings", "difference"] if "Work response: change in earnings" in budget.index else float("nan")
    _log(
        f"Scenario {res.policy.scenario}: elasticities low {b.get('elasticity_low_income', 0.25)}, "
        f"high {b.get('elasticity_high_income', 0.5)}, income {b.get('elasticity_income', 0.0)}"
    )
    _log(f"Revenue-neutral rate with the work response: {solve.rate_pct:.2f}% (converged: {solve.converged})")
    _log(f"Change in earnings at that rate: {earn:+,.1f} B")
    _log(f"Report: {path}")
    return 0 if solve.converged else 1


def cmd_solve(args) -> int:
    from flatubi import solver

    res = _load_or_run(args.config, args.scenario)
    s = solver.solve_rate(res, target=args.target)
    _log(f"Scenario {res.policy.scenario} {res.policy.year}: target {s.target_billions:,.0f} B")
    _log(f"Revenue-neutral flat rate: {s.rate_pct:.2f}%  (net budget {s.net_budget_billions:+,.2f} B, {s.steps} steps, converged {s.converged})")
    return 0 if s.converged else 1


def cmd_compare(args) -> int:
    from flatubi import outputs, solver

    rows = []
    for path in args.configs:
        res = _load_or_run(path, None)
        t = outputs.all_tables(res)
        b = t["budget"].set_index("item")
        pov = t["poverty"].set_index("group")
        s = solver.solve_rate(res)
        rows.append(
            {
                "config": path,
                "scenario": res.policy.scenario,
                "flat_rate_pct": 100 * res.policy.flat_rate,
                "net_budget_B": b.loc["Net budget effect (revenue minus spending)", "difference"],
                "revenue_neutral_rate_pct": s.rate_pct if s.converged else None,
                "net_transfer_B": b.loc["Net transfer: UBI minus flat tax, where positive", "reform"],
                "ubi_cost_B": b.loc["UBI (gross)", "reform"],
                "poverty_change_pp": pov.loc["All people", "poverty_change_pp"],
                "child_poverty_change_pp": pov.loc["Children (under 18)", "poverty_change_pp"],
                "gini_change": t["inequality"].change.iloc[0],
            }
        )
    df = pd.DataFrame(rows)
    _log(df.to_string(index=False))
    out = ROOT / "outputs" / "compare.csv"
    df.to_csv(out, index=False)
    _log(f"Wrote {out}")
    return 0


def cmd_baseline(args) -> int:
    from flatubi import outputs
    from flatubi.config import resolve
    from flatubi.run import RunResult, run_baseline

    cfg = load_config(args.config)
    pol = resolve(cfg)
    base = run_baseline(cfg, pol.year, mtr=False, log=_log)
    fake = RunResult(pol, base, base)
    _log(outputs.aggregate_checks(fake).to_string(index=False))
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="flatubi", description="Flat tax + UBI microsimulation")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run", help="run one scenario and write outputs/<scenario>_<year>/")
    r.add_argument("--config", default="config.yaml")
    r.add_argument("--scenario", choices=SCENARIO_CHOICES)
    r.add_argument("--no-mtr", action="store_true", help="skip marginal tax rates (faster)")
    r.add_argument("--flat-rate", type=float, help="override tax.flat_rate (e.g. 0.33)")
    r.add_argument("--output-name", help="write to <output_dir>/<output-name>/")
    r.set_defaults(fn=cmd_run)
    s = sub.add_parser("solve-rate", help="find the revenue-neutral flat rate")
    s.add_argument("--config", default="config.yaml")
    s.add_argument("--scenario", choices=SCENARIO_CHOICES)
    s.add_argument("--target", type=float, default=None, help="net budget target, $ billions")
    s.set_defaults(fn=cmd_solve)
    c = sub.add_parser("compare", help="compare several configs")
    c.add_argument("--configs", nargs="+", required=True)
    c.set_defaults(fn=cmd_compare)
    rp = sub.add_parser("report", help="rebuild tables and report.html from the saved run")
    rp.add_argument("--config", default="config.yaml")
    rp.add_argument("--scenario", choices=SCENARIO_CHOICES)
    rp.set_defaults(fn=cmd_report)
    bh = sub.add_parser("behavior", help="saved run again with the rough work response (spec v2/v3)")
    bh.add_argument("--config", default="configs/v3.yaml")
    bh.add_argument("--scenario", choices=SCENARIO_CHOICES)
    bh.add_argument("--e-low", type=float, help="substitution elasticity, earnings up to the threshold")
    bh.add_argument("--e-high", type=float, help="substitution elasticity, earnings above the threshold")
    bh.add_argument("--e-income", type=float, help="income elasticity (negative, for example -0.05)")
    bh.add_argument("--output-dir", help="default: <output_dir>_behavior, for example outputs/v3_behavior")
    bh.add_argument("--output-name", help="folder name in the output dir (default: <scenario>_<year>)")
    bh.set_defaults(fn=cmd_behavior)
    b = sub.add_parser("baseline-check", help="print baseline totals against published totals")
    b.add_argument("--config", default="config.yaml")
    b.set_defaults(fn=cmd_baseline)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
