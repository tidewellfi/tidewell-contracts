// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {TidewellFactory} from "../src/TidewellFactory.sol";
import {TidewellSwapper} from "../src/TidewellSwapper.sol";
import {TidewellShapedVaultV3} from "../src/TidewellShapedVaultV3.sol";
import {TidewellShapedVaultV4} from "../src/TidewellShapedVaultV4.sol";
import {RevenueRouter} from "../src/RevenueRouter.sol";
import {ReferralRegistryV2} from "../src/ReferralRegistryV2.sol";
import {FeeDiscount} from "../src/FeeDiscount.sol";
import {KeeperGuard} from "../src/KeeperGuard.sol";
import {BoostDistributor} from "../src/BoostDistributor.sol";
import {TidewellBundleVault} from "../src/bundles/TidewellBundleVault.sol";
import {TidewellBundler} from "../src/bundles/TidewellBundler.sol";

interface IOldFactory {
    function keeper() external view returns (address);
    function guardian() external view returns (address);
    function feeRecipient() external view returns (address);
    function feeDiscount() external view returns (address);
    function protocolFeeBps() external view returns (uint256);
    function maxSlippageBps() external view returns (uint256);
    function maxPriceDeviationBps() external view returns (uint256);
    function maxTickDeviation() external view returns (int24);
    function minCooldown() external view returns (uint32);
    function maxGasPrice() external view returns (uint256);
    function maxRefundWei() external view returns (uint256);
    function refundOverheadGas() external view returns (uint256);
    function openMode() external view returns (bool);
    function feeRank(address token) external view returns (uint8);
    function allowedHook(address hook) external view returns (bool);
    function positionManager() external view returns (address);
    function uniswapFactory() external view returns (address);
    function poolManager() external view returns (address);
    function positionManagerV4() external view returns (address);
    function permit2() external view returns (address);
    function weth() external view returns (address);
    function referrals() external view returns (address);
    function owner() external view returns (address);
}

interface IOldRouter {
    function split() external view returns (uint16, uint16, uint16, uint16, uint16);
    function refShareBps() external view returns (uint256);
    function convertSlippageBps() external view returns (uint256);
    function usdg() external view returns (address);
    function usdgWethFee() external view returns (uint24);
    function ponsEscrow() external view returns (address);
    function ponsHook() external view returns (address);
    function ponsFactory() external view returns (address);
    function tide() external view returns (address);
    function expansionReserve() external view returns (address);
    function stakingReserve() external view returns (address);
    function boostReserve() external view returns (address);
    function burner() external view returns (address);
    function safetyFund() external view returns (address);
    function team() external view returns (address);
}

interface IOldBoost {
    function roundCount() external view returns (uint256);
    function getRound(uint256 id) external view returns (BoostDistributor.Round memory);
    function roundLength() external view returns (uint256);
    function reserve() external view returns (address);
    function burner() external view returns (address);
}

interface IBundleFactoryOwner {
    function bundler() external view returns (address);
    function owner() external view returns (address);
    function protocolFeeBps() external view returns (uint256);
}

interface IKeeperSourced {
    function keeperSource() external view returns (address);
}

