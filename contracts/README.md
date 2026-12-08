# Merit contracts

USDC settlement contracts for Merit on Arc: money moves only when work passes verification. This file is
the context for reviewers and auditors; the latest internal review is in
[`OLYMPIX_SUBMISSION.md`](../OLYMPIX_SUBMISSION.md).

## Contracts

| Contract | What it does | Holds funds |
|---|---|---|
| `Escrow` | A buyer locks USDC for a job; the named validator releases it to the payee or refunds the buyer. Either party can open a dispute, which the same validator resolves. | Yes, per job |
| `MeritJob` | ERC-8183 job lifecycle with USDC escrow: create, set budget, fund, submit, then complete or reject by the evaluator, or refund after expiry. An optional hook runs around each step. | Yes, per job |
| `MeritVerificationHook` | `IACPHook` that blocks `MeritJob.complete` until the validator has recorded a verified verdict for that job. | No |
| `Stake` | A source stakes USDC behind its listing. The slasher can move stake to the treasury; the source withdraws after a cooldown. | Yes, per source |
| `Insurance` | An underwriter deposits collateral; a buyer binds a policy; the arbiter pays the coverage to the buyer or releases it. Coverage is reserved while a policy is active. | Yes, underwriter pools |
| `PredictionMarket` | Pari-mutuel YES/NO market on whether a contested citation survives appeal; the oracle resolves it. | Yes, per market |
| `AttestationVerifier` | Checks that a digest was signed by the auditor key. | No |

## Privileged roles

No contract has an owner, an upgrade path or a pause switch. Roles are fixed in the constructor.

| Role | Contract | Power | Mainnet address |
|---|---|---|---|
| Validator, evaluator | `Escrow`, `MeritJob` | Chosen per job by whoever creates it; releases or refunds that job only | per job |
| Slasher | `Stake` | Moves up to a source's whole stake to the treasury | `0x240b90DeD3aCa4728faAdC5123080F0fcBb4bE72` |
| Treasury | `Stake` | Receives slashed stake | `0x240b90DeD3aCa4728faAdC5123080F0fcBb4bE72` |
| Arbiter | `Insurance` | Decides every claim | `0x240b90DeD3aCa4728faAdC5123080F0fcBb4bE72` |
| Oracle | `PredictionMarket` | Resolves every market | `0x240b90DeD3aCa4728faAdC5123080F0fcBb4bE72` |
| Verdict recorder | `MeritVerificationHook` | Records and can overwrite verdicts | `0x240b90DeD3aCa4728faAdC5123080F0fcBb4bE72` |
| Auditor signer | `AttestationVerifier` | Signs attestations | `0x415Fb8814084bDBC7B6964620Ba5Be5939aD2333` |

The stake cooldown on mainnet is 7 days.

## External integrations and dependencies

- USDC on Arc (`0x3600000000000000000000000000000000000000`) is the only token the contracts are built for.
- `MeritJob` calls the hook address named on each job, which may be any contract.
- Production sources have no library dependencies. Tests and deploy scripts use `forge-std`.

## Deliberate design choices

- **The off-chain verifier is trusted.** Merit's judgement of whether work or a citation holds up happens
  off-chain; the contracts enforce who may act on it and where the money can go.
- **A rejected job always refunds.** `MeritJob.reject` calls the hook best-effort with a gas cap, so a
  faulty hook cannot hold the client's money.
- **Job and policy IDs are caller-chosen**, so integrators can derive them from their own records. They
  should be random: anyone can claim an unused ID by locking funds under it.
- **USDC only.** The contracts require `transfer` and `transferFrom` to return `true` instead of using
  `SafeERC20`.

The open findings, including three rated High, are listed with their decisions pending in
[`OLYMPIX_SUBMISSION.md`](../OLYMPIX_SUBMISSION.md#4-open-items).

## Deployments

Addresses are in [`deployments.mainnet.json`](deployments.mainnet.json) (chain 5042) and
[`deployments.json`](deployments.json) (testnet, chain 5042002).

The deployed contracts predate the review fixes: they run the source as of commit `aa48b42`. The fixes
take effect only after a redeployment.

There has been no third-party audit.

## Build and test

Foundry, solc 0.8.24, optimizer 200 runs. `foundry.toml` reads two RPC variables, which local tests do not
connect to.

```shell
export ARC_RPC_URL=https://rpc.testnet.arc.network ARC_MAINNET_RPC_URL=https://rpc.mainnet.arc.io
forge build
forge test
```

`test/Review_Open.t.sol` records current behaviour for findings that are still open; those tests are
expected to fail once the finding is fixed.
