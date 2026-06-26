# Privacy-Preserving AI Bounty Judge — Commit-Reveal

**Live deployment:** [`BountyJudge` on Ritual Chain](./DEPLOYMENTS.md) at `0x3c51D61F657fa04CF8AB420130c21B6DdC426eFb` (tx `0xf023f1310fc0c0fe400f3d1d8493b6c79e7a725fb50bfd4f838f3fd59d5f02a1`).


A Solidity bounty system that prevents answer-copying by hiding submissions
behind a commit-reveal scheme. Answers only become visible after the submission
window closes, so participants cannot read each other's work and ship an
"improved" copy.

This repository covers **both tracks**:

- **Required Track** — `contracts/BountyJudge.sol`: commit-reveal flow.
- **Advanced Track** — `contracts/BountyJudgeHidden.sol`: encrypted submissions
  judged inside a Ritual TEE enclave, with an enclave-signed attestation
  verified on-chain via `ecrecover`. Losers' answers never become public.

---

## Lifecycle

```
 createBounty ──► Submission ──► Reveal ──► Judging ──► Finalized ──► claim
                  (commit hash)  (answer +  (LLM picks   (winner       (winner
                                  salt)     winner)      address       pulls
                                                         set)          reward)
```

1. **Create.** Anyone calls `createBounty(submissionDeadline, revealDeadline)`
   with the prize as `msg.value`. Both timestamps must be in the future and
   strictly ordered.
2. **Commit.** Each participant computes
   `commitment = keccak256(abi.encodePacked(answer, salt, msg.sender, bountyId))`
   off-chain and calls `submitCommitment(bountyId, commitment)`. Only the hash
   is stored on-chain. Each address can commit at most once per bounty.
3. **Reveal.** After `submissionDeadline`, the contract auto-advances to the
   Reveal phase the first time anyone reveals. Participants call
   `revealAnswer(bountyId, answer, salt)`. The contract recomputes the hash
   and rejects any mismatch.
4. **Judge.** After `revealDeadline`, the trusted judge oracle calls
   `judgeAll(bountyId, llmInput)`. `llmInput` is any opaque payload — typically
   a signed/attested LLM response. Only its `keccak256` digest is recorded
   on-chain as `judgmentDigest`.
5. **Finalize.** The judge calls `finalizeWinner(bountyId, winnerIndex)` where
   the index points into the submissions array. The contract enforces that the
   indexed submission was actually revealed.
6. **Claim.** The winner calls `claimReward(bountyId)` to pull the prize.

### Why bind `msg.sender` and `bountyId` into the hash?

Without `msg.sender`, an observer of the reveal step could front-run the next
participant's reveal with a copy of their `(answer, salt)`. Without `bountyId`,
a commitment from one bounty could be replayed in another. Binding both makes
each commitment unique to a participant in a specific bounty.

---

## Required functions

| Function | Caller | Phase |
|---|---|---|
| `submitCommitment(uint256 bountyId, bytes32 commitment)` | anyone | Submission |
| `revealAnswer(uint256 bountyId, string calldata answer, bytes32 salt)` | committer | Reveal |
| `judgeAll(uint256 bountyId, bytes calldata llmInput)` | judge | Judging |
| `finalizeWinner(uint256 bountyId, uint256 winnerIndex)` | judge | Judging |

Plus `createBounty`, `claimReward`, and a `computeCommitment` view helper for
clients.

---

## Off-chain client flow

```js
// 1. Pick a random salt.
const salt = ethers.hexlify(ethers.randomBytes(32));
const answer = "my brilliant answer";

// 2. Compute the commitment locally (same packing the contract uses).
const commitment = ethers.solidityPackedKeccak256(
  ["string", "bytes32", "address", "uint256"],
  [answer, salt, await signer.getAddress(), bountyId],
);

// 3. Submit only the hash on-chain.
await bj.submitCommitment(bountyId, commitment);

// ... wait for submissionDeadline ...

// 4. Reveal.
await bj.revealAnswer(bountyId, answer, salt);
```

**Store `salt` somewhere durable.** If you lose it before the reveal window,
your commitment is unrecoverable and you forfeit the bounty.

---

## Test plan (reveal cases)

Run with `forge test -vv`. Key cases in `test/BountyJudge.t.sol`:

- **`test_HappyPath_ThreeParticipants_AlicePicked`** — full lifecycle for three
  committers; judge picks index 0; winner claims reward.
- **`test_Revert_RevealBeforeSubmissionDeadline`** — reveal in submission phase
  reverts with `InvalidPhase(Reveal, Submission)`.
- **`test_Revert_RevealAfterRevealDeadline`** — reveal after `revealDeadline`
  reverts with `DeadlinePassed`.
- **`test_Revert_RevealWithWrongAnswer`** — wrong plaintext reverts with
  `CommitmentMismatch`. Same for `test_Revert_RevealWithWrongSalt`.
