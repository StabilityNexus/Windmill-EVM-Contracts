<!-- Don't delete it -->
<div name="readme-top"></div>

<!-- Organization Logo -->
<div align="center" style="display: flex; align-items: center; justify-content: center; gap: 16px;">
  <img alt="Windmill" src="public/windmill-logo.svg" width="120">
  <img alt="Stability Nexus" src="public/stability.svg" width="175">
</div>

&nbsp;

<div align="center">

[![Static Badge](https://img.shields.io/badge/Stability_Nexus-Windmill_Contracts-228B22?style=for-the-badge&labelColor=FFC517)](https://github.com/StabilityNexus/Windmill-EVM-Contracts)

</div>

<!-- Organization/Project Social Handles -->
<p align="center">
<!-- Telegram -->
<a href="https://t.me/StabilityNexus">
<img src="https://img.shields.io/badge/Telegram-black?style=flat&logo=telegram&logoColor=white&logoSize=auto&color=24A1DE" alt="Telegram Badge"/></a>
&nbsp;&nbsp;
<!-- X (formerly Twitter) -->
<a href="https://x.com/StabilityNexus">
<img src="https://img.shields.io/twitter/follow/StabilityNexus" alt="X (formerly Twitter) Badge"/></a>
&nbsp;&nbsp;
<!-- Discord -->
<a href="https://discord.gg/YzDKeEfWtS">
<img src="https://img.shields.io/discord/995968619034984528?style=flat&logo=discord&logoColor=white&logoSize=auto&label=Discord&labelColor=5865F2&color=57F287" alt="Discord Badge"/></a>
&nbsp;&nbsp;
<!-- OpenSSF Scorecard -->
<a href="https://securityscorecards.dev/viewer/?uri=github.com/StabilityNexus/Windmill-EVM-Contracts">
<img src="https://api.securityscorecards.dev/projects/github.com/StabilityNexus/Windmill-EVM-Contracts/badge" alt="OpenSSF Scorecard"/></a>
</p>

---

<div align="center">
<h1>Windmill EVM Contracts</h1>
</div>

**Windmill EVM Contracts** contains the core smart contracts of **Windmill Exchange** — a decentralized on-chain order matching engine with configurable dynamic pricing curves and autonomous keeper matching.

Orders (buy and sell) are submitted on-chain and continuously matched by keeper bots. Matching rewards are earned by keepers based on configurable price curves, and all settlements happen atomically on-chain.

---

## 🔗 Repository Links

1. [Web UI](https://github.com/StabilityNexus/Windmill-EVM-WebUI)
2. [Keeper Bots](https://github.com/StabilityNexus/Windmill-EVM-Keeper)
3. [Main Repository](https://github.com/StabilityNexus/Windmill-EVM-Contracts)

---

## 🚀 Features

- **On-chain order matching**: buy and sell orders stored on-chain in `OrderStorage` and `PairStorage` and matched atomically.
- **Dynamic pricing curves**: configurable `PriceCurve` and `MathUtils` libraries drive matching rewards.
- **Safe token handling**: `TokenTransfer` library with reentrancy-aware ERC20 transfers.
- **Auction-based incentive model**: keepers earn on each executed match.
- **Gasless order intents (EIP-712)**: makers sign orders off-chain; any relayer can submit them on-chain using the maker's existing ERC-20 allowance.
- **Foundry toolchain**: build, fuzz, gas-snapshot, and Slither workflows out of the box.

---

## Architecture

```text
src/
├── core/
│   └── WindmillExchange.sol   # Core exchange + matching logic
├── interfaces/
│   ├── IWindmillExchange.sol  # Public exchange interface
│   └── IERC20.sol             # Minimal ERC20 interface
├── libraries/
│   ├── MathUtils.sol          # Safe math helpers
│   ├── PriceCurve.sol         # Configurable dynamic pricing curves
│   └── TokenTransfer.sol      # Reentrancy-aware token transfers
├── storage/
│   ├── OrderStorage.sol       # Order book storage
│   └── PairStorage.sol        # Trading pair storage
└── types/
    └── OrderTypes.sol         # Core structs (Order, OrderType)

script/
└── DeployWindmill.s.sol       # Deployment script (Foundry)

test/
└── WindmillExchange.t.sol     # Core test suite
```

### Flow

```mermaid
flowchart LR
    U[User / Trader] -->|createOrder| X(WindmillExchange)
    K[Keeper Bot] -->|matchOrders / matchOrdersBatch| X
    X -->|store| OS[(OrderStorage)]
    X -->|price curve| PC[[PriceCurve]]
    X -->|transfer| TT[[TokenTransfer]]
    X -->|settle + pay keeper| U
    K -.->|scan OrderCreated events| X
```

### Gasless order intents (EIP-712)

Makers can sign an `OrderIntent` off-chain and let any relayer submit it on-chain:

1. Approve the exchange for `tokenIn`.
2. Sign the EIP-712 typed data with domain `{ name: "WindmillExchange", version: "1", chainId, verifyingContract: exchange }` and primary type:

   ```text
   OrderIntent(address maker,address tokenIn,address tokenOut,uint256 amountIn,uint256 startPrice,int256 slope,uint256 minPrice,uint256 maxPrice,uint256 expiry,bool isBuy,uint256 nonce,uint256 deadline)
   ```

3. The relayer calls `createOrderWithSignature(intent, signature)` at or before `deadline`, using `orderIntentNonces(maker)` as `nonce`.

The exchange verifies the signature, consumes the nonce, pulls `tokenIn` from the maker's ERC-20 allowance and stores a normal order for keepers to match. `OrderIntentConsumed` records the relayer and order ID. Native ETH is not accepted for signed intents; use WETH and an ERC-20 allowance instead.

### Reading a pair's orders

`getOrdersByPair(tokenA, tokenB, cursor, limit)` reads `limit` slots starting at `cursor` and returns the ids of the orders that are still open.

- **Cursor**: each order keeps the slot it was created in, so `cursor` counts slots, not open orders.
- **Count**: cancelled and filled orders are skipped, so a page can be short or empty while later pages still hold open orders. Do not stop at a short page.
- **Page size**: `limit` is capped at 500 slots.

```js
const limit = 500;
const slotCount = Number(await exchange.getPairSlotCount(tokenA, tokenB));
const ids = [];
for (let cursor = 0; cursor < slotCount; cursor += limit) {
  ids.push(...(await exchange.getOrdersByPair(tokenA, tokenB, cursor, limit)));
}
```

`getPairSlotCount(tokenA, tokenB)` counts every slot of that pair, including those of cancelled and filled orders, and excludes other pairs. Use it rather than `totalOrders()`, which counts orders across all pairs and would cause extra empty reads.

**Storage trade-off**: slots of closed orders are never reclaimed, so a pair's list grows by one slot per order created. Creating, cancelling and matching orders do not loop over the list, so their cost does not grow with it. Reading a full pair does take more calls as its history grows.

---

## 🛠️ Tech Stack

| Layer | Technology |
|---|---|
| Language | Solidity `^0.8.23` |
| Framework | [Foundry](https://getfoundry.sh/) (forge, cast, anvil) |
| Libraries | OpenZeppelin + forge-std (via `lib/`) |
| Static analysis | Slither (CI) |

---

## 📁 Repository Structure

```text
.
├── .github/workflows/     # CI, security, gas, fuzz, release pipelines
├── lib/                   # Foundry dependencies (git submodules)
├── public/                # Logos and static assets
├── script/                # Forge deployment scripts
├── src/                   # Solidity source contracts
├── test/                  # Forge test suite
├── foundry.toml           # Foundry config (RPCs, verifiers)
├── foundry.lock           # Locked dependency versions
├── Deployments.md         # Deployment records
└── README.md
```

---

## 🚀 Getting Started

### Prerequisites

| Tool | Version | Install |
|---|---|---|
| `git` | any | [git-scm.com](https://git-scm.com/) |
| `foundryup` | latest | See [getfoundry.sh](https://getfoundry.sh/) |
| `forge` / `cast` / `anvil` | latest | run `foundryup` after install |

Verify installation:

```bash
forge --version
anvil --version
cast --version
```

### Installation

```bash
# 1. Clone with submodules
git clone --recurse-submodules https://github.com/StabilityNexus/Windmill-EVM-Contracts
cd Windmill-EVM-Contracts

# 2. If you forgot --recurse-submodules
git submodule update --init --recursive

# 3. Install/update Foundry dependencies
forge install
```

### Build

```bash
forge build
```

### Test

```bash
# Run all tests
forge test

# Verbose output (logs and traces)
forge test -vvv

# Run a specific test
forge test --match-test test_matchOrders_success_fullFill -vvv
```

### Coverage

```bash
forge coverage
forge coverage --report lcov
genhtml lcov.info --output-directory coverage/
```

### Gas Snapshot

```bash
forge snapshot          # generate snapshot
forge snapshot --diff   # compare against last snapshot
```

### Format & Lint

```bash
forge fmt              # format Solidity files
forge fmt --check      # check without writing (used in CI)
```

---

## 🔧 Deployment

> Make sure your `.env` is configured before deploying. See `.env.example` and [Deployments.md](Deployments.md).
> `WETH_ADDRESS` is required in `.env` on every network except Ethereum Mainnet (`chainId == 1`).

```bash
# Fork-test / local deployment with Anvil
anvil   # in one terminal

# Deploy (set RPC url for your target network)
forge script script/DeployWindmill.s.sol \
  --rpc-url <RPC_URL> \
  --broadcast \
  --verify \
  -vvvv
```

RPC aliases (`ethereum`, `sepolia`, `base`, `polygon`, etc.) are pre-configured in `foundry.toml`.

---

## Supported Networks

| Network | Chain ID |
|---|---|
| Ethereum (Mainnet) | 1 |
| Ethereum Classic (Mainnet) | 61 |
| Polygon PoS (Mainnet) | 137 |
| BNB Smart Chain (Mainnet) | 56 |
| Base (Mainnet) | 8453 |
| Avalanche C-Chain (Mainnet) | 43114 |
| Sepolia (Testnet) | 11155111 |
| Mordor (ETC Testnet) | 63 |

---

## CI/CD Workflows

| Workflow | Trigger | What it does |
|---|---|---|
| `ci.yml` | Push / PR | Format check → Build → Unit tests → Coverage report |
| `security-slither.yml` | Push / PR | Slither static analysis for vulnerabilities |
| `gas-snapshot.yml` | Push / PR | Gas baseline and regression checks |
| `merge-conflict-labeler.yml` | PR / Push to `main` | Labels conflicting PRs `merge-conflict`, notifies the contributor, removes the label when resolved |
| `nightly-fuzz.yml` | Nightly (cron) | Deep fuzz & invariant testing |
| `release.yml` | Tag push | Builds and publishes release artifacts |

### Merge conflict notifications

`merge-conflict-labeler.yml` checks open PRs on PR updates and after pushes to `main`. When a PR has merge conflicts it is labelled `merge-conflict` (created automatically if missing) and the PR author is pinged in a comment with rebase instructions. The label is removed automatically once conflicts are resolved, and no repeat comments are posted while a PR stays conflicted.

To also post conflict alerts in `#windmill-exchange`, maintainers can configure the optional repository secret `DISCORD_MERGE_CONFLICT_WEBHOOK` with a Discord channel webhook URL.

---

## 🔒 Security

- Static analysis is run on every PR via **Slither** (`.github/workflows/security-slither.yml`).
- **CodeRabbit** AI review is enabled via `.coderabbit.yaml`.
- Deep fuzz runs nightly to catch edge cases.

> Found a vulnerability? Please **do not open a public issue**. Contact the Stability Nexus team privately via [Discord](https://discord.gg/YzDKeEfWtS) or [Telegram](https://t.me/StabilityNexus).

---

## 🙌 Contributing

⭐ Don't forget to star this repository if you find it useful! ⭐

Thank you for considering contributing to this project! Please read our [Contribution Guidelines](./CONTRIBUTING.md) first — they cover the mandatory Discord workflow and our AI-use disclosure policy.

---

## 📍 License

See [COPYRIGHT.md](COPYRIGHT.md) and [DCO.md](DCO.md) for intellectual property and sign-off details.

---

## 💪 Thanks To All Contributors

[![Contributors](https://contrib.rocks/image?repo=StabilityNexus/Windmill-EVM-Contracts)](https://github.com/StabilityNexus/Windmill-EVM-Contracts/graphs/contributors)

© Stability Nexus