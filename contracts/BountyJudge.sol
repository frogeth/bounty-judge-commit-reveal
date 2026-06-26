// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title BountyJudge - Privacy-Preserving Bounty with Commit-Reveal
/// @notice Participants submit a commitment hash during the submission window,
///         then reveal their plaintext answer + salt after the window closes.
///         Only valid revealed answers are forwarded to AI judging.
contract BountyJudge {
    enum Phase {
        None,
        Submission,
        Reveal,
        Judging,
        Finalized
    }

    struct Bounty {
        address creator;
        uint256 reward;
        uint256 submissionDeadline;
        uint256 revealDeadline;
        Phase phase;
        uint256 winnerIndex;
        address winner;
        bool rewardClaimed;
        bytes32 judgmentDigest;
    }

    struct Submission {
        address participant;
        bytes32 commitment;
        string answer;
        bool revealed;
    }

    address public immutable judge;

    uint256 public nextBountyId;
    mapping(uint256 => Bounty) public bounties;

    mapping(uint256 => Submission[]) private _submissions;
    mapping(uint256 => mapping(address => uint256)) private _submissionIndexPlusOne;

    event BountyCreated(
        uint256 indexed bountyId,
        address indexed creator,
        uint256 reward,
        uint256 submissionDeadline,
        uint256 revealDeadline
    );
    event CommitmentSubmitted(uint256 indexed bountyId, address indexed participant, bytes32 commitment);
    event AnswerRevealed(uint256 indexed bountyId, address indexed participant, uint256 submissionIndex);
    event JudgingCompleted(uint256 indexed bountyId, bytes32 judgmentDigest, uint256 validEntries);
    event WinnerFinalized(uint256 indexed bountyId, uint256 winnerIndex, address winner);
    event RewardClaimed(uint256 indexed bountyId, address indexed winner, uint256 amount);

    error InvalidPhase(Phase expected, Phase actual);
    error InvalidDeadlines();
    error DeadlinePassed();
    error DeadlineNotReached();
    error AlreadyCommitted();
    error NoCommitment();
    error AlreadyRevealed();
    error CommitmentMismatch();
    error NotJudge();
    error NotWinner();
    error NoValidReveals();
    error InvalidWinnerIndex();
    error RewardAlreadyClaimed();
    error TransferFailed();

    modifier onlyJudge() {
        if (msg.sender != judge) revert NotJudge();
        _;
    }

    constructor(address _judge) {
        judge = _judge == address(0) ? msg.sender : _judge;
    }

    // ---------------------------------------------------------------------
    // Lifecycle: create -> submit -> reveal -> judge -> finalize -> claim
    // ---------------------------------------------------------------------

    function createBounty(uint256 submissionDeadline, uint256 revealDeadline)
        external
        payable
        returns (uint256 bountyId)
    {
        if (submissionDeadline <= block.timestamp || revealDeadline <= submissionDeadline) {
            revert InvalidDeadlines();
        }

        bountyId = nextBountyId++;
        bounties[bountyId] = Bounty({
            creator: msg.sender,
            reward: msg.value,
            submissionDeadline: submissionDeadline,
            revealDeadline: revealDeadline,
            phase: Phase.Submission,
            winnerIndex: 0,
            winner: address(0),
            rewardClaimed: false,
            judgmentDigest: bytes32(0)
        });

        emit BountyCreated(bountyId, msg.sender, msg.value, submissionDeadline, revealDeadline);
    }

    /// @notice Submit a hidden commitment during the submission window.
    /// @dev    commitment = keccak256(abi.encodePacked(answer, salt, msg.sender, bountyId))
    function submitCommitment(uint256 bountyId, bytes32 commitment) external {
        Bounty storage b = bounties[bountyId];
        _expectPhase(b, Phase.Submission);
        if (block.timestamp > b.submissionDeadline) revert DeadlinePassed();
        if (_submissionIndexPlusOne[bountyId][msg.sender] != 0) revert AlreadyCommitted();

        _submissions[bountyId].push(
            Submission({participant: msg.sender, commitment: commitment, answer: "", revealed: false})
        );
        _submissionIndexPlusOne[bountyId][msg.sender] = _submissions[bountyId].length;

        emit CommitmentSubmitted(bountyId, msg.sender, commitment);
    }

    /// @notice Reveal the plaintext answer after the submission deadline.
    /// @dev    The contract recomputes keccak256(answer, salt, msg.sender, bountyId)
    ///         and rejects any mismatch.
    function revealAnswer(uint256 bountyId, string calldata answer, bytes32 salt) external {
        Bounty storage b = bounties[bountyId];

        // Auto-advance to Reveal phase the first time anyone reveals after the deadline.
        if (b.phase == Phase.Submission && block.timestamp > b.submissionDeadline) {
            b.phase = Phase.Reveal;
        }
        _expectPhase(b, Phase.Reveal);
        if (block.timestamp > b.revealDeadline) revert DeadlinePassed();

        uint256 idxPlusOne = _submissionIndexPlusOne[bountyId][msg.sender];
        if (idxPlusOne == 0) revert NoCommitment();

        Submission storage s = _submissions[bountyId][idxPlusOne - 1];
        if (s.revealed) revert AlreadyRevealed();

        bytes32 expected = keccak256(abi.encodePacked(answer, salt, msg.sender, bountyId));
        if (expected != s.commitment) revert CommitmentMismatch();

        s.answer = answer;
        s.revealed = true;

        emit AnswerRevealed(bountyId, msg.sender, idxPlusOne - 1);
    }

    /// @notice Run AI judging over all valid revealed answers.
    /// @param llmInput Opaque payload (e.g., signed LLM response or batched prompt
    ///                 output) supplied by the judge oracle. Stored only as a digest.
    function judgeAll(uint256 bountyId, bytes calldata llmInput) external onlyJudge {
        Bounty storage b = bounties[bountyId];

        if (block.timestamp > b.revealDeadline) {
            if (b.phase == Phase.Submission || b.phase == Phase.Reveal) {
                b.phase = Phase.Judging;
            }
        }
        _expectPhase(b, Phase.Judging);

        uint256 validCount = _validRevealCount(bountyId);
        if (validCount == 0) revert NoValidReveals();

        b.judgmentDigest = keccak256(llmInput);
        emit JudgingCompleted(bountyId, b.judgmentDigest, validCount);
    }

    /// @notice Finalize the winner index chosen by the AI judge.
    /// @param winnerIndex Index into the submissions array. Must point to a
    ///                    revealed submission.
    function finalizeWinner(uint256 bountyId, uint256 winnerIndex) external onlyJudge {
        Bounty storage b = bounties[bountyId];
        _expectPhase(b, Phase.Judging);

        Submission[] storage subs = _submissions[bountyId];
        if (winnerIndex >= subs.length) revert InvalidWinnerIndex();
        if (!subs[winnerIndex].revealed) revert InvalidWinnerIndex();

        b.winnerIndex = winnerIndex;
        b.winner = subs[winnerIndex].participant;
        b.phase = Phase.Finalized;

        emit WinnerFinalized(bountyId, winnerIndex, b.winner);
    }

    /// @notice Winner pulls the bounty reward after finalization.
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
    // Views
    // ---------------------------------------------------------------------

    function submissionCount(uint256 bountyId) external view returns (uint256) {
        return _submissions[bountyId].length;
    }

    function getSubmission(uint256 bountyId, uint256 index)
        external
        view
        returns (address participant, bytes32 commitment, string memory answer, bool revealed)
    {
        Submission storage s = _submissions[bountyId][index];
        return (s.participant, s.commitment, s.answer, s.revealed);
    }

    /// @notice Helper for an off-chain judge: returns indices + answers of all
    ///         valid revealed submissions in deterministic order.
    function getRevealedAnswers(uint256 bountyId)
        external
        view
        returns (uint256[] memory indices, string[] memory answers, address[] memory participants)
    {
        Submission[] storage subs = _submissions[bountyId];
        uint256 n = _validRevealCount(bountyId);

        indices = new uint256[](n);
        answers = new string[](n);
        participants = new address[](n);

        uint256 j;
        for (uint256 i; i < subs.length; ++i) {
            if (subs[i].revealed) {
                indices[j] = i;
                answers[j] = subs[i].answer;
                participants[j] = subs[i].participant;
                ++j;
            }
        }
    }

    function computeCommitment(string calldata answer, bytes32 salt, address participant, uint256 bountyId)
        external
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(answer, salt, participant, bountyId));
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    function _expectPhase(Bounty storage b, Phase expected) private view {
        if (b.phase != expected) revert InvalidPhase(expected, b.phase);
    }

    function _validRevealCount(uint256 bountyId) private view returns (uint256 count) {
        Submission[] storage subs = _submissions[bountyId];
        for (uint256 i; i < subs.length; ++i) {
            if (subs[i].revealed) ++count;
        }
    }
}
