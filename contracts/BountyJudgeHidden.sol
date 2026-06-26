// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title BountyJudgeHidden - Advanced Track: Ritual TEE-backed Hidden Bounties
/// @notice Answers are encrypted to a Ritual TEE enclave's public key. The
///         plaintext is only ever decrypted inside the enclave during batch
///         LLM judging, so loser answers are never revealed publicly.
///
/// Trust model:
///  - The bounty creator registers two TEE-controlled keys at bounty creation:
///      * `enclaveEncryptionPubKey`  - public half of an asymmetric keypair
///        whose private half is held inside the enclave. Participants encrypt
///        their answer to this key client-side.
///      * `enclaveAttestationSigner` - secp256k1 address derived from the
///        enclave's attestation key. The enclave signs its judging output
///        with this key. ecrecover verifies it on-chain.
///  - Both keys are produced inside the TEE during workload bootstrap and
///    proven to be enclave-bound via remote attestation (verified off-chain
///    before the creator calls `createHiddenBounty`).
contract BountyJudgeHidden {
    enum Phase {
        None,
        Submission,
        Judging,
        Finalized
    }

    struct Bounty {
        address creator;
        uint256 reward;
        uint256 submissionDeadline;
        uint256 judgeDeadline;
        Phase phase;
        bytes enclaveEncryptionPubKey;
        address enclaveAttestationSigner;
        bytes32 judgmentDigest;
        uint256 winnerIndex;
        address winner;
        bool rewardClaimed;
    }

    struct EncryptedSubmission {
        address participant;
        bytes ciphertext;
        bytes ephemeralPubKey;
    }

    uint256 public nextBountyId;
    mapping(uint256 => Bounty) public bounties;
    mapping(uint256 => EncryptedSubmission[]) private _submissions;
    mapping(uint256 => mapping(address => bool)) private _hasSubmitted;

    event HiddenBountyCreated(
        uint256 indexed bountyId,
        address indexed creator,
        uint256 reward,
        uint256 submissionDeadline,
        uint256 judgeDeadline,
        address enclaveAttestationSigner
    );
    event EncryptedSubmitted(uint256 indexed bountyId, address indexed participant, uint256 index);
    event JudgingCompleted(uint256 indexed bountyId, bytes32 judgmentDigest);
    event WinnerFinalized(uint256 indexed bountyId, uint256 winnerIndex, address winner);
    event RewardClaimed(uint256 indexed bountyId, address indexed winner, uint256 amount);

    error InvalidPhase(Phase expected, Phase actual);
    error InvalidDeadlines();
    error DeadlinePassed();
    error AlreadySubmitted();
    error EmptyCiphertext();
    error MissingEnclaveKeys();
    error BadAttestation();
    error InvalidWinnerIndex();
    error NotWinner();
    error RewardAlreadyClaimed();
    error TransferFailed();

    // ---------------------------------------------------------------------
    // Lifecycle
    // ---------------------------------------------------------------------

    function createHiddenBounty(
        uint256 submissionDeadline,
        uint256 judgeDeadline,
        bytes calldata enclaveEncryptionPubKey,
        address enclaveAttestationSigner
    ) external payable returns (uint256 bountyId) {
        if (submissionDeadline <= block.timestamp || judgeDeadline <= submissionDeadline) {
            revert InvalidDeadlines();
        }
        if (enclaveEncryptionPubKey.length == 0 || enclaveAttestationSigner == address(0)) {
            revert MissingEnclaveKeys();
        }

        bountyId = nextBountyId++;
        Bounty storage b = bounties[bountyId];
        b.creator = msg.sender;
        b.reward = msg.value;
        b.submissionDeadline = submissionDeadline;
        b.judgeDeadline = judgeDeadline;
        b.phase = Phase.Submission;
        b.enclaveEncryptionPubKey = enclaveEncryptionPubKey;
        b.enclaveAttestationSigner = enclaveAttestationSigner;

        emit HiddenBountyCreated(
            bountyId, msg.sender, msg.value, submissionDeadline, judgeDeadline, enclaveAttestationSigner
        );
    }

    /// @notice Submit an encrypted answer. The enclave is the only entity that
    ///         can decrypt it.
    /// @param ciphertext     Encryption of the plaintext answer to the bounty's
    ///                       `enclaveEncryptionPubKey`. The contract is
    ///                       deliberately scheme-agnostic — clients and the
    ///                       enclave agree on (e.g.) ECIES over secp256k1 or
    ///                       X25519+ChaCha20-Poly1305 out of band.
    /// @param ephemeralPubKey Ephemeral pubkey for hybrid encryption (or empty
    ///                        if the scheme doesn't need one).
    function submitEncrypted(uint256 bountyId, bytes calldata ciphertext, bytes calldata ephemeralPubKey)
        external
    {
        Bounty storage b = bounties[bountyId];
        _expectPhase(b, Phase.Submission);
        if (block.timestamp > b.submissionDeadline) revert DeadlinePassed();
        if (_hasSubmitted[bountyId][msg.sender]) revert AlreadySubmitted();
        if (ciphertext.length == 0) revert EmptyCiphertext();

        _submissions[bountyId].push(
            EncryptedSubmission({participant: msg.sender, ciphertext: ciphertext, ephemeralPubKey: ephemeralPubKey})
        );
        _hasSubmitted[bountyId][msg.sender] = true;

        emit EncryptedSubmitted(bountyId, msg.sender, _submissions[bountyId].length - 1);
    }

    /// @notice Anchor the TEE batch-judging result on-chain.
    /// @param llmInput     Opaque payload that fully describes the LLM run
    ///                     (prompt template, rubric, batch output). Only its
    ///                     keccak digest is stored.
    /// @param attestation  secp256k1 signature, by the enclave's attestation
    ///                     key, over `keccak256(abi.encode("JUDGE", chainId,
    ///                     address(this), bountyId, keccak256(llmInput)))`,
    ///                     EIP-191 prefixed.
    function judgeAll(uint256 bountyId, bytes calldata llmInput, bytes calldata attestation) external {
        Bounty storage b = bounties[bountyId];

        if (b.phase == Phase.Submission && block.timestamp > b.submissionDeadline) {
            b.phase = Phase.Judging;
        }
        _expectPhase(b, Phase.Judging);
        if (block.timestamp > b.judgeDeadline) revert DeadlinePassed();

        bytes32 digest = keccak256(llmInput);
        bytes32 msgHash = _judgeMessageHash(bountyId, digest);
        if (!_verifyEnclaveSig(msgHash, attestation, b.enclaveAttestationSigner)) {
            revert BadAttestation();
        }

        b.judgmentDigest = digest;
        emit JudgingCompleted(bountyId, digest);
    }

    /// @notice Finalize the winner the enclave chose during batch judging.
    /// @param attestation  secp256k1 signature, by the enclave's attestation
    ///                     key, over `keccak256(abi.encode("FINALIZE",
    ///                     chainId, address(this), bountyId, winnerIndex,
    ///                     judgmentDigest))`, EIP-191 prefixed.
    function finalizeWinner(uint256 bountyId, uint256 winnerIndex, bytes calldata attestation) external {
        Bounty storage b = bounties[bountyId];
        _expectPhase(b, Phase.Judging);
        if (b.judgmentDigest == bytes32(0)) revert BadAttestation(); // judgeAll never ran

        EncryptedSubmission[] storage subs = _submissions[bountyId];
        if (winnerIndex >= subs.length) revert InvalidWinnerIndex();

        bytes32 msgHash = _finalizeMessageHash(bountyId, winnerIndex, b.judgmentDigest);
        if (!_verifyEnclaveSig(msgHash, attestation, b.enclaveAttestationSigner)) {
            revert BadAttestation();
        }

        b.winnerIndex = winnerIndex;
        b.winner = subs[winnerIndex].participant;
        b.phase = Phase.Finalized;

        emit WinnerFinalized(bountyId, winnerIndex, b.winner);
    }

    function claimReward(uint256 bountyId) external {
        Bounty storage b = bounties[bountyId];
        _expectPhase(b, Phase.Finalized);
        if (msg.sender != b.winner) revert NotWinner();
        if (b.rewardClaimed) revert RewardAlreadyClaimed();

        b.rewardClaimed = true;
        uint256 amount = b.reward;
        if (amount > 0) {
            (bool ok,) = payable(b.winner).call{value: amount}("");
            if (!ok) revert TransferFailed();
        }
        emit RewardClaimed(bountyId, b.winner, amount);
    }

    // ---------------------------------------------------------------------
    // Views / helpers
    // ---------------------------------------------------------------------

    function submissionCount(uint256 bountyId) external view returns (uint256) {
        return _submissions[bountyId].length;
    }

    function getEncryptedSubmission(uint256 bountyId, uint256 index)
        external
        view
        returns (address participant, bytes memory ciphertext, bytes memory ephemeralPubKey)
    {
        EncryptedSubmission storage s = _submissions[bountyId][index];
        return (s.participant, s.ciphertext, s.ephemeralPubKey);
    }

    function judgeMessageHash(uint256 bountyId, bytes calldata llmInput) external view returns (bytes32) {
        return _judgeMessageHash(bountyId, keccak256(llmInput));
    }

    function finalizeMessageHash(uint256 bountyId, uint256 winnerIndex, bytes32 judgmentDigest)
        external
        view
        returns (bytes32)
    {
        return _finalizeMessageHash(bountyId, winnerIndex, judgmentDigest);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _judgeMessageHash(uint256 bountyId, bytes32 llmDigest) private view returns (bytes32) {
        bytes32 inner = keccak256(abi.encode("JUDGE", block.chainid, address(this), bountyId, llmDigest));
        return _toEthSignedMessageHash(inner);
    }

    function _finalizeMessageHash(uint256 bountyId, uint256 winnerIndex, bytes32 judgmentDigest)
        private
        view
        returns (bytes32)
    {
        bytes32 inner =
            keccak256(abi.encode("FINALIZE", block.chainid, address(this), bountyId, winnerIndex, judgmentDigest));
        return _toEthSignedMessageHash(inner);
    }

    function _toEthSignedMessageHash(bytes32 h) private pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", h));
    }

    function _verifyEnclaveSig(bytes32 msgHash, bytes calldata sig, address expected) private pure returns (bool) {
        if (sig.length != 65) return false;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        // Reject high-s to prevent signature malleability.
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
            return false;
        }
        if (v != 27 && v != 28) return false;
        address recovered = ecrecover(msgHash, v, r, s);
        return recovered != address(0) && recovered == expected;
    }

    function _expectPhase(Bounty storage b, Phase expected) private view {
        if (b.phase != expected) revert InvalidPhase(expected, b.phase);
    }
}
