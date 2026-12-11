"""The agent's loop: observe, decide, pre-check, batch, hand to the solver, and (for an intent
over theta) have the owner approve it.

One tick:
  1. observe the pool, vault and ledger (chain.ChainReader);
  2. decide (policy.decide), or take the override's intents (the rogue mode of the day script);
  3. pre-check the intents against the envelope (policy.precheck_batch) and leave out any that
     would be refused, logging the rule; an override's intents are sent regardless;
  4. build the tick's tree, sign its root with the agent's Falcon key (batcher), and have the
     ECDSA solver register it and submit the leaves in one submit_batch (solver);
  5. for each leaf stored pending (value over theta), the owner's Falcon account calls
     approve_pending in the same tick;
  6. check the chain against the prediction: vault balances, ledger and pending count.

Nothing here reads a key: the Falcon keys are only named, by path, in the CLI's environment.
"""

from . import policy
from .batcher import build_and_sign, intent_felts
from .chain import as_int, chain_time, execute

PENDING_EXECUTED = 2


def describe_intent(it, obs):
    """Readable intent, amounts in whole units."""
    side = "USDC->ETH" if it.token_in == obs.usdc else "ETH->USDC" if it.token_in == obs.eth else "?"
    unit_in = 10**6 if it.token_in == obs.usdc else 10**18
    unit_out = 10**6 if it.token_out == obs.usdc else 10**18
    return {"side": side, "pool": hex(it.pool), "amount_in": it.amount_in, "min_out": it.min_out,
            "amount_in_units": it.amount_in / unit_in, "min_out_units": it.min_out / unit_out,
            "deadline": it.deadline}


def price_usdc_per_eth(pool, eth):
    eth_res, usdc_res = pool.sides(eth)
    return usdc_res * 10**12 / eth_res


