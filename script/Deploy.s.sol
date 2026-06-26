// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "../contracts/BountyJudge.sol";

contract Deploy is Script {
    function run() external returns (BountyJudge bj) {
        address judge = vm.envOr("JUDGE", address(0));
        uint256 pk = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(pk);
        bj = new BountyJudge(judge);
        vm.stopBroadcast();
    }
}
