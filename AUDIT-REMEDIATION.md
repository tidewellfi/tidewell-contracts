# Tidewell — remediation of the ContractWolf audit (November 27, 2026)

Audited source: `tidewellfi/tidewell-contracts`, commit `0d63d3b`. All changes below are in `contracts/`.
Tests: `forge test` — 290 tests pass, among them the new `test_audit_*` tests named per finding. The whole switch-over
(deploy script + timelock batch) was also run on a fork of Robinhood Chain mainnet, including keeper actions through
the KeeperGuard on live vaults, a position opened and closed in factory v4, fees reaching router v2, and a bundle
claim through bundler v2 on the existing bundle vault.

Deployed contracts cannot be upgraded. Where a finding is in live code, the fix is a new contract that the 48-hour
timelock switches to (`script/DeployAuditFixes.s.sol` deploys everything and writes the single timelock batch), and,
where existing vaults keep their code, a mitigation that applies to them as well. New contract addresses will be in
`deployments/mainnet-audit.json` after deployment.

| ID | Status | Fix |
|---|---|---|
| CW-002 (Major) | Resolved | New `src/KeeperGuard.sol` becomes the keeper of every factory (first factory, shapes factory, factory v4, bundle factory). The keeper wallet is its operator. It enforces, per position and for every vault version (the first-version vaults included): compound at most once per 4 hours, at most 4 keeper swaps per 24 hours, and a new `poke()` only once the last recorded price was used or expired. The guardian (admin Safe) can revoke the operator at once. Tests: `VaultV4.t.sol` `test_audit_guard_limitsTheKeeper`, `test_audit_guard_swapsPerDay` (first-version vault), same in `ShapedV4.t.sol`. |
| REVENUE-LOCK (Medium) | Resolved | `src/RevenueRouter.sol` (router v2): referral rewards earned in TIDE are paid in TIDE (`claimReferral`, `paidInKind`); tokens with no route to ETH can be marked `inKind` by the owner (timelock): referrers are paid in that token and `sweepInKind` moves the revenue to the safety fund; `convert`/`convertV4` refuse those tokens. The TIDE creator fees move to router v2 (`transferPonsRecipient`, in the timelock batch). Test: `AuditRevenue.t.sol` `test_tideReferral_paidInTide`, `test_unconvertibleToken_inKind`. |
| CW-002 (2) (Minor) | Resolved | `src/TidewellShapedVaultV4.sol`, `src/bundles/TidewellBundleVault.sol`: the keeper can `poke()` only once the last recorded price was used or expired. `src/TidewellShapedBase.sol` (`_checkKeeperSwap`, `KEEPER_SWAP_MARGIN_BPS`), `src/libraries/Shapes.sol` (`swapNeed`), `ShapesV3.sol`/`ShapesV4.sol` (external wrappers, contract size): a keeper swap is capped at what the range's ratio needs plus 10% (and 1% of the input held, for rounding); applies to compound and range moves in V3, V4 and bundle vaults. `src/bundles/TidewellBundler.sol`: a position gives at most `MAX_MOVE_SHARE` over a whole rebalance, not per move. Existing shaped vaults: poke and compound limits through the KeeperGuard. Tests: `test_audit_pokeOnlyWhenUsedOrExpired`, `test_audit_keeperSwapCapped`, `test_audit_rebalanceCapPerRebalance`. |
| CW-002 (3) (Minor) | Resolved | `src/BoostDistributor.sol` (boosts v2): a credit matures one to two days after it is made; until then the guardian (admin Safe) can cancel a wallet's unmatured credits (`cancelUnmatured`) and revoke the operator (`revokeOperator`). The keeper reports every credit it did not send itself. NatSpec corrected (`startRound` is operator-only; the operator is trusted to credit by liquidity, hence the guardian). Tests: `Boost.t.sol` `test_audit_creditsMature`, `test_audit_guardianStopsStolenOperator`, `test_audit_creditsOverManyDays`. |
| COMPOUND-SWEEP (Minor) | Resolved | `src/TidewellShapedVaultV3.sol`, `src/TidewellShapedVaultV4.sol`, `src/bundles/TidewellBundleVault.sol`: at 100% `compound()` reinvests only this position's own fees and unplaced amounts; the pair's other ready-to-claim balance is no longer swept. Existing vaults: the balance stays within the owner's own vault (no third-party loss). Test: `test_audit_fullReinvestDoesNotSweep`. |
| SWAP-POOL-HOOK (Minor) | Resolved | `src/TidewellFactory.sol`, `src/bundles/TidewellBundleFactory.sol`: `setSwapPool` refuses a hook not in `allowedHook`. `src/TidewellSwapper.sol` (swapper v2, set in every live factory by the timelock batch): a factory swap pool is used only if its hook is allowed; the bundles' swapper (`ownPoolOnly`) never uses it, so the bundler's keeper swaps stay in the bundle's own pools. Tests: `test_audit_swapPoolHookAllowlist`, `test_audit_bundleSwapperOwnPoolOnly`. |
| REFERRAL-LATE-LINK (Minor) | Resolved | New `src/ReferralRegistryV2.sol`: "new user" means no vault in any Tidewell factory (list set at deploy, new factories added only by the timelock); links and codes of the first registry carry over up to the switch (`setCutoff`, in the timelock batch), later links there are ignored. New `src/FeeDiscount.sol` (staking discount + registry v2 friend discount) is the factories' discount source, so the rule holds for the discount too. Router v2 pays referral rewards by registry v2. Tests: `AuditRevenue.t.sol` `test_registry_*`, `test_feeDiscount_stakingPlusFriend_capped`. |
| BUNDLE-DESYNC (Minor) | Resolved | `src/bundles/TidewellBundler.sol` (bundler v2): `withdraw`, `claim`, `compound` skip positions the owner closed in the vault, the holding is dropped when none are left, `open` opens a new position for a closed leg; `rebalance` refuses moves with a closed position. `src/bundles/TidewellBundleVault.sol`: `exists(id)`. Bundler v2 copies the bundles and holdings of the current bundler (`migrate`, once, before ownership goes to the timelock). Tests: `test_audit_closedLegSkippedThenFresh`, `test_audit_migrateBundler`. |
| TWAP-WINDOW (Minor) | Resolved | `src/TidewellFactory.sol`, `src/bundles/TidewellBundleFactory.sol`: `_averageTick` uses 10 minutes or at least `MIN_TWAP_WINDOW` (5 minutes), no 30-second fallback; `cardinalityTarget` defaults to 1,000. Live factories: `setCardinalityTarget(1000)` in the timelock batch; router v2 takes its price checks from factory v4. Chainlink is used wherever a feed exists. Test: `test_audit_factoryDefaults`. |
| BUNDLER-SWAP-QUOTA (Informational) | Resolved | `src/TidewellShapedBase.sol` (`_forOwner`, virtual), `src/bundles/TidewellBundleVault.sol` (override): the bundler acting for the vault's owner counts as the owner for keeper-swap limits. Test: `test_audit_ownerCompoundsNotKeeperSwaps`. |
| STAKE-DISCOUNT-TIMING (Informational) | Acknowledged | Intended: the staking discount applies from the first second to keep staking simple. The discount is capped (50% of the protocol fee, which is itself at most 10% of earned fees), so the effect is bounded. |
| SWC-103 (Informational) | Resolved | `src/TidewellSwapper.sol`, `src/interfaces/ITidewell.sol`, `src/interfaces/IUniswapV3.sol`: `pragma solidity 0.8.28;`. |
| SWC-131 (Informational) | Resolved | `src/TidewellFactory.sol`, `src/bundles/TidewellBundleFactory.sol`: `MAX_DISCOUNT_BPS` removed (the cap is enforced in the vaults and the discount source); bundle factory: `implementationV3` and `KIND_V3` removed. |

