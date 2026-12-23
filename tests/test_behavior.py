"""Fast tests of the rough work response for spec v3 (no simulation)."""

from __future__ import annotations

import copy

import numpy as np
import pytest

from flatubi import outputs, solver
from flatubi.config import load_config, resolve

from conftest import ROOT
from test_outputs import fake_result

HH_COLUMNS = [
    "income_tax", *outputs.FEDERAL_PAYROLL, *outputs.EMPLOYER_PAYROLL, "unemployment_compensation",
    "social_security", "basic_income", "flatubi_simple_eitc", "snap", "tanf", "wic", "housing_assistance",
    "aca_ptc", "ssi", "medicaid", "chip", "medicare_cost", "free_school_meals", "reduced_price_school_meals",
    "eitc", "ctc", "household_state_income_tax",
]


def v3_result(behavior: dict | None = None):
    res = fake_result()
    cfg = load_config(ROOT / "configs" / "v3.yaml")
    if behavior is not None:
        cfg["behavior"].update(behavior)
    res.policy = resolve(cfg, "v3_step5")
    res.policy.raw = cfg
    for frame in [res.baseline.household, res.reform.household]:
        for c in HH_COLUMNS:
            if c not in frame:
                frame[c] = 0.0
    p = res.reform.person
    p["flatubi_dividend_credit"] = 0.0
    p["flatubi_flat_tax"] = res.policy.flat_rate * p.flatubi_broad_income.clip(lower=0)
    p["mtr"] = np.where(p.employment_income > 0, res.policy.flat_rate, np.nan)
    hr = res.reform.household
    tax = p.groupby("household_id").flatubi_flat_tax.sum()
    hr["flat_tax"] = hr.household_id.map(tax).to_numpy()
    hr["flatubi_flat_tax"] = hr.flat_tax
    hr["household_net_income"] = hr.household_market_income + hr.basic_income - hr.flat_tax
    return res


def test_off_changes_nothing():
    res = v3_result()
    d, other = outputs.work_response_v2(res, 0.35)
    assert not d.any() and not other.any()
    a = outputs.with_rate_v2(res, 0.35, poverty=False)
    b = outputs.with_rate_v2(res, 0.35, poverty=False, behavior=False)
    assert np.allclose(a.reform.household.household_net_income, b.reform.household.household_net_income)


def test_substitution_only_matches_formula():
    res = v3_result({"enabled": True, "elasticity_income": 0.0})
    rate = 0.40
    d, other = outputs.work_response_v2(res, rate)
    p, b = res.reform.person, res.baseline.person
    w = p.employment_income > 0
    ratio = (1 - rate) / (1 - 0.30)  # baseline MTR 0.30 in the fake data
    e = np.where(p.employment_income > 200000, 0.5, 0.25)
    expected = np.where(w, p.employment_income * (ratio**e - 1), 0)
    assert np.allclose(d, expected)
    # MTR = flat rate: nothing is lost to other taxes or benefits.
    assert np.allclose(other, 0)
    assert (d[w] < 0).all()  # a higher MTR than today: less work


def test_income_effect_lowers_earnings_when_income_rises():
    sub = v3_result({"enabled": True, "elasticity_income": 0.0})
    both = v3_result({"enabled": True, "elasticity_income": -0.05})
    d0, _ = outputs.work_response_v2(sub, 0.30)
    d1, _ = outputs.work_response_v2(both, 0.30)
    hb = sub.baseline.household.set_index("household_id").household_net_income
    hr = sub.reform.household.set_index("household_id").household_net_income
    gain = sub.reform.person.household_id.map(hr - hb).to_numpy() > 0
    w = sub.reform.person.employment_income.to_numpy() > 0
    assert (d1[gain & w] < d0[gain & w]).all()


def test_behavior_raises_the_revenue_neutral_rate():
    static = v3_result()
    beh = v3_result({"enabled": True})
    s0 = solver.solve_rate(static, target=0)
    s1 = solver.solve_rate(beh, target=0)
    assert s0.converged and s1.converged
    assert s1.rate > s0.rate
    at = outputs.with_rate(beh, s1.rate)
    b = outputs.budget_table_v2(at).set_index("item")
    assert b.loc["Net budget effect (revenue minus spending)", "difference"] == pytest.approx(0, abs=0.2)
    assert b.loc["Work response: change in earnings", "difference"] < 0


def test_net_income_moves_with_earnings_after_tax():
    res = v3_result({"enabled": True})
    rate = 0.38
    static = outputs.with_rate_v2(res, rate, poverty=False, behavior=False)
    beh = outputs.with_rate_v2(res, rate, poverty=False)
    p = beh.reform.person
    keep = p.flatubi_behavior_earnings * (1 - rate) - p.flatubi_behavior_other
    by_hh = keep.groupby(p.household_id).sum()
    diff = (beh.reform.household.household_net_income - static.reform.household.household_net_income).to_numpy()
    assert np.allclose(diff, beh.reform.household.household_id.map(by_hh).fillna(0).to_numpy())


def test_poverty_check_ignores_behavior():
    res = v3_result({"enabled": True})
    copy.copy(res)
    assert outputs.with_rate_v2(res, res.policy.flat_rate, behavior=False).meta["behavior"] is False