/// @notice Deploys the fixes of the ContractWolf audit (November 2026). Nothing live changes here: every new contract
///         is set up by the deploy wallet and offered to the 48-hour timelock, and the switch-over is ONE timelock batch
///         written out below as two Safe files (schedule now, execute 48 hours later). Until it is executed the app,
///         the keeper and every vault keep working exactly as they do now.
///         New: KeeperGuard (the keeper of every factory), Swapper v2 (shapes, first factory) and v2 for bundles,
///         factory v4 with the fixed shaped vaults (new positions), RevenueRouter v2, ReferralRegistryV2, FeeDiscount,
///         bundle vault v2 and bundler v2 (bundles and holdings copied from the current one), BoostDistributor v2.
/// @dev Reads deployments/mainnet.json, mainnet-bundles.json and mainnet-split.json; writes mainnet-audit.json and
///      the two Safe files mainnet-safe-audit-1-schedule.json / -2-execute.json.
contract DeployAuditFixes is Script {
    address constant UNIVERSAL_ROUTER = 0x204FAca1764B154221e35c0d20aBb3c525710498;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    /// The team wallet's bundle vault: the only vault that holds a bundle (checked on chain on 1 December 2026).
    address constant TEAM_BUNDLE_VAULT = 0x466C5D41c357375fB145a03f115fe90EBA0BAeA6;
    bytes32 constant SALT = keccak256("tidewell-audit-fixes-2026-12");
    uint256 constant DELAY = 48 hours;

    struct Live {
        address timelock;
        address adminSafe;
        address keeper;
        address well;
        IOldFactory first;
        IOldFactory shapes;
        address bundleFactory;
        address bundler;
        IOldRouter router;
        address burner; // buyback burner
        address locker; // permanent liquidity locker (revenue split)
        address boost;
    }

    struct New {
        KeeperGuard guard;
        ReferralRegistryV2 referrals;
        TidewellFactory factory;
        FeeDiscount discount;
        RevenueRouter router;
        TidewellSwapper swapperFirst;
        TidewellSwapper swapperShapes;
        TidewellSwapper swapperFactory;
        TidewellSwapper swapperBundles;
        TidewellBundleVault bundleVault;
        TidewellBundler bundler;
        BoostDistributor boost;
    }

    function run() external returns (New memory n) {
        Live memory l = _live();
        vm.startBroadcast();
        address me = msg.sender;
        n = _deploy(l, me);
        vm.stopBroadcast();
        _check(l, n);
        _save(n);
        _writeSafeBatches(l, n);
    }

    function _live() internal view returns (Live memory l) {
        string memory saved = vm.readFile(vm.envOr("MAINNET_JSON", string("../deployments/mainnet.json")));
        string memory bundles = vm.readFile(vm.envOr("BUNDLES_JSON", string("../deployments/mainnet-bundles.json")));
        string memory split = vm.readFile(vm.envOr("SPLIT_JSON", string("../deployments/mainnet-split.json")));
        l.timelock = vm.parseJsonAddress(saved, ".timelock");
        l.adminSafe = vm.parseJsonAddress(saved, ".adminSafe");
        l.keeper = vm.parseJsonAddress(saved, ".keeper");
        l.well = vm.parseJsonAddress(saved, ".well");
        l.first = IOldFactory(vm.parseJsonAddress(saved, ".factory"));
        l.shapes = IOldFactory(vm.parseJsonAddress(saved, ".factory3"));
        l.router = IOldRouter(vm.parseJsonAddress(saved, ".router"));
        l.burner = vm.parseJsonAddress(saved, ".burner");
        l.boost = vm.parseJsonAddress(saved, ".boostDistributor");
        l.bundleFactory = vm.parseJsonAddress(bundles, ".bundleFactory");
        l.bundler = IBundleFactoryOwner(l.bundleFactory).bundler();
        l.locker = vm.parseJsonAddress(split, ".liquidityLocker");
        // Everything that is switched over must be the timelock's.
        require(l.first.owner() == l.timelock && l.shapes.owner() == l.timelock, "factories not owned by the timelock");
        require(IBundleFactoryOwner(l.bundleFactory).owner() == l.timelock, "bundle factory not owned by the timelock");
        require(l.shapes.keeper() == l.keeper && l.first.keeper() == l.keeper, "keeper differs from the saved one");
    }

    function _deploy(Live memory l, address me) internal returns (New memory n) {
        IOldFactory s = l.shapes;
        address[] memory none = new address[](0);

        // KeeperGuard: the keeper wallet becomes its operator; factories and listed contracts are added below.
        n.guard = new KeeperGuard(me, l.keeper, l.adminSafe, s.weth(), none, none);

        // Factory v4 with the fixed shaped vaults. Fee recipient for now the current router (set to v2 below).
        n.factory = new TidewellFactory(
            me,
            TidewellFactory.Addresses({
                implementationV3: address(new TidewellShapedVaultV3()),
                implementationV4: address(new TidewellShapedVaultV4()),
                positionManager: s.positionManager(),
                uniswapFactory: s.uniswapFactory(),
                poolManager: s.poolManager(),
                positionManagerV4: s.positionManagerV4(),
                permit2: s.permit2(),
                weth: s.weth()
            }),
            address(n.guard),
            s.guardian(),
            s.feeRecipient()
        );

        // Referral registry v2: knows every factory; takes over the links and codes of the first one.
        address[] memory fs = new address[](4);
        fs[0] = address(l.first);
        fs[1] = address(s);
        fs[2] = l.bundleFactory;
        fs[3] = address(n.factory);
        n.referrals = new ReferralRegistryV2(me, fs, s.referrals());
        n.discount = new FeeDiscount(l.well, address(n.referrals));

        // Revenue router v2, with every setting of the current one; its keeper and price checks come from factory v4.
        IOldRouter r = l.router;
        n.router = new RevenueRouter(
            me, address(n.referrals), address(n.factory), r.stakingReserve(), r.boostReserve(), r.burner(), r.safetyFund(), r.team()
        );
        {
            (uint16 st, uint16 bo, uint16 bu, uint16 sa, uint16 te) = r.split();
            n.router.setSplit(RevenueRouter.Split(st, bo, bu, sa, te));
        }
        n.router.setRefShare(r.refShareBps());
        n.router.setConvertSlippage(r.convertSlippageBps());
        n.router.setUsdg(r.usdg(), r.usdgWethFee());
        n.router.setExpansionReserve(r.expansionReserve());
        n.router.setPons(r.ponsEscrow(), r.ponsHook(), r.ponsFactory(), r.tide());
        n.router.setFactory(address(l.first), true);
        n.router.setFactory(address(s), true);
        n.router.setFactory(l.bundleFactory, true);

        // Swappers (v2: hook allowlist; the bundles' one stays in the bundle's own pools).
        n.swapperFirst = new TidewellSwapper(address(l.first), s.poolManager(), s.permit2(), UNIVERSAL_ROUTER, false);
        n.swapperShapes = new TidewellSwapper(address(s), s.poolManager(), s.permit2(), UNIVERSAL_ROUTER, false);
        n.swapperFactory = new TidewellSwapper(address(n.factory), s.poolManager(), s.permit2(), UNIVERSAL_ROUTER, false);
        n.swapperBundles = new TidewellSwapper(l.bundleFactory, s.poolManager(), s.permit2(), UNIVERSAL_ROUTER, true);

        // Factory v4: the settings of the shapes factory.
        TidewellFactory f = n.factory;
        f.setSwapper(address(n.swapperFactory));
        f.setFee(address(n.router), s.protocolFeeBps(), address(n.discount));
        f.setLimits(s.maxSlippageBps(), s.maxPriceDeviationBps(), s.maxTickDeviation(), s.minCooldown());
        f.setGasRefund(s.maxGasPrice(), s.maxRefundWei(), s.refundOverheadGas());
        f.setReferrals(address(n.referrals));
        f.setFeeRank(USDG, s.feeRank(USDG));
        if (s.openMode()) f.setOpenMode(true);
        address ponsHook = r.ponsHook();
        if (ponsHook != address(0) && s.allowedHook(ponsHook)) f.setHookAllowed(ponsHook, true);

        // Bundles: the fixed vault code and a bundler with the current bundles and holdings.
        n.bundleVault = new TidewellBundleVault();
        n.bundler = new TidewellBundler(me, l.bundleFactory, USDG, r.tide());
        address[] memory holders = new address[](1);
        holders[0] = TEAM_BUNDLE_VAULT;
        n.bundler.migrate(l.bundler, holders);

        // Boosts v2: its first round starts where the current round ends.
        IOldBoost ob = IOldBoost(l.boost);
        address[] memory bf = new address[](4);
        bf[0] = address(n.factory);
        bf[1] = address(s);
        bf[2] = address(l.first);
        bf[3] = l.bundleFactory;
        n.boost = new BoostDistributor(me, l.adminSafe, l.keeper, ob.roundLength(), bf, ob.reserve(), ob.burner());
        uint256 rc = ob.roundCount();
        uint64 nextStart = rc == 0 ? uint64(block.timestamp + 3 days) : ob.getRound(rc).end;
        if (nextStart < block.timestamp + 3 days) nextStart = uint64(block.timestamp + 3 days);
        n.boost.setFirstStart(nextStart);

        // KeeperGuard: the factories whose vaults it serves and the other contracts the keeper works with.
        KeeperGuard g = n.guard;
        g.addFactory(address(l.first));
        g.addFactory(address(s));
        g.addFactory(address(n.factory));
        g.addFactory(l.bundleFactory);
        g.setListed(address(l.router), true); // convert the old router's last tokens
        g.setListed(address(n.router), true);
        g.setListed(address(n.bundler), true); // bundle rebalance
        g.setListed(l.burner, true); // buyback (its keeper comes from the first factory)
        g.setListed(l.locker, true); // permanent liquidity locker
        g.setListed(address(l.first), true); // swap pool settings
        g.setListed(address(s), true);
        g.setListed(address(n.factory), true);
        g.setListed(l.bundleFactory, true);

        // Everything to the timelock (it accepts in the batch).
        g.transferOwnership(l.timelock);
        n.referrals.transferOwnership(l.timelock);
        n.router.transferOwnership(l.timelock);
        f.transferOwnership(l.timelock);
        n.bundler.transferOwnership(l.timelock);
        n.boost.transferOwnership(l.timelock);
    }

    function _check(Live memory l, New memory n) internal view {
        require(n.factory.keeper() == address(n.guard), "factory keeper");
        require(n.factory.feeRecipient() == address(n.router), "factory fee recipient");
        require(n.factory.feeDiscount() == address(n.discount), "factory discount");
        require(n.factory.referrals() == address(n.referrals), "factory referrals");
        require(address(n.router.referrals()) == address(n.referrals), "router referrals");
        require(n.router.tide() == l.router.tide(), "router tide");
        require(n.guard.operator() == l.keeper, "guard operator");
        require(n.guard.factoryCount() == 4, "guard factories");
        require(n.referrals.factoryCount() == 4, "registry factories");
        require(n.bundler.bundleCount() > 0 && n.bundler.migrated(), "bundles copied");
        require(n.swapperBundles.ownPoolOnly() && !n.swapperShapes.ownPoolOnly(), "swappers");
        require(n.guard.pendingOwner() == l.timelock && n.router.pendingOwner() == l.timelock, "offered to the timelock");
        require(IKeeperSourced(l.burner).keeperSource() == address(l.first), "burner keeper source");
    }

    function _save(New memory n) internal {
        string memory k = "audit";
        vm.serializeAddress(k, "keeperGuard", address(n.guard));
        vm.serializeAddress(k, "referralsV2", address(n.referrals));
        vm.serializeAddress(k, "factory4", address(n.factory));
        vm.serializeAddress(k, "feeDiscount", address(n.discount));
        vm.serializeAddress(k, "routerV2", address(n.router));
        vm.serializeAddress(k, "swapperFirst", address(n.swapperFirst));
        vm.serializeAddress(k, "swapperShapes", address(n.swapperShapes));
        vm.serializeAddress(k, "swapper4", address(n.swapperFactory));
        vm.serializeAddress(k, "bundleSwapperV2", address(n.swapperBundles));
        vm.serializeAddress(k, "bundleVaultV2", address(n.bundleVault));
        vm.serializeAddress(k, "bundlerV2", address(n.bundler));
        vm.serializeAddress(k, "boostDistributorV2", address(n.boost));
        vm.serializeUint(k, "fromBlock", block.number);
        string memory json = vm.serializeBool(k, "live", false);
        vm.writeJson(json, vm.envOr("AUDIT_OUT", string("../deployments/mainnet-audit.json")));
    }

    // ---------------------------------------------------------------- the switch-over, one timelock batch

    function _calls(Live memory l, New memory n)
        internal
        view
        returns (address[] memory t, bytes[] memory d)
    {
        t = new address[](27);
        d = new bytes[](27);
        uint256 i;
        // 1. The new contracts become the timelock's.
        address[6] memory owned =
            [address(n.guard), address(n.referrals), address(n.router), address(n.factory), address(n.bundler), address(n.boost)];
        for (uint256 k; k < 6; ++k) (t[i], d[i++]) = (owned[k], abi.encodeWithSignature("acceptOwnership()"));
        // 2. The keeper of every factory becomes the KeeperGuard.
        address[3] memory fac = [address(l.first), address(l.shapes), l.bundleFactory];
        for (uint256 k; k < 3; ++k) (t[i], d[i++]) = (fac[k], abi.encodeWithSignature("setKeeper(address)", address(n.guard)));
        // 3. Swapper v2 in every live factory.
        (t[i], d[i++]) = (address(l.first), abi.encodeWithSignature("setSwapper(address)", address(n.swapperFirst)));
        (t[i], d[i++]) = (address(l.shapes), abi.encodeWithSignature("setSwapper(address)", address(n.swapperShapes)));
        (t[i], d[i++]) = (l.bundleFactory, abi.encodeWithSignature("setSwapper(address)", address(n.swapperBundles)));
        // 4. Protocol fees to router v2, with the discount of registry v2.
        (t[i], d[i++]) = (
            address(l.first),
            abi.encodeWithSignature("setFee(address,uint256,address)", address(n.router), l.first.protocolFeeBps(), address(n.discount))
        );
        (t[i], d[i++]) = (
            address(l.shapes),
            abi.encodeWithSignature("setFee(address,uint256,address)", address(n.router), l.shapes.protocolFeeBps(), address(n.discount))
        );
        (t[i], d[i++]) = (
            l.bundleFactory,
            abi.encodeWithSignature(
                "setFee(address,uint256,address)", address(n.router), IBundleFactoryOwner(l.bundleFactory).protocolFeeBps(), address(n.discount)
            )
        );
        // 5. Invite codes link in registry v2; from now on, late links in the first registry no longer count.
        (t[i], d[i++]) = (address(l.first), abi.encodeWithSignature("setReferrals(address)", address(n.referrals)));
        (t[i], d[i++]) = (address(l.shapes), abi.encodeWithSignature("setReferrals(address)", address(n.referrals)));
        (t[i], d[i++]) = (address(n.referrals), abi.encodeWithSignature("setCutoff()"));
        // 6. Longer price history for the price checks of the v3 vaults.
        (t[i], d[i++]) = (address(l.first), abi.encodeWithSignature("setCardinalityTarget(uint16)", uint16(1000)));
        (t[i], d[i++]) = (address(l.shapes), abi.encodeWithSignature("setCardinalityTarget(uint16)", uint16(1000)));
        (t[i], d[i++]) = (l.bundleFactory, abi.encodeWithSignature("setCardinalityTarget(uint16)", uint16(1000)));
        // 7. Bundles: fixed vault code for new bundle vaults, the fixed bundler.
        (t[i], d[i++]) = (l.bundleFactory, abi.encodeWithSignature("setImplementation(address)", address(n.bundleVault)));
        (t[i], d[i++]) = (l.bundleFactory, abi.encodeWithSignature("setBundler(address)", address(n.bundler)));
        // 8. The TIDE creator fees from Pons go to router v2.
        (t[i], d[i++]) = (address(l.router), abi.encodeWithSignature("transferPonsRecipient(address)", address(n.router)));
        // 9. Router v2 also takes the fees of factory v4 (already listed as its price-check factory) - nothing to do.
        //    Boosts: the current distributor finishes its round; v2 starts where it ends.
        require(i <= t.length, "batch size");
        assembly {
            mstore(t, i)
            mstore(d, i)
        }
    }

    function _writeSafeBatches(Live memory l, New memory n) internal {
        (address[] memory t, bytes[] memory d) = _calls(l, n);
        uint256[] memory v = new uint256[](t.length);
        bytes memory schedule = abi.encodeWithSignature(
            "scheduleBatch(address[],uint256[],bytes[],bytes32,bytes32,uint256)", t, v, d, bytes32(0), SALT, DELAY
        );
        bytes memory execute = abi.encodeWithSignature(
            "executeBatch(address[],uint256[],bytes[],bytes32,bytes32)", t, v, d, bytes32(0), SALT
        );
        vm.writeFile(
            vm.envOr("AUDIT_SAFE_1", string("../deployments/mainnet-safe-audit-1-schedule.json")),
            _batch(
                "Tidewell: audit fixes (step 1 of 2)",
                "Plans the switch to the fixed contracts of the ContractWolf audit: KeeperGuard as keeper, swapper v2, router v2, referral registry v2, bundles v2. Can be executed 48 hours later.",
                l.timelock,
                schedule
            )
        );
        vm.writeFile(
            vm.envOr("AUDIT_SAFE_2", string("../deployments/mainnet-safe-audit-2-execute.json")),
            _batch(
                "Tidewell: audit fixes (step 2 of 2)",
                "Executes the planned switch. Only works 48 hours after step 1, and only after the keeper update is on the server.",
                l.timelock,
                execute
            )
        );
        console.log("Safe batch calls:", t.length);
        console.log("KeeperGuard     ", address(n.guard));
        console.log("Factory v4      ", address(n.factory));
        console.log("Router v2       ", address(n.router));
        console.log("Registry v2     ", address(n.referrals));
        console.log("Bundler v2      ", address(n.bundler));
        console.log("Boosts v2       ", address(n.boost));
    }

    function _batch(string memory name, string memory description, address to, bytes memory data)
        internal
        view
        returns (string memory)
    {
        return string.concat(
            '{\n  "version": "1.0",\n  "chainId": "4663",\n  "createdAt": ',
            vm.toString(block.timestamp * 1000),
            ',\n  "meta": {\n    "name": "',
            name,
            '",\n    "description": "',
            description,
            '"\n  },\n  "transactions": [\n    {\n      "to": "',
            vm.toString(to),
            '",\n      "value": "0",\n      "data": "',
            vm.toString(data),
            '",\n      "contractMethod": null,\n      "contractInputsValues": null\n    }\n  ]\n}\n'
        );
    }
}