## Other changes made with the fixes

- `src/TidewellSwapper.sol`: constructor takes `ownPoolOnly` (scripts and tests updated).
- `script/DeployAuditFixes.s.sol`: deploys and wires all new contracts, offers them to the timelock, writes the timelock batch (accept ownership; keeper → KeeperGuard; swapper v2; fee recipient → router v2 with FeeDiscount; referrals → registry v2 + cutoff; cardinality 1,000; bundle vault v2 + bundler v2; TIDE creator fees → router v2).
- `test/ProjectLocker.t.sol`: test setup fix (out of the audited scope).
- Factory v4 (new positions) uses the fixed shaped vaults; existing vaults keep their code and are covered by the KeeperGuard and swapper v2.

## Deployed (Robinhood Chain mainnet, December 1, 2026)

Deployed from this code. Ownership of every new contract has been offered to the 48-hour timelock `0xcecf759fDd0C248f27e2357FBf6554abbD76274E`; the timelock accepts it, and switches the live system over, in the scheduled batch once the delay has passed.

| Contract | Address |
|---|---|
| ShapesV3 (library) (`src/libraries/ShapesV3.sol:ShapesV3`) | `0x9eeb56023a3c529e3418cb2758e62b2e652c6851` |
| ShapesV4 (library) (`src/libraries/ShapesV4.sol:ShapesV4`) | `0xb5a52709e322420614abca4397785932680f1702` |
| KeeperGuard (`src/KeeperGuard.sol:KeeperGuard`) | `0x420DB6a4B8d04E00c27d1D4aE1F6f20AC811888a` |
| Vault implementation v3 (factory v4) (`src/TidewellShapedVaultV3.sol:TidewellShapedVaultV3`) | `0x593eaf7456111b151a01331ff4ab80a839688439` |
| Vault implementation v4 (factory v4) (`src/TidewellShapedVaultV4.sol:TidewellShapedVaultV4`) | `0x3a225c57cf0a51dfe77fe4c71d7c9169e180cc8c` |
| Factory v4 (`src/TidewellFactory.sol:TidewellFactory`) | `0xf4F3cFA1E45D4f450581011D741A36D4BC09839B` |
| Referral registry v2 (`src/ReferralRegistryV2.sol:ReferralRegistryV2`) | `0x736b3209a53D0210E26107997f21a65213d5Bc4E` |
| FeeDiscount (`src/FeeDiscount.sol:FeeDiscount`) | `0xF8a750B3a8a69f72880b0C14fF897069Cf4821d8` |
| Revenue router v2 (`src/RevenueRouter.sol:RevenueRouter`) | `0xD369C45C97D35DE8ba2f7BEC6EB62D6a1157838A` |
| Swapper (first factory) (`src/TidewellSwapper.sol:TidewellSwapper`) | `0xAE1917f4277C3C86669E34BFF96697a5B3Af1e21` |
| Swapper (shapes factory) (`src/TidewellSwapper.sol:TidewellSwapper`) | `0xF2F8496f0F8B132A7d8640E33abd8E012fA68546` |
| Swapper (factory v4) (`src/TidewellSwapper.sol:TidewellSwapper`) | `0x616ced8dD6b711fC70Da6b88f84EFF56fA933EFd` |
| Swapper (bundles) (`src/TidewellSwapper.sol:TidewellSwapper`) | `0xF3025Acb519a4fF8570d232bA4544aDD2f942a81` |
| Bundle vault v2 (`src/bundles/TidewellBundleVault.sol:TidewellBundleVault`) | `0xCe419256a09b8969b7106B9340BD54815C2724C8` |
| Bundler v2 (`src/bundles/TidewellBundler.sol:TidewellBundler`) | `0x184dA1A336fDb58c63c321Cf49111717d4309950` |
| Boost distributor v2 (`src/BoostDistributor.sol:BoostDistributor`) | `0x8b8570C1900002D52a0409EeD4CDA6EF0a4085E0` |
