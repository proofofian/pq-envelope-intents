"""Unit tests for agent/policy.py: no chain, no devnet.

Run from the repository root:  python3 -m unittest discover -s agent/tests -t .
"""

import unittest

from agent.policy import (
    DEADLINE_SECS, Envelope, Intent, Observation, Pool, amount_in_for_max_out, amount_out_for, decide,
    eth_share_bps, portfolio_value, precheck, precheck_batch, slippage_floor,
)

U = 10**6
E = 10**18
ETH, USDC, WBTC = 0xE7, 0x5DC, 0xB7C
POOL, POOL2, BACKUP = 0x9001, 0x9002, 0x9003
WINDOW_START, WINDOW_END = 1797206400, 1797897599
NOW = 1797208200  # 14 Dec 2026 00:30 UTC

ENV = Envelope(budget_token=USDC, c_tx=500 * U, c_cum=2_000 * U, period_secs=86400, anchor=WINDOW_START,
               max_slippage_bps=50, max_deadline_secs=600, valid_from=WINDOW_START, valid_until=WINDOW_END,
               theta=400 * U, allowed_pools=frozenset({POOL}), allowed_tokens=frozenset({ETH, USDC}),
               primary_for={BACKUP: POOL})


def pool(eth_res=100 * E, usdc_res=300_000 * U, address=POOL):
    return Pool(address, ETH, USDC, eth_res, usdc_res)


def obs(vault_eth, vault_usdc, p=None, spent=0, now=NOW):
    return Observation(now, ETH, USDC, p or pool(), vault_eth, vault_usdc, spent)


def buy(usdc_in, p=None, min_out=None, deadline=NOW + 300, via=POOL):
    p = p or pool()
    q = p.quote(USDC, usdc_in)
    return Intent(via, USDC, ETH, usdc_in, slippage_floor(q, 50) if min_out is None else min_out, deadline)


POOLS = {POOL: pool(), POOL2: pool(address=POOL2), BACKUP: pool(address=BACKUP)}


class AmmMath(unittest.TestCase):
    def test_amount_out_matches_mini_amm(self):
        # 3000 USDC/ETH pool: 300 USDC in, fee 0.3%.
        self.assertEqual(amount_out_for(300 * U, 300_000 * U, 100 * E), 99_600_698_103_990_321)
        self.assertEqual(amount_out_for(0, 300_000 * U, 100 * E), 0)

    def test_amount_in_for_max_out_is_largest_under_cap(self):
        for cap in (1, 123 * U, 500 * U, 4_999 * U):
            a = amount_in_for_max_out(cap, 100 * E, 300_000 * U)
            self.assertLessEqual(amount_out_for(a, 100 * E, 300_000 * U), cap)
            self.assertGreater(amount_out_for(a + 10**12, 100 * E, 300_000 * U), cap)
        self.assertEqual(amount_in_for_max_out(0, 100 * E, 300_000 * U), 0)

    def test_slippage_floor_matches_contract_rounding(self):
        self.assertEqual(slippage_floor(10_000, 50), 9_950)
        self.assertEqual(slippage_floor(9_999, 50), 9_949)  # 9_999 * 9_950 // 10_000


