# Starknet toolchain and Falcon devnet gate

Date: 2026-12-11

## Environment

WSL 2, distribution Ubuntu, on Windows 11. Tools installed per user with asdf
v0.14.1 (no sudo); `. $HOME/.asdf/asdf.sh` is sourced from both `~/.bashrc` and
`~/.profile`, because Ubuntu's `~/.bashrc` returns early in non-interactive
`bash -lc` shells.

## Tool versions (as printed)

| Tool | asdf version | `--version` output |
|---|---|---|
| Scarb | 2.18.0 | `scarb 2.18.0 (e6144df0f 2026-04-21)`, `cairo: 2.18.0`, `sierra: 1.8.0` |
| Starknet Foundry | 0.59.0 | `snforge 0.59.0` (`sncast 0.59.0`) |
| starknet-devnet | 0.9.0 | `starknet-devnet 0.9.0` |
| Node.js | 20.19.0 | `v20.19.0` (npm 10.8.2) |

The reference repo's `.tool-versions` also lists `cairo-profiler 0.16.0`; it was
not installed.

## Python for the Falcon signer

`python3 -m venv` failed: system Python 3.14.4 lacks `ensurepip` (the
`python3.14-venv` package is not installed, and installing it needs sudo).
The venv was created with **uv** (0.13.14, installed per user) instead:
`uv venv .venv` then `uv pip install numpy pycryptodome beartype`
(beartype 0.23.1, numpy 2.5.5, pycryptodome 4.7.0) on CPython 3.14.4.

## Pinned reference code

| Repository | Commit |
|---|---|
| OpenZeppelin/cairo-pq-verifiers | `bece5c07eeea5784e570c01108ec000d2d04ae40` (bece5c0) |
| tprest/falcon.py | `5145a818c9512b4a443507d3375e75dae3076af6` |

## Build notes

- `scarb build` in `pq-accounts/contracts` succeeded, with a warning per account
  contract: ``libfunc `get_execution_info_v3_syscall` is not allowed in the
  libfuncs list `experimental` ``.
- `npm install` in `pq-accounts/cli` reported EBADENGINE warnings
  (`starknet@10.0.2`, `@wallet-standard/base@1.1.1` and
  `@wallet-standard/features@1.1.1` require Node >= 22) and
  `10 vulnerabilities (3 moderate, 5 high, 2 critical)` in npm audit (among them
  cross-spawn, proxy-addr, fast-uri, ip-address, body-parser,
  @modelcontextprotocol/sdk, hono, @hono/node-server). `npm audit fix` was not
  run, so the lockfile stays as pinned.
- `npm run build` (tsc) succeeded.

## Devnet quickstart results

`starknet-devnet --seed 0` on `http://127.0.0.1:5050`, run from `pq-accounts/`
with `PQ_FALCON_PY` and `PQ_PYTHON` set and `PQ_FALCON_KEY` unset, so the CLI
used the committed demo key (public test key, devnet only). Command:
`node cli/dist/index.js quickstart --scheme <scheme>`. Both runs exited 0.
Fees are in FRI.

| Scheme | Step | Transaction hash | L2 gas | Fee (FRI) |
|---|---|---|---|---|
| falcon-512-poseidon | declare | `0x41c2eb3c4b9fc9185f6981336ca8406a08ed14411970feded7f3329ea1f407b` | not reported | not reported |
| falcon-512-poseidon | deploy | `0x4de94bb2ffd7ee832e8fae2e88bff1268189f3ebd6390a49b2290f2e5b787b0` | 45240800 | 45243840000000000 |
| falcon-512-poseidon | transfer | `0x4711937ee7c38916ecc2f9173d41dcac3fb39a9b7d5fde0b6e045595b016680` | 31104000 | 31104192000000000 |
| falcon-512-shake | declare | `0x71d09761f1ed9641c36b9f77f148fcc2c7d93f7800a4d5fa023c0f2d51a1e04` | not reported | not reported |
| falcon-512-shake | deploy | `0x2c45561dd74688fd1ae4662d5a0651b4a361c7b5e82608a6de7770a3d0aef65` | 136640800 | 136643840000000000 |
| falcon-512-shake | transfer | `0x4670143ff504a68813633bc710e004e0c1b045940da4e7a226eb47039a63425` | 140024000 | 140024192000000000 |

Class hashes and account addresses:

| Scheme | Contract | Class hash | Account address |
|---|---|---|---|
| falcon-512-poseidon | Falcon512PoseidonAccount | `0x5a8ce500eb2c7c44a023d7bcfb624719244e90d82b8f4b7ceff6483697819f9` | `0x675250f72d67b25a5b9ed6c137f6121da107a7ffc7b9847d095a7293f7e2148` |
| falcon-512-shake | Falcon512ShakeAccount | `0x6a2ec8ea4779cd8b7cb505ea5e7ae585c71a018628218b90c85372f575122ef` | `0x1968c6b217a23c86bb68efb1d50cec096dfb119656457bd05ea0240614b6b1b` |

In both runs the CLI reported that the scheme validated the deployment signature
and the invoke on-chain. The devnet was then stopped and port 5050 confirmed free.
