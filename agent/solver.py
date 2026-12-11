"""An ECDSA solver: takes a signed Mode B batch, registers its root and submits its leaves.

Anyone may do this: the Falcon-512 check happens once, in register_root, through the agent
account's is_valid_signature; each leaf then proves itself against the registered root. The
solver pays the fees and gains nothing it can misuse: it cannot change a leaf without
breaking its proof.
"""

from .chain import execute


class Solver:
    def __init__(self, account, signer, settlement):
        self.account = account
        self.signer = signer  # {"scheme": "ecdsa-stark", "env": {...throwaway key...}}
        self.settlement = settlement

    def register(self, batch):
        return execute(self.signer, self.account, self.settlement, "register_root", batch.register_calldata())

    def submit(self, batch, indices=None):
        return execute(self.signer, self.account, self.settlement, "submit_batch", batch.submit_calldata(indices))

    def settle(self, batch):
        """Register the root, then submit every leaf in one submit_batch. Returns both results;
        the submit is skipped if registration did not succeed."""
        reg = self.register(batch)
        if reg.get("execution_status") != "SUCCEEDED":
            return reg, None
        return reg, self.submit(batch)
