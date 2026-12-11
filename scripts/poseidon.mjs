// Starknet Poseidon for the devnet scripts, using starknet.js from the pq-accounts CLI.
//
// Usage: node scripts/poseidon.mjs <pq-accounts/cli dir>   with JSON on stdin:
//   {"inputs": [["0x1", "0x2"], ["0x3", "0x4", "0x5"], ...]}
// Prints a JSON array with Poseidon(inputs[i]) for each i, as hex strings. Each hash is
// starknet.js `hash.computePoseidonHashOnElements`, the off-chain twin of Cairo's
// `core::poseidon::poseidon_hash_span` used by contracts/src/merkle.cairo.

import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
import path from "node:path";

const cliDir = process.argv[2];
if (!cliDir) {
  console.error("usage: node poseidon.mjs <pq-accounts/cli dir>");
  process.exit(2);
}
const require = createRequire(path.join(cliDir, "package.json"));
const { hash } = require("starknet");

const request = JSON.parse(readFileSync(0, "utf8"));
const out = request.inputs.map((elements) => hash.computePoseidonHashOnElements(elements));
process.stdout.write(JSON.stringify(out));
