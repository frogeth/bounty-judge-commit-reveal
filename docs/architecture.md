# Architecture Note

This document covers the architecture of the Required Track (commit-reveal)
and a design sketch for the Advanced Track (Ritual TEE-backed hidden
submissions).

## Required Track: commit-reveal on a generic EVM chain

### Threat model

The attacker we are defending against is a **copycat**: a participant who reads
others' submissions during the submission window and re-submits an improved
version under their own address before the deadline. A secondary concern is a
**replay attacker** who tries to reuse another participant's commitment in a
different bounty or under a different sender.

### What's on-chain vs off-chain

| Data | Where | When |
|---|---|---|
| Bounty metadata (reward, deadlines, judge) | on-chain | from creation |
| Commitment hash `keccak256(answer, salt, sender, bountyId)` | on-chain | during Submission |
| Plaintext answer | off-chain (in the participant's wallet) | until Reveal |
| Salt | off-chain (in the participant's wallet) | until Reveal |
| Revealed answer | on-chain | from Reveal onward |
| LLM input/output payload | off-chain (with the judge oracle) | always |
| `keccak256(llmInput)` digest | on-chain | from Judging onward |
| Winner index + address | on-chain | from Finalized onward |

The contract never sees plaintext until the participant chooses to reveal —
which is the property the assignment requires.

### Hash construction

```
commitment = keccak256(abi.encodePacked(answer, salt, msg.sender, bountyId))
```

- `answer` — the actual submission. Hidden until reveal.
- `salt` — 32 random bytes. Prevents brute-force search over the answer space
  (e.g., if answers are short tickers or yes/no, the commitment without salt
  would be guessable).
- `msg.sender` — binds the commitment to a specific participant address. Stops
  a frontrunner from copying `(answer, salt)` from a public reveal and shipping
  the same commitment under their own address (which is impossible without the
  binding, because the hash would not match their `msg.sender`).
- `bountyId` — namespaces commitments per bounty so the same `(answer, salt)`
  cannot be replayed across bounties.

`abi.encodePacked` is safe here because all four operands have fixed encodings
for hashing purposes — `string` is the only variable-length field and it sits
at the start, so there is no ambiguity between adjacent fields.

### Phase machine

The contract uses an explicit `Phase` enum (Submission → Reveal → Judging →
Finalized) rather than relying purely on timestamps. Timestamps gate the
transitions, but the enum forces a clear ordering and makes reverts
self-describing (`InvalidPhase(expected, actual)`).

The transitions are gated as follows:

- `submitCommitment` requires `Phase.Submission` and `block.timestamp <= submissionDeadline`.
- `revealAnswer` auto-advances Submission → Reveal once `block.timestamp > submissionDeadline`, then requires `Phase.Reveal` and `block.timestamp <= revealDeadline`.
- `judgeAll` auto-advances Reveal → Judging once `block.timestamp > revealDeadline`, then requires `Phase.Judging`. Only the configured judge can call it.
- `finalizeWinner` requires `Phase.Judging` and a winner index that points to a *revealed* submission.

### Trust assumptions

- **Judge oracle is trusted.** This is intrinsic to the assignment: the LLM
  output is opaque to the chain, so whoever calls `judgeAll` / `finalizeWinner`
  is trusted to apply the rubric honestly. We minimize their power by only
  letting them pick *among revealed answers* and by recording a `judgmentDigest`
  that lets observers later verify the LLM payload was the one used.
- **Participants must keep their salt.** The contract cannot recover a lost
  salt — if a participant loses theirs, their commitment is dead.
- **Liveness during reveal.** A participant who fails to reveal before
  `revealDeadline` simply forfeits. This is intentional: it bounds the bounty's
  lifetime.

---

## Advanced Track (implemented): Ritual TEE-backed hidden submissions

Implemented in `contracts/BountyJudgeHidden.sol` with full test coverage in
`test/BountyJudgeHidden.t.sol`.

The commit-reveal scheme above leaks the answer at reveal time — anyone can
read it on-chain once revealed. The Advanced Track keeps answers **encrypted
end-to-end through judging**: only the LLM running inside the Ritual TEE ever
sees plaintext.

### Flow

1. **Bounty creation.** Same as before, but the contract also records a
   `judgePubKey` — the public half of an enclave keypair generated inside the
   Ritual TEE. The private half never leaves the enclave.
2. **Hidden submission.** Each participant encrypts their answer to the
   enclave's public key (e.g., ECIES over secp256k1 or X25519+ChaCha20-Poly1305).
   They submit `(ciphertext, ephemeralPubKey, optional commitment hash)` either
   directly on-chain (cheap chains) or to off-chain storage with the storage
   pointer + content hash on-chain. No salt or reveal step is required — the
   plaintext is never exposed publicly.
3. **Batch judging in the TEE.** After the submission deadline, a Ritual
   precompile / scheduled job hands all ciphertexts for `bountyId` to an
   attested LLM workload. The enclave:
   - decrypts each ciphertext with the private key,
   - feeds *all* answers to the LLM in a single batched prompt,
   - signs the chosen `winnerIndex` and a transcript digest with the
     enclave's attestation key.
4. **On-chain finalization.** The signed result is posted via `judgeAll`.
   The contract verifies the attestation signature against the registered TEE
   identity, then sets the winner.

### What stays hidden, what becomes public

| Data | Visibility |
|---|---|
| Ciphertexts on-chain | public bytes, but useless without the enclave private key |
| Plaintext answers | only inside the TEE during judging |
| LLM prompt / response | inside the TEE; only a digest is posted on-chain |
| `winnerIndex` | public after finalization |
| Loser answers | **never revealed publicly** — this is the win over commit-reveal |

### Where plaintext exists

- In the participant's wallet / submission client (briefly, before encryption).
- Inside the Ritual TEE during the single batched LLM call.

That's it. There is no on-chain reveal step where losers' answers leak.

### Why batch judging matters

- **Consistency.** One LLM call ranking N answers against the rubric is more
  consistent than N independent "score this one answer" calls.
- **Cost.** One LLM invocation per bounty, not per submission.
- **Privacy.** The enclave decrypts in-process and discards plaintext when the
  call returns. No intermediate plaintext blob is ever persisted.

### Trust assumptions added vs. commit-reveal

- TEE attestation is sound (e.g., the Ritual node and its remote-attestation
  verifier are honest about the enclave's measurement).
- The enclave keypair is generated inside the TEE and the private half never
  leaves it.
- The Ritual scheduler will eventually run the batch job (liveness).

In exchange you get: losers' answers stay private forever, copycats can't read
anything mid-bounty, and the judge is a deterministic attested program rather
than a trusted human-controlled oracle.

### On-chain attestation verification (as implemented)

The contract treats "the enclave" as a secp256k1 keypair whose address is
registered at bounty creation (`enclaveAttestationSigner`). The enclave signs
two distinct messages with EIP-191 prefixing:

```
judgeMessage  = keccak256(abi.encode("JUDGE",    chainId, contract, bountyId, keccak256(llmInput)))
finalizeMsg   = keccak256(abi.encode("FINALIZE", chainId, contract, bountyId, winnerIndex, judgmentDigest))
```

Both messages bind:

- `chainId` and `contract` — prevents cross-chain and cross-deployment replay.
- `bountyId` — prevents reuse on another bounty.
- A constant domain tag (`"JUDGE"` / `"FINALIZE"`) — prevents using a judging
  signature as a finalization signature.
- `keccak256(llmInput)` and `winnerIndex` — binds the off-chain LLM payload
  and the choice; tampering with either invalidates the signature.

The contract verifies with `ecrecover`, rejects high-`s` signatures (malleability)
and rejects any signature length ≠ 65 bytes. Tests cover wrong signer, tampered
`llmInput`, tampered `winnerIndex`, cross-bounty replay, missing prior judging,
and malformed signatures.

### Test plan summary

| Test | What it covers |
|---|---|
| `test_HappyPath_BatchJudging_AliceWins` | Full lifecycle with 3 encrypted submissions, one batched LLM judgment, winner pays out. |
| `test_Revert_EmptyCiphertext` | Empty submission is rejected. |
| `test_Revert_DoubleSubmit` | One submission per address. |
| `test_Revert_SubmitAfterDeadline` | Submission window enforced. |
| `test_Revert_CreateMissingEnclaveKeys` | Both enclave keys are mandatory at creation. |
| `test_Revert_CreateBadDeadlines` | Deadlines must be strictly ordered and in the future. |
| `test_Revert_JudgeWithWrongSigner` | Only the registered attestation key can authorize judging. |
| `test_Revert_JudgeWithTamperedInput` | Mutating `llmInput` invalidates the signature. |
| `test_Revert_JudgeCrossBountyReplay` | A signature for bounty A cannot be used on bounty B. |
| `test_Revert_FinalizeWithoutJudge` | Cannot finalize before `judgeAll` runs. |
| `test_Revert_FinalizeWithBadAttestation` | Finalize signature is independently verified. |
| `test_Revert_FinalizeWithTamperedWinnerIndex` | Flipping the index invalidates the signature. |
| `test_Revert_FinalizeWithInvalidIndex` | Index must point to a real submission. |
| `test_Revert_JudgeAfterDeadline` | Judging window enforced. |
| `test_Revert_MalformedSig` | Non-65-byte signatures rejected. |
| `test_MessageHash_Helpers_MatchOnchainCheck` | Public `judgeMessageHash` / `finalizeMessageHash` helpers produce the exact bytes the on-chain check uses. |
