"""The agent's strategy and its envelope pre-check: pure functions, no chain access.

Strategy: keep the vault's ETH and USDC near 50/50 by value at the pool's mid price. When the
ETH share is more than BAND_BPS (5 percentage points) away from 50%, propose one swap toward
50/50, sized to close the gap but never above c_tx, with min_out at the envelope's slippage
floor of the pool quote and a DEADLINE_SECS deadline.

Pre-check: `precheck` runs the same rules as Settlement `_check`, in the same order, on the
agent's own view of the chain (envelope, allow-lists, ledger, pool reserves), and returns the
first rule the intent would break, or None with the intent's value and whether it is over
theta. Settlement stays the authority; this only lets the agent leave out an intent it knows
would be refused instead of paying to find out.

All amounts are integers in token base units (USDC 6 decimals, ETH 18).
"""

from dataclasses import dataclass, field

BPS = 10_000
TARGET_BPS = 5_000  # 50% ETH by value
BAND_BPS = 500  # act when the share is more than 5 percentage points from the target
DEADLINE_SECS = 300


def amount_out_for(amount_in, reserve_in, reserve_out):
    """MiniAMM's constant-product quote with the 0.3% fee (mini_amm.cairo amount_out_for)."""
    fee_in = amount_in * 997
    return fee_in * reserve_out // (reserve_in * 1000 + fee_in)


def amount_in_for_max_out(max_out, reserve_in, reserve_out):
    """The largest amount_in whose quote is at most max_out (0 if none)."""
    if max_out <= 0:
        return 0
    if max_out >= reserve_out:
        raise ValueError("max_out must be below the output reserve")
    a = max_out * reserve_in * 1000 // ((reserve_out - max_out) * 997)
    while a > 0 and amount_out_for(a, reserve_in, reserve_out) > max_out:
        a -= 1
    return a


def slippage_floor(quote, max_slippage_bps):
    """The lowest min_out Settlement accepts for this quote (same integer rounding)."""
    return quote * (BPS - max_slippage_bps) // BPS


@dataclass(frozen=True)
class Envelope:
    """The agent's envelope as the registry stores it, plus its allow-lists."""
    budget_token: int
    c_tx: int
    c_cum: int
    period_secs: int
    anchor: int
    max_slippage_bps: int
    max_deadline_secs: int
    valid_from: int
    valid_until: int
    theta: int
    allowed_pools: frozenset = frozenset()
    allowed_tokens: frozenset = frozenset()
    primary_for: dict = field(default_factory=dict)  # backup pool -> the allowed pool naming it


@dataclass(frozen=True)
class Pool:
    address: int
    token0: int
    token1: int
    reserve0: int
    reserve1: int

    def sides(self, token_in):
        if token_in == self.token0:
            return self.reserve0, self.reserve1
        if token_in == self.token1:
            return self.reserve1, self.reserve0
        raise ValueError("token not in pool")

    def has_pair(self, token_in, token_out):
        return {token_in, token_out} == {self.token0, self.token1} and token_in != token_out

    def quote(self, token_in, amount_in):
        rin, rout = self.sides(token_in)
        return amount_out_for(amount_in, rin, rout)

    def after_swap(self, token_in, amount_in):
        out = self.quote(token_in, amount_in)
        if token_in == self.token0:
            return Pool(self.address, self.token0, self.token1, self.reserve0 + amount_in, self.reserve1 - out)
        return Pool(self.address, self.token0, self.token1, self.reserve0 - out, self.reserve1 + amount_in)


@dataclass(frozen=True)
class Intent:
    pool: int
    token_in: int
    token_out: int
    amount_in: int
    min_out: int
    deadline: int
    nonce: int = 0  # not part of a Mode B leaf; Settlement ignores it there


@dataclass(frozen=True)
class Observation:
    """What the agent sees at the start of a tick."""
    now: int
    eth: int
    usdc: int
    pool: Pool  # the allowed ETH/USDC pool
    vault_eth: int
    vault_usdc: int
    spent: int  # ledger: spent in the current period


@dataclass(frozen=True)
class Decision:
    action: str  # 'hold', 'buy ETH' or 'sell ETH'
    reason: str
    eth_share_bps: int
    target_value: int = 0  # USDC value the swap aims to move
    intent: Intent | None = None


def mid_reserves(obs):
    """(ETH reserve, USDC reserve) of the observed pool."""
    return obs.pool.sides(obs.eth)


def eth_value(obs):
    """The vault's ETH valued in USDC at the pool's mid price."""
    eth_res, usdc_res = mid_reserves(obs)
    return obs.vault_eth * usdc_res // eth_res


def portfolio_value(obs):
    return obs.vault_usdc + eth_value(obs)


def eth_share_bps(obs):
    total = portfolio_value(obs)
    return 0 if total == 0 else eth_value(obs) * BPS // total


