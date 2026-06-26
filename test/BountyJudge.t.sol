// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/BountyJudge.sol";

contract BountyJudgeTest is Test {
    BountyJudge bj;

    address judge = address(0xDEAD0DDE);
    address creator = address(0xC0FFEE);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA401);

    uint256 constant REWARD = 1 ether;

    uint256 submissionDeadline;
    uint256 revealDeadline;

    function setUp() public {
        bj = new BountyJudge(judge);
        vm.deal(creator, 10 ether);

        submissionDeadline = block.timestamp + 1 days;
        revealDeadline = submissionDeadline + 1 days;
    }

    // -----------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------

    function _createBounty() internal returns (uint256 id) {
        vm.prank(creator);
        id = bj.createBounty{value: REWARD}(submissionDeadline, revealDeadline);
    }

    function _commitment(string memory answer, bytes32 salt, address who, uint256 id)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(answer, salt, who, id));
    }

    // -----------------------------------------------------------------
    // Happy path
    // -----------------------------------------------------------------

    function test_HappyPath_ThreeParticipants_AlicePicked() public {
        uint256 id = _createBounty();

        bytes32 saltA = bytes32(uint256(1));
        bytes32 saltB = bytes32(uint256(2));
        bytes32 saltC = bytes32(uint256(3));

        string memory ansA = "alice answer";
        string memory ansB = "bob answer";
        string memory ansC = "carol answer";

        vm.prank(alice);
        bj.submitCommitment(id, _commitment(ansA, saltA, alice, id));
        vm.prank(bob);
        bj.submitCommitment(id, _commitment(ansB, saltB, bob, id));
        vm.prank(carol);
        bj.submitCommitment(id, _commitment(ansC, saltC, carol, id));

        // Move to reveal window
        vm.warp(submissionDeadline + 1);

        vm.prank(alice);
        bj.revealAnswer(id, ansA, saltA);
        vm.prank(bob);
        bj.revealAnswer(id, ansB, saltB);
        vm.prank(carol);
        bj.revealAnswer(id, ansC, saltC);

        // Move past reveal deadline
        vm.warp(revealDeadline + 1);

        bytes memory llmInput = abi.encode("llm response: winner=0");
        vm.prank(judge);
        bj.judgeAll(id, llmInput);

        vm.prank(judge);
        bj.finalizeWinner(id, 0);

        uint256 aliceBalBefore = alice.balance;
        vm.prank(alice);
        bj.claimReward(id);
        assertEq(alice.balance - aliceBalBefore, REWARD, "winner got reward");
    }

    // -----------------------------------------------------------------
    // Reveal-specific cases the assignment requires
    // -----------------------------------------------------------------

    function test_Revert_RevealBeforeSubmissionDeadline() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(42));
        string memory ans = "early";

        vm.prank(alice);
        bj.submitCommitment(id, _commitment(ans, salt, alice, id));

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                BountyJudge.InvalidPhase.selector,
                BountyJudge.Phase.Reveal,
                BountyJudge.Phase.Submission
            )
        );
        bj.revealAnswer(id, ans, salt);
    }

    function test_Revert_RevealAfterRevealDeadline() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(7));
        string memory ans = "late";

        vm.prank(alice);
        bj.submitCommitment(id, _commitment(ans, salt, alice, id));

        vm.warp(revealDeadline + 1);
        vm.prank(alice);
        vm.expectRevert(BountyJudge.DeadlinePassed.selector);
        bj.revealAnswer(id, ans, salt);
    }

    function test_Revert_RevealWithWrongAnswer() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(0xBEEF));

        vm.prank(alice);
        bj.submitCommitment(id, _commitment("real answer", salt, alice, id));

        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        vm.expectRevert(BountyJudge.CommitmentMismatch.selector);
        bj.revealAnswer(id, "fake answer", salt);
    }

    function test_Revert_RevealWithWrongSalt() public {
        uint256 id = _createBounty();
        bytes32 saltGood = bytes32(uint256(1));
        bytes32 saltBad = bytes32(uint256(2));

        vm.prank(alice);
        bj.submitCommitment(id, _commitment("answer", saltGood, alice, id));

        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        vm.expectRevert(BountyJudge.CommitmentMismatch.selector);
        bj.revealAnswer(id, "answer", saltBad);
    }

    function test_Revert_RevealByDifferentSender_DueToHashBinding() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(9));
        string memory ans = "answer";

        vm.prank(alice);
        bj.submitCommitment(id, _commitment(ans, salt, alice, id));

        vm.warp(submissionDeadline + 1);
        // Bob has no commitment at all
        vm.prank(bob);
        vm.expectRevert(BountyJudge.NoCommitment.selector);
        bj.revealAnswer(id, ans, salt);
    }

    function test_Revert_DoubleReveal() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(11));
        string memory ans = "answer";

        vm.prank(alice);
        bj.submitCommitment(id, _commitment(ans, salt, alice, id));

        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        bj.revealAnswer(id, ans, salt);

        vm.prank(alice);
        vm.expectRevert(BountyJudge.AlreadyRevealed.selector);
        bj.revealAnswer(id, ans, salt);
    }

    function test_Revert_DoubleCommit() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(13));

        vm.prank(alice);
        bj.submitCommitment(id, _commitment("a", salt, alice, id));
        vm.prank(alice);
        vm.expectRevert(BountyJudge.AlreadyCommitted.selector);
        bj.submitCommitment(id, _commitment("b", salt, alice, id));
    }

    function test_Revert_CommitAfterDeadline() public {
        uint256 id = _createBounty();
        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        vm.expectRevert(BountyJudge.DeadlinePassed.selector);
        bj.submitCommitment(id, bytes32(uint256(1)));
    }

    function test_Judge_SkipsUnrevealedSubmissions() public {
        uint256 id = _createBounty();
        bytes32 saltA = bytes32(uint256(1));
        bytes32 saltB = bytes32(uint256(2));

        vm.prank(alice);
        bj.submitCommitment(id, _commitment("a", saltA, alice, id));
        vm.prank(bob);
        bj.submitCommitment(id, _commitment("b", saltB, bob, id));

        vm.warp(submissionDeadline + 1);
        // Only alice reveals.
        vm.prank(alice);
        bj.revealAnswer(id, "a", saltA);

        vm.warp(revealDeadline + 1);
        vm.prank(judge);
        bj.judgeAll(id, hex"00");

        // Cannot pick bob — he never revealed.
        vm.prank(judge);
        vm.expectRevert(BountyJudge.InvalidWinnerIndex.selector);
        bj.finalizeWinner(id, 1);

        vm.prank(judge);
        bj.finalizeWinner(id, 0);

        (,, address[] memory participants) = bj.getRevealedAnswers(id);
        assertEq(participants.length, 1);
        assertEq(participants[0], alice);
    }

    function test_Revert_JudgeAll_NoReveals() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(1));
        vm.prank(alice);
        bj.submitCommitment(id, _commitment("a", salt, alice, id));

        vm.warp(revealDeadline + 1);
        vm.prank(judge);
        vm.expectRevert(BountyJudge.NoValidReveals.selector);
        bj.judgeAll(id, hex"");
    }

    function test_Revert_NonJudge_CannotJudge() public {
        uint256 id = _createBounty();
        bytes32 salt = bytes32(uint256(1));
        vm.prank(alice);
        bj.submitCommitment(id, _commitment("a", salt, alice, id));
        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        bj.revealAnswer(id, "a", salt);
        vm.warp(revealDeadline + 1);

        vm.prank(alice);
        vm.expectRevert(BountyJudge.NotJudge.selector);
        bj.judgeAll(id, hex"");
    }

    function test_ComputeCommitment_MatchesOnChainCheck() public {
        uint256 id = _createBounty();
        bytes32 salt = keccak256("salty");
        string memory ans = "the meaning of life";
        bytes32 c = bj.computeCommitment(ans, salt, alice, id);

        vm.prank(alice);
        bj.submitCommitment(id, c);
        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        bj.revealAnswer(id, ans, salt); // would revert on mismatch
    }
}