class Strategy(unittest.TestCase):
    def test_share_and_value_at_mid_price(self):
        o = obs(1 * E, 5_000 * U)
        self.assertEqual(portfolio_value(o), 8_000 * U)
        self.assertEqual(eth_share_bps(o), 3_750)

    def test_hold_inside_band(self):
        for vault_eth in (E * 45 // 30, E * 5 // 3, E * 55 // 30):  # 45%, 50%, 55% of 3000-ish
            d = decide(obs(vault_eth, 5_000 * U), ENV)
            self.assertEqual(d.action, "hold", d.reason)
            self.assertIsNone(d.intent)

    def test_buy_capped_at_c_tx(self):
        d = decide(obs(1 * E, 5_000 * U), ENV)  # 37.5% ETH, gap 1000 USDC
        self.assertEqual(d.action, "buy ETH")
        it = d.intent
        self.assertEqual((it.pool, it.token_in, it.token_out), (POOL, USDC, ETH))
        self.assertEqual(it.amount_in, ENV.c_tx)
        self.assertEqual(it.min_out, slippage_floor(pool().quote(USDC, ENV.c_tx), 50))
        self.assertEqual(it.deadline, NOW + DEADLINE_SECS)
        self.assertIn("capped", d.reason)

    def test_buy_sized_to_gap_below_cap(self):
        # 3000 USDC + 0.9 ETH (2700): total 5700, ETH 47.4% -> hold; 0.8 ETH (2400): 44.4% -> buy 300.
        d = decide(obs(8 * E // 10, 3_000 * U), ENV)
        self.assertEqual(d.action, "buy ETH")
        self.assertEqual(d.intent.amount_in, 300 * U)

    def test_buy_never_above_vault_usdc(self):
        d = decide(obs(1 * E, 200 * U), ENV)  # 93.75% ETH -> sell
        self.assertEqual(d.action, "sell ETH")
        d = decide(obs(0, 100 * U), ENV)  # all USDC, gap 50
        self.assertEqual(d.intent.amount_in, 50 * U)

    def test_sell_quote_capped_at_c_tx(self):
        d = decide(obs(3 * E, 1_000 * U), ENV)  # 9000 ETH value of 10000: gap 4000 -> cap 500
        self.assertEqual(d.action, "sell ETH")
        it = d.intent
        self.assertEqual((it.token_in, it.token_out), (ETH, USDC))
        q = pool().quote(ETH, it.amount_in)
        self.assertLessEqual(q, ENV.c_tx)
        self.assertGreater(q, ENV.c_tx - U)
        self.assertEqual(it.min_out, slippage_floor(q, 50))
        self.assertEqual(precheck(it, ENV, NOW, 0, POOLS).value, q)

    def test_decided_intents_pass_precheck(self):
        for o in (obs(1 * E, 5_000 * U), obs(8 * E // 10, 3_000 * U), obs(3 * E, 1_000 * U)):
            d = decide(o, ENV)
            self.assertIsNone(precheck(d.intent, ENV, NOW, 0, POOLS).rule)


class PreCheck(unittest.TestCase):
    def rule(self, it, now=NOW, spent=0, env=ENV, pools=POOLS):
        return precheck(it, env, now, spent, pools).rule

    def test_passes_and_reports_value(self):
        c = precheck(buy(300 * U), ENV, NOW, 0, POOLS)
        self.assertEqual((c.rule, c.value, c.over_theta), (None, 300 * U, False))

    def test_theta_goes_pending_not_refused(self):
        c = precheck(buy(450 * U), ENV, NOW, 0, POOLS)
        self.assertEqual((c.rule, c.value, c.over_theta), (None, 450 * U, True))
        c = precheck(buy(400 * U), ENV, NOW, 0, POOLS)
        self.assertFalse(c.over_theta)  # theta itself is allowed

    def test_window(self):
        self.assertEqual(self.rule(buy(10 * U, deadline=WINDOW_START - 1), now=WINDOW_START - 100), "W: window")
        self.assertEqual(self.rule(buy(10 * U, deadline=WINDOW_END + 100), now=WINDOW_END + 1), "W: window")
        self.assertIsNone(self.rule(buy(10 * U, deadline=WINDOW_END), now=WINDOW_END))

    def test_deadline_bounds(self):
        self.assertEqual(self.rule(buy(10 * U, deadline=NOW - 1)), "W: expired")
        self.assertIsNone(self.rule(buy(10 * U, deadline=NOW)))
        self.assertIsNone(self.rule(buy(10 * U, deadline=NOW + 600)))
        self.assertEqual(self.rule(buy(10 * U, deadline=NOW + 601)), "A: deadline")

    def test_amount_and_min_out(self):
        self.assertEqual(self.rule(Intent(POOL, USDC, ETH, 0, 1, NOW + 300)), "intent: amount")
        self.assertEqual(self.rule(buy(10 * U, min_out=0)), "A: min_out")

    def test_slippage_floor_boundary(self):
        floor = slippage_floor(pool().quote(USDC, 100 * U), 50)
        self.assertIsNone(self.rule(buy(100 * U, min_out=floor)))
        self.assertEqual(self.rule(buy(100 * U, min_out=floor - 1)), "A: slippage")
        self.assertEqual(self.rule(buy(100 * U, min_out=1)), "A: slippage")

    def test_pair(self):
        self.assertEqual(self.rule(Intent(POOL, USDC, WBTC, 10 * U, 1, NOW + 300)), "intent: pair")

    def test_unlisted_pool_is_m_even_with_min_out_1(self):
        # No allowed pool, so no quote and no slippage check: M comes first.
        self.assertEqual(self.rule(buy(100 * U, via=POOL2)), "M: pool")
        self.assertEqual(self.rule(buy(100 * U, via=POOL2, min_out=1)), "M: pool")

    def test_backup_pool_and_worse_price(self):
        self.assertIsNone(self.rule(buy(100 * U, via=BACKUP)))
        worse = {**POOLS, BACKUP: pool(eth_res=99 * E, address=BACKUP)}
        self.assertEqual(self.rule(buy(100 * U, via=BACKUP), pools=worse), "S: worse price")

    def test_token(self):
        env = Envelope(**{**ENV.__dict__, "allowed_tokens": frozenset({USDC})})
        self.assertEqual(self.rule(buy(10 * U), env=env), "K: token")

    def test_c_tx_before_c_cum(self):
        self.assertEqual(self.rule(buy(501 * U)), "c_tx")
        self.assertEqual(self.rule(buy(501 * U), spent=1_900 * U), "c_tx")
        self.assertEqual(precheck(buy(900 * U), ENV, NOW, 0, POOLS).value, 900 * U)

    def test_c_cum(self):
        self.assertIsNone(self.rule(buy(100 * U), spent=1_900 * U))
        self.assertEqual(self.rule(buy(101 * U), spent=1_900 * U), "c_cum")

    def test_order_window_before_everything(self):
        bad = Intent(POOL2, USDC, WBTC, 0, 0, NOW + 10_000)
        self.assertEqual(self.rule(bad, now=WINDOW_END + 1), "W: window")
        self.assertEqual(self.rule(bad), "A: deadline")

    def test_batch_accumulates_ledger_and_reserves(self):
        p = pool()
        a = buy(300 * U, p)
        b = buy(300 * U, p.after_swap(USDC, 300 * U))
        # b is quoted on the pool as a leaves it: fine after a, too low a min_out before it.
        checks = precheck_batch([a, b], ENV, NOW, 1_200 * U, POOLS)
        self.assertEqual([c.rule for c in checks], [None, None])
        checks = precheck_batch([b, a], ENV, NOW, 1_200 * U, POOLS)
        self.assertEqual([c.rule for c in checks], ["A: slippage", None])
        # the ledger carries over: 1500 + 300 fits, 1800 + 300 does not
        checks = precheck_batch([a, b], ENV, NOW, 1_500 * U, POOLS)
        self.assertEqual([c.rule for c in checks], [None, "c_cum"])

    def test_batch_pending_does_not_count(self):
        checks = precheck_batch([buy(450 * U), buy(450 * U)], ENV, NOW, 1_500 * U, POOLS)
        self.assertEqual([(c.rule, c.over_theta) for c in checks], [(None, True), (None, True)])


if __name__ == "__main__":
    unittest.main()