def decide(obs, env):
    """One tick of the 50/50 strategy: hold, or one swap toward 50/50 capped at c_tx."""
    share = eth_share_bps(obs)
    if abs(share - TARGET_BPS) <= BAND_BPS:
        return Decision("hold", f"ETH share {share / 100:.2f}% within 50% +/- {BAND_BPS / 100:g}", share)
    eth_res, usdc_res = mid_reserves(obs)
    total = portfolio_value(obs)
    gap = abs(total // 2 - eth_value(obs))
    deadline = obs.now + DEADLINE_SECS
    if share < TARGET_BPS:
        usdc_in = min(gap, env.c_tx, obs.vault_usdc)
        if usdc_in <= 0:
            return Decision("hold", "no USDC to buy with", share)
        quote = amount_out_for(usdc_in, usdc_res, eth_res)
        intent = Intent(obs.pool.address, obs.usdc, obs.eth, usdc_in,
                        slippage_floor(quote, env.max_slippage_bps), deadline)
        capped = " (capped at c_tx)" if usdc_in == env.c_tx and gap > env.c_tx else ""
        return Decision("buy ETH", f"ETH share {share / 100:.2f}% < 45%; gap {gap} USDC units{capped}",
                        share, usdc_in, intent)
    target = min(gap, env.c_tx)
    eth_in = min(amount_in_for_max_out(target, eth_res, usdc_res), obs.vault_eth)
    if eth_in <= 0:
        return Decision("hold", "no ETH to sell", share)
    quote = amount_out_for(eth_in, eth_res, usdc_res)
    intent = Intent(obs.pool.address, obs.eth, obs.usdc, eth_in,
                    slippage_floor(quote, env.max_slippage_bps), deadline)
    capped = " (capped at c_tx)" if gap > env.c_tx else ""
    return Decision("sell ETH", f"ETH share {share / 100:.2f}% > 55%; gap {gap} USDC units{capped}",
                    share, quote, intent)


@dataclass(frozen=True)
class Check:
    rule: str | None  # the Settlement revert reason the intent would hit, or None
    value: int = 0  # value in the budget token, when it got that far
    over_theta: bool = False  # would be stored pending for the owner


def precheck(intent, env, now, spent, pools):
    """Predict Settlement `_check` (plus the theta branch) for one intent.

    pools maps pool address -> Pool for every pool the agent knows the reserves of. Mirrors
    settlement.cairo `_check` rule for rule and in order.
    """
    # W: validity window and deadline.
    if not (env.valid_from <= now <= env.valid_until):
        return Check("W: window")
    if intent.deadline < now:
        return Check("W: expired")
    if intent.deadline > now + env.max_deadline_secs:
        return Check("A: deadline")
    # A: amount and min_out.
    if intent.amount_in <= 0:
        return Check("intent: amount")
    if intent.min_out <= 0:
        return Check("A: min_out")
    if intent.pool in env.allowed_pools:
        allowed = intent.pool
    else:
        primary = env.primary_for.get(intent.pool)
        allowed = primary if primary is not None and primary in env.allowed_pools else None
    quote = 0
    if allowed is not None:
        pool = pools[allowed]
        if not pool.has_pair(intent.token_in, intent.token_out):
            return Check("intent: pair")
        quote = pool.quote(intent.token_in, intent.amount_in)
        if intent.min_out < slippage_floor(quote, env.max_slippage_bps):
            return Check("A: slippage")
    # M and S.
    if allowed is None:
        return Check("M: pool")
    exec_quote = quote
    if allowed != intent.pool:
        backup = pools[intent.pool]
        if not backup.has_pair(intent.token_in, intent.token_out):
            return Check("intent: pair")
        exec_quote = backup.quote(intent.token_in, intent.amount_in)
        if exec_quote < quote:
            return Check("S: worse price")
    # K.
    if intent.token_in not in env.allowed_tokens or intent.token_out not in env.allowed_tokens:
        return Check("K: token")
    # Value, c_tx, c_cum, theta.
    if intent.token_in == env.budget_token:
        value = intent.amount_in
    elif intent.token_out == env.budget_token:
        value = exec_quote
    else:
        return Check("value: unpriced")
    if value > env.c_tx:
        return Check("c_tx", value)
    if spent + value > env.c_cum:
        return Check("c_cum", value)
    return Check(None, value, value > env.theta)


def precheck_batch(intents, env, now, spent, pools):
    """Pre-check intents in batch order, as submit_batch would run them: each executed intent
    adds to the ledger and moves its pool; one over theta is stored pending and changes
    neither. Returns one Check per intent; a refused one changes nothing (the agent drops it)."""
    pools = dict(pools)
    out = []
    for it in intents:
        c = precheck(it, env, now, spent, pools)
        out.append(c)
        if c.rule is None and not c.over_theta:
            spent += c.value
            pools[it.pool] = pools[it.pool].after_swap(it.token_in, it.amount_in)
    return out