- **`test_Revert_RevealByDifferentSender_DueToHashBinding`** — Bob cannot reveal
  Alice's `(answer, salt)` because the hash binds `msg.sender`. Reverts with
  `NoCommitment` (Bob never committed), and even if he had, the hash check would
  still fail.
- **`test_Revert_DoubleReveal`** — second reveal from the same address reverts
  with `AlreadyRevealed`.
- **`test_Revert_DoubleCommit`** — second commit from the same address reverts
  with `AlreadyCommitted`.
- **`test_Revert_CommitAfterDeadline`** — committing past the submission
  deadline reverts with `DeadlinePassed`.
- **`test_Judge_SkipsUnrevealedSubmissions`** — judge cannot finalize a winner
  whose submission was never revealed (reverts with `InvalidWinnerIndex`).
- **`test_Revert_JudgeAll_NoReveals`** — calling `judgeAll` with zero valid
  reveals reverts with `NoValidReveals`.
- **`test_Revert_NonJudge_CannotJudge`** — only the configured judge address can
  call `judgeAll` / `finalizeWinner`.
- **`test_ComputeCommitment_MatchesOnChainCheck`** — the on-chain helper
  produces the same hash the reveal check uses.

---

## Reflection: what should be public, hidden, and decided by whom?

**Public:** the bounty's existence, prize amount, deadlines, the judging
rubric, the judge identity, and after judging concludes — the revealed answers,
the winning index, and the AI's signed/attested judgment digest. Auditability
of *the rules and the outcome* is what makes the system trustworthy.
**Hidden until reveal:** the plaintext answer, participant strategy, and the
salt. Hiding the answer prevents copy-and-improve; hiding the salt prevents
brute-forcing the commitment when the answer space is small. **AI should
decide:** the mechanical, repeatable judgments — does this answer meet the
spec, which of N answers is best on a stated rubric, are there obvious
duplicates. Batch judging in one LLM call (rather than one-per-answer) also
makes ranking consistent. **Humans should decide:** the rubric itself, disputes
over AI mistakes, and any subjective taste calls the rubric does not cover.
A clean split — humans set the rules and arbitrate edge cases, the AI applies
the rules at scale, the chain enforces the timeline and the payout — keeps
incentives honest without pretending the model is infallible.

---

## Advanced Track: `BountyJudgeHidden.sol`

Implemented, not just designed. Lifecycle:

```
 createHiddenBounty ──► Submission ──► Judging ──► Finalized ──► claim
 (registers enclave   (encrypted    (signed       (signed
  encryption pubkey +  ciphertexts   judgeAll +    finalizeWinner
  attestation signer)  on-chain)     llmInput      with winnerIndex
                                     digest)       + judgmentDigest)
```

Key differences from the Required Track:

- **No reveal step.** Participants submit ciphertext encrypted to a TEE-bound
  pubkey. The plaintext never appears on-chain.
- **Attestation-gated judging.** `judgeAll` and `finalizeWinner` each require
  a secp256k1 signature from the enclave attestation key (registered at
  bounty creation). The contract verifies via `ecrecover` and rejects:
  - signatures from the wrong key,
  - tampered `llmInput` (digest mismatch),
  - tampered `winnerIndex` (signature is over the index too),
  - cross-bounty replay (signature is over `bountyId` + `address(this)` + `chainid`),
  - malformed (non-65-byte) or malleable (high-s) signatures.
- **Loser answers stay hidden forever.** Only the LLM running inside the TEE
  ever decrypts; the on-chain ciphertexts are useless without the enclave's
  private key, which never leaves the TEE.

See `docs/architecture.md` for the full design (where plaintext lives,
batch-judging rationale, trust assumptions).

## Layout

```
contracts/
  BountyJudge.sol             # Required Track: commit-reveal
  BountyJudgeHidden.sol       # Advanced Track: TEE-backed hidden submissions
test/
  BountyJudge.t.sol           # 13 tests covering commit-reveal edge cases
  BountyJudgeHidden.t.sol     # 16 tests covering encrypted flow + attestation
script/Deploy.s.sol           # deployment script (Required Track)
docs/architecture.md          # threat model + Advanced Track design
foundry.toml                  # Foundry config
```

## Build & test

```bash
# from the project root
forge install foundry-rs/forge-std --shallow
forge build
forge test -vvv
```

Expected: **29 tests pass** (13 commit-reveal + 16 hidden-bounty).

Run only one suite:

```bash
forge test --match-contract BountyJudgeTest -vv
forge test --match-contract BountyJudgeHiddenTest -vv
```

## Deploy

```bash
PRIVATE_KEY=0x... JUDGE=0x... forge script script/Deploy.s.sol \
  --rpc-url $RPC_URL --broadcast
```
