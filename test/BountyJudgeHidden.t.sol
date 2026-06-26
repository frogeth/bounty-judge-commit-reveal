// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../contracts/BountyJudgeHidden.sol";

contract BountyJudgeHiddenTest is Test {
    BountyJudgeHidden bj;

    // Simulated TEE attestation key.
    uint256 enclaveKey = 0xA7715A77F60D0E1ECAFE;
    address enclaveSigner;

    // Simulated TEE encryption pubkey (opaque blob to the contract).
    bytes enclaveEncPubKey = hex"04abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefab";

    address creator = address(0xC0FFEE);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA401);

    uint256 constant REWARD = 1 ether;

    uint256 submissionDeadline;
    uint256 judgeDeadline;

    function setUp() public {
        enclaveSigner = vm.addr(enclaveKey);
        bj = new BountyJudgeHidden();
        vm.deal(creator, 10 ether);
        submissionDeadline = block.timestamp + 1 days;
        judgeDeadline = submissionDeadline + 1 days;
    }

    // ----------------------------------------------------------------
    // Helpers
    // ----------------------------------------------------------------

    function _createBounty() internal returns (uint256 id) {
        vm.prank(creator);
        id = bj.createHiddenBounty{value: REWARD}(
            submissionDeadline, judgeDeadline, enclaveEncPubKey, enclaveSigner
        );
    }

    function _signJudge(uint256 bountyId, bytes memory llmInput, uint256 signerKey) internal view returns (bytes memory) {
        bytes32 inner = keccak256(
            abi.encode("JUDGE", block.chainid, address(bj), bountyId, keccak256(llmInput))
        );
        bytes32 h = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, h);
        return abi.encodePacked(r, s, v);
    }

    function _signFinalize(uint256 bountyId, uint256 winnerIndex, bytes32 digest, uint256 signerKey)
        internal
        view
        returns (bytes memory)
    {
        bytes32 inner = keccak256(
            abi.encode("FINALIZE", block.chainid, address(bj), bountyId, winnerIndex, digest)
        );
        bytes32 h = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, h);
        return abi.encodePacked(r, s, v);
    }

    // ----------------------------------------------------------------
    // Happy path
    // ----------------------------------------------------------------

    function test_HappyPath_BatchJudging_AliceWins() public {
        uint256 id = _createBounty();

        vm.prank(alice);
        bj.submitEncrypted(id, hex"aa01", hex"aa02");
        vm.prank(bob);
        bj.submitEncrypted(id, hex"bb01", hex"bb02");
        vm.prank(carol);
        bj.submitEncrypted(id, hex"cc01", hex"cc02");

        vm.warp(submissionDeadline + 1);

        bytes memory llmInput = abi.encode("batched LLM result: winner=0, scores=[9,7,5]");
        bj.judgeAll(id, llmInput, _signJudge(id, llmInput, enclaveKey));

        bytes32 digest = keccak256(llmInput);
        bj.finalizeWinner(id, 0, _signFinalize(id, 0, digest, enclaveKey));

        uint256 before = alice.balance;
        vm.prank(alice);
        bj.claimReward(id);
        assertEq(alice.balance - before, REWARD, "winner paid");
    }

    // ----------------------------------------------------------------
    // Submission cases
    // ----------------------------------------------------------------

    function test_Revert_EmptyCiphertext() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        vm.expectRevert(BountyJudgeHidden.EmptyCiphertext.selector);
        bj.submitEncrypted(id, "", "");
    }

    function test_Revert_DoubleSubmit() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");
        vm.prank(alice);
        vm.expectRevert(BountyJudgeHidden.AlreadySubmitted.selector);
        bj.submitEncrypted(id, hex"02", hex"");
    }

    function test_Revert_SubmitAfterDeadline() public {
        uint256 id = _createBounty();
        vm.warp(submissionDeadline + 1);
        vm.prank(alice);
        vm.expectRevert(BountyJudgeHidden.DeadlinePassed.selector);
        bj.submitEncrypted(id, hex"01", hex"");
    }

    function test_Revert_CreateMissingEnclaveKeys() public {
        vm.prank(creator);
        vm.expectRevert(BountyJudgeHidden.MissingEnclaveKeys.selector);
        bj.createHiddenBounty{value: 0}(submissionDeadline, judgeDeadline, hex"", enclaveSigner);

        vm.prank(creator);
        vm.expectRevert(BountyJudgeHidden.MissingEnclaveKeys.selector);
        bj.createHiddenBounty{value: 0}(submissionDeadline, judgeDeadline, enclaveEncPubKey, address(0));
    }

    function test_Revert_CreateBadDeadlines() public {
        vm.prank(creator);
        vm.expectRevert(BountyJudgeHidden.InvalidDeadlines.selector);
        bj.createHiddenBounty{value: 0}(block.timestamp, judgeDeadline, enclaveEncPubKey, enclaveSigner);

        vm.prank(creator);
        vm.expectRevert(BountyJudgeHidden.InvalidDeadlines.selector);
        bj.createHiddenBounty{value: 0}(
            submissionDeadline, submissionDeadline, enclaveEncPubKey, enclaveSigner
        );
    }

    // ----------------------------------------------------------------
    // Attestation verification cases
    // ----------------------------------------------------------------

    function test_Revert_JudgeWithWrongSigner() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory llmInput = hex"deadbeef";
        uint256 wrongKey = 0xBADF00D;
        bytes memory badSig = _signJudge(id, llmInput, wrongKey);

        vm.expectRevert(BountyJudgeHidden.BadAttestation.selector);
        bj.judgeAll(id, llmInput, badSig);
    }

    function test_Revert_JudgeWithTamperedInput() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory original = hex"deadbeef";
        bytes memory tampered = hex"deadbeee";
        bytes memory sig = _signJudge(id, original, enclaveKey);

        vm.expectRevert(BountyJudgeHidden.BadAttestation.selector);
        bj.judgeAll(id, tampered, sig);
    }

    function test_Revert_JudgeCrossBountyReplay() public {
        uint256 id1 = _createBounty();
        // Advance time so deadlines on bounty 2 are also in the future.
        submissionDeadline = block.timestamp + 2 days;
        judgeDeadline = submissionDeadline + 1 days;
        uint256 id2 = _createBounty();

        vm.prank(alice);
        bj.submitEncrypted(id1, hex"01", hex"");
        vm.prank(alice);
        bj.submitEncrypted(id2, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory llmInput = hex"beef";
        bytes memory sigFor1 = _signJudge(id1, llmInput, enclaveKey);

        // Signature was bound to bountyId=id1; using it on id2 must fail.
        vm.expectRevert(BountyJudgeHidden.BadAttestation.selector);
        bj.judgeAll(id2, llmInput, sigFor1);
    }

    function test_Revert_FinalizeWithoutJudge() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        // Submission auto-advances to Judging on a judge call, but we skip it.
        // We need phase==Judging — call judgeAll? No, we want to test "judge never ran".
        // Force phase by failing judgeAll first? Simpler: judgeAll is required before finalize.
        // The contract requires Phase.Judging on finalize. Skipping judgeAll keeps phase=Submission.
        vm.expectRevert(
            abi.encodeWithSelector(
                BountyJudgeHidden.InvalidPhase.selector,
                BountyJudgeHidden.Phase.Judging,
                BountyJudgeHidden.Phase.Submission
            )
        );
        bj.finalizeWinner(id, 0, hex"");
    }

    function test_Revert_FinalizeWithBadAttestation() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory llmInput = hex"f00d";
        bj.judgeAll(id, llmInput, _signJudge(id, llmInput, enclaveKey));

        bytes32 digest = keccak256(llmInput);
        uint256 wrongKey = 0xBADF00D;
        bytes memory badSig = _signFinalize(id, 0, digest, wrongKey);
        vm.expectRevert(BountyJudgeHidden.BadAttestation.selector);
        bj.finalizeWinner(id, 0, badSig);
    }

    function test_Revert_FinalizeWithTamperedWinnerIndex() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");
        vm.prank(bob);
        bj.submitEncrypted(id, hex"02", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory llmInput = hex"f00d";
        bj.judgeAll(id, llmInput, _signJudge(id, llmInput, enclaveKey));

        bytes32 digest = keccak256(llmInput);
        // Signature says winner=0; attacker tries to flip to 1.
        bytes memory sigForZero = _signFinalize(id, 0, digest, enclaveKey);
        vm.expectRevert(BountyJudgeHidden.BadAttestation.selector);
        bj.finalizeWinner(id, 1, sigForZero);
    }

    function test_Revert_FinalizeWithInvalidIndex() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory llmInput = hex"f00d";
        bj.judgeAll(id, llmInput, _signJudge(id, llmInput, enclaveKey));

        bytes32 digest = keccak256(llmInput);
        bytes memory sig = _signFinalize(id, 99, digest, enclaveKey);
        vm.expectRevert(BountyJudgeHidden.InvalidWinnerIndex.selector);
        bj.finalizeWinner(id, 99, sig);
    }

    function test_Revert_JudgeAfterDeadline() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(judgeDeadline + 1);
        bytes memory llmInput = hex"f00d";
        vm.expectRevert(BountyJudgeHidden.DeadlinePassed.selector);
        bj.judgeAll(id, llmInput, _signJudge(id, llmInput, enclaveKey));
    }

    function test_Revert_MalformedSig() public {
        uint256 id = _createBounty();
        vm.prank(alice);
        bj.submitEncrypted(id, hex"01", hex"");

        vm.warp(submissionDeadline + 1);
        bytes memory llmInput = hex"f00d";
        vm.expectRevert(BountyJudgeHidden.BadAttestation.selector);
        bj.judgeAll(id, llmInput, hex"deadbeef"); // too short
    }

    function test_MessageHash_Helpers_MatchOnchainCheck() public {
        uint256 id = _createBounty();
        bytes memory llmInput = hex"01020304";
        bytes32 expected = keccak256(
            abi.encodePacked(
                "\x19Ethereum Signed Message:\n32",
                keccak256(abi.encode("JUDGE", block.chainid, address(bj), id, keccak256(llmInput)))
            )
        );
        assertEq(bj.judgeMessageHash(id, llmInput), expected);

        bytes32 digest = keccak256(llmInput);
        bytes32 expectedF = keccak256(
            abi.encodePacked(
                "\x19Ethereum Signed Message:\n32",
                keccak256(abi.encode("FINALIZE", block.chainid, address(bj), id, uint256(0), digest))
            )
        );
        assertEq(bj.finalizeMessageHash(id, 0, digest), expectedF);
    }
}
