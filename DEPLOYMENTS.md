# Deployments

## Ritual Chain (chainId 1979)

| Field | Value |
|---|---|
| Contract | `BountyJudge` (Required Track, commit reveal) |
| Address | `0x3c51D61F657fa04CF8AB420130c21B6DdC426eFb` |
| Deploy tx | `0xf023f1310fc0c0fe400f3d1d8493b6c79e7a725fb50bfd4f838f3fd59d5f02a1` |
| Deployer (judge) | `0x51D0A5CBe5666ad3EEe303f0d16FcDe9C5Cd3009` |
| RPC | `https://rpc.ritualfoundation.org` |

The constructor was called with `_judge = address(0)`, which makes the deployer the judge per the contract logic.

### Reproducing the deploy

```bash
export PATH="$HOME/.foundry/bin:$PATH"
export PRIVATE_KEY=0xYOUR_KEY

forge create contracts/BountyJudge.sol:BountyJudge \
  --rpc-url https://rpc.ritualfoundation.org \
  --private-key $PRIVATE_KEY \
  --broadcast \
  --constructor-args 0x0000000000000000000000000000000000000000
```