class Agent:
    def __init__(self, reader, solver, chain_id, key_file, owner=None, log=print):
        """owner: (address, signer) of the vault owner, used only to approve pending intents."""
        self.reader = reader
        self.solver = solver
        self.chain_id = chain_id
        self.key_file = key_file
        self.owner = owner
        self.log = log
        self.env = reader.envelope()
        self.problems = []

    def expect(self, cond, msg):
        if not cond:
            self.problems.append(msg)
            self.log(f"  !! {msg}")

    def tick(self, k, override=None):
        r = self.reader
        now = chain_time()
        obs = r.observe(now)
        pools = r.pools()
        rec = {"tick": k, "chain_time": now, "price_usdc_per_eth": round(price_usdc_per_eth(obs.pool, obs.eth), 2),
               "eth_share_pct": policy.eth_share_bps(obs) / 100,
               "portfolio_value_usdc": policy.portfolio_value(obs) / 10**6,
               "vault_eth": obs.vault_eth, "vault_usdc": obs.vault_usdc, "spent_before": obs.spent,
               "intents": [], "batch": None, "approvals": [], "l2_gas": 0}

        if override is not None:
            label, intents = override(obs, self.env, pools)
            rec["decision"] = f"ROGUE: {label}"
            rec["rogue"] = True
        else:
            d = policy.decide(obs, self.env)
            rec["decision"] = d.action
            rec["reason"] = d.reason
            intents = [d.intent] if d.intent else []
            rec["rogue"] = False

        checks = policy.precheck_batch(intents, self.env, now, obs.spent, pools)
        send, sent_checks = [], []
        for it, c in zip(intents, checks):
            entry = {**describe_intent(it, obs), "predicted_rule": c.rule, "value": c.value,
                     "over_theta": c.over_theta}
            rec["intents"].append(entry)
            if c.rule is None or override is not None:
                send.append(it)
                sent_checks.append(c)
            else:
                entry["left_out"] = True
                self.log(f"  tick {k}: pre-check: intent would break '{c.rule}' (value {c.value}); left out")

        if not send:
            rec["status"] = ("hold" if not intents else
                             "left out: " + ", ".join(sorted({e['predicted_rule'] for e in rec['intents']})))
            return rec

        # Mode B: one tree per tick, root signed by the agent's Falcon key.
        before = r.snapshot()
        expiry = now + policy.DEADLINE_SECS
        batch = build_and_sign(self.chain_id, r.settlement, r.agent, send, expiry, self.key_file)
        reg, sub = self.solver.settle(batch)
        rec["batch"] = {"leaves": batch.n, "root": hex(batch.root), "expiry": expiry,
                        "register_root": {k2: reg.get(k2) for k2 in
                                          ("tx_hash", "execution_status", "l2_gas", "fee", "revert_reasons")},
                        "submit_batch": None}
        rec["l2_gas"] += reg.get("l2_gas") or 0
        if reg.get("execution_status") != "SUCCEEDED":
            self.expect(False, f"tick {k}: register_root {reg.get('execution_status')} {reg.get('revert_reasons')}")
            rec["status"] = "register_root failed"
            return rec
        self.expect(r.get_root(batch.root) == [batch.n, expiry], f"tick {k}: root not registered as signed")
        rec["batch"]["submit_batch"] = {k2: sub.get(k2) for k2 in
                                        ("tx_hash", "execution_status", "l2_gas", "fee", "revert_reasons",
                                         "revert_reason")}
        rec["l2_gas"] += sub.get("l2_gas") or 0

        if sub["execution_status"] != "SUCCEEDED":
            reasons = sub.get("revert_reasons") or []
            rule = reasons[0] if reasons else sub.get("revert_reason")
            rec["status"] = f"refused: {rule} ({'at fee estimation' if not sub['landed'] else 'on chain'})"
            rec["refused_by"] = rule
            rec["refused_at"] = "fee estimation" if not sub["landed"] else "on chain (reverted)"
            after = r.snapshot()
            rec["vault_unchanged"] = after == before
            self.expect(after == before, f"tick {k}: state changed after a refused batch: {before} -> {after}")
            if override is None:
                self.expect(False, f"tick {k}: a pre-checked batch was refused: {rule}")
            return rec

        if override is not None:
            self.expect(False, f"tick {k}: a rogue batch went through")

        # Predict the outcome: executed leaves in order, then the owner's approvals.
        pool = obs.pool
        exp = dict(before)
        pending_ids = []
        for it, c in zip(send, sent_checks):
            if c.over_theta:
                exp["pending"] += 1
                pending_ids.append((exp["pending"], it, c))
                continue
            out = pool.quote(it.token_in, it.amount_in)
            pool = pool.after_swap(it.token_in, it.amount_in)
            self._apply(exp, obs, it, out, c.value)
        mid = r.snapshot()
        self.expect(mid == exp, f"tick {k}: after submit_batch {mid}, predicted {exp}")
        for e in rec["intents"]:
            if e.get("over_theta"):
                e["pending"] = True

        for pid, it, c in pending_ids:
            if self.owner is None:
                self.expect(False, f"tick {k}: pending #{pid} and no owner to approve it")
                continue
            owner_addr, owner_signer = self.owner
            self.log(f"  tick {k}: value {c.value} > theta: pending #{pid}, owner (Falcon) approves")
            res = execute(owner_signer, owner_addr, r.settlement, "approve_pending", [pid])
            rec["approvals"].append({"pending_id": pid, "value": c.value, **{k2: res.get(k2) for k2 in
                                     ("tx_hash", "execution_status", "l2_gas", "fee", "revert_reasons")}})
            rec["l2_gas"] += res.get("l2_gas") or 0
            if res.get("execution_status") != "SUCCEEDED":
                self.expect(False, f"tick {k}: approve_pending({pid}) {res.get('execution_status')} "
                                   f"{res.get('revert_reasons')}")
                continue
            out = pool.quote(it.token_in, it.amount_in)
            pool = pool.after_swap(it.token_in, it.amount_in)
            self._apply(exp, obs, it, out, c.value)
            self.expect(r.pending_status(pid) == PENDING_EXECUTED, f"tick {k}: pending #{pid} not executed")
        after = r.snapshot()
        self.expect(after == exp, f"tick {k}: after approvals {after}, predicted {exp}")
        self.expect(all(r.is_leaf_used(l) for l in batch.leaves), f"tick {k}: leaves not marked used")
        rec["swaps"] = len(send)
        rec["status"] = "executed" if not pending_ids else (
            "executed after owner approval" if len(pending_ids) == len(send) else "executed (some after approval)")
        rec["needed_approval"] = bool(pending_ids)
        return rec

    @staticmethod
    def _apply(state, obs, it, out, value):
        if it.token_in == obs.usdc:
            state["vault_usdc"] -= it.amount_in
            state["vault_eth"] += out
        else:
            state["vault_eth"] -= it.amount_in
            state["vault_usdc"] += out
        state["spent"] += value


def run_ticks(agent, ticks, before_tick=None, override_for=None, after_tick=None):
    """The loop: for each tick, the caller's before_tick hook (the day script moves the clock
    and lets the noise trader swap), then the agent's tick. Returns the tick records."""
    records = []
    for k in range(ticks):
        pre = before_tick(k) if before_tick else None
        rec = agent.tick(k, override_for(k) if override_for else None)
        if pre:
            rec["before_tick"] = pre
        if after_tick:
            after_tick(k, rec)
        records.append(rec)
    return records


__all__ = ["Agent", "run_ticks", "intent_felts", "as_int"]
