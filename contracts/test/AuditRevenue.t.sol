// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {RevenueRouter} from "../src/RevenueRouter.sol";
import {ReferralRegistry} from "../src/ReferralRegistry.sol";
import {ReferralRegistryV2} from "../src/ReferralRegistryV2.sol";
import {FeeDiscount} from "../src/FeeDiscount.sol";
import {MockERC20} from "./mocks/Mocks.t.sol";

/// A factory as the router and the registries see it: which addresses are vaults, which users have one, the keeper.
contract FakeFactory {
    mapping(address => bool) public isVault;
    mapping(address => mapping(uint8 => address)) public vaultOf;
    address public keeper;
    address public weth;

    constructor(address keeper_, address weth_) {
        keeper = keeper_;
        weth = weth_;
    }

    function addVault(address v) external {
        isVault[v] = true;
    }

    function giveVault(address user) external {
        vaultOf[user][1] = address(uint160(uint256(keccak256(abi.encode(user)))));
    }

    function link(address reg, address user, bytes8 code) external {
        ReferralRegistryV2(reg).setReferrerByCodeFor(user, code);
    }
}

/// A vault that pays a protocol fee to the router, as the real vaults do.
contract FeePayer {
    function pay(RevenueRouter router, address user, MockERC20 token, uint256 amount) external {
        token.transfer(address(router), amount);
        router.onProtocolFee(user, address(token), amount);
    }
}

contract FakeWell {
    mapping(address => uint256) public stakingDiscountBps;

    function set(address u, uint256 d) external {
        stakingDiscountBps[u] = d;
    }
}

/// Audit fixes REVENUE-LOCK, REFERRAL-LATE-LINK (ContractWolf, Nov 2026).
contract AuditRevenueTest is Test {
    FakeFactory first;
    FakeFactory shapes;
    ReferralRegistry old;
    ReferralRegistryV2 reg;
    RevenueRouter router;
    FeePayer vault;
    MockERC20 tide;
    MockERC20 odd; // a token with no route to ETH
    address timelock = makeAddr("timelock");
    address keeper = makeAddr("keeper");
    address inviter = makeAddr("inviter");
    address friend = makeAddr("friend");
    address safety = makeAddr("safety");
    address expansion = makeAddr("expansion");

    function setUp() public {
        first = new FakeFactory(keeper, address(0xEE));
        shapes = new FakeFactory(keeper, address(0xEE));
        old = new ReferralRegistry(address(first));
        address[] memory fs = new address[](2);
        fs[0] = address(first);
        fs[1] = address(shapes);
        reg = new ReferralRegistryV2(timelock, fs, address(old));
        router = new RevenueRouter(
            timelock, address(reg), address(shapes), makeAddr("well"), makeAddr("boosts"), makeAddr("burner"), safety, makeAddr("team")
        );
        vault = new FeePayer();
        shapes.addVault(address(vault));
        tide = new MockERC20("TIDE", 18);
        odd = new MockERC20("ODD", 18);
        tide.mint(address(vault), 1_000_000e18);
        odd.mint(address(vault), 1_000_000e18);
        vm.startPrank(timelock);
        router.setPons(address(0), address(0), address(0), address(tide));
        router.setExpansionReserve(expansion);
        vm.stopPrank();
        vm.prank(friend);
        reg.setReferrer(inviter);
    }

    // ------------------------------------------------------------ REVENUE-LOCK

    function test_tideReferral_paidInTide() public {
        vault.pay(router, friend, tide, 1_000e18);
        assertEq(router.referralOwed(inviter, address(tide)), 200e18);
        assertEq(router.claimableReferral(inviter, address(tide)), 200e18);
        assertTrue(router.paidInKind(address(tide)));
        address[] memory t = new address[](1);
        t[0] = address(tide);
        vm.prank(inviter);
        router.claimReferral(t);
        assertEq(tide.balanceOf(inviter), 200e18, "paid in TIDE");
        assertEq(router.referralTotal(address(tide)), 0);
        // The rest is still split as TIDE revenue, and the books balance.
        router.distribute(address(tide));
        assertEq(tide.balanceOf(address(router)), 0);
        assertEq(tide.balanceOf(expansion), 400e18);
    }

    function test_unconvertibleToken_inKind() public {
        vault.pay(router, friend, odd, 1_000e18);
        vm.prank(friend);
        vm.expectRevert();
        router.setInKind(address(odd), true); // owner only
        vm.prank(timelock);
        router.setInKind(address(odd), true);
        // No conversion any more: the referrer is paid in the token, the revenue goes to the safety fund.
        vm.prank(keeper);
        vm.expectRevert(RevenueRouter.UnknownPool.selector);
        router.convert(address(odd), 3000);
        address[] memory t = new address[](1);
        t[0] = address(odd);
        vm.prank(inviter);
        router.claimReferral(t);
        assertEq(odd.balanceOf(inviter), 200e18);
        vm.prank(timelock);
        router.sweepInKind(address(odd));
        assertEq(odd.balanceOf(safety), 800e18);
        assertEq(odd.balanceOf(address(router)), 0);
        vm.prank(timelock);
        vm.expectRevert(RevenueRouter.UnknownPool.selector);
        router.setInKind(address(tide), true); // TIDE is always paid in kind and split as TIDE
    }

    // ------------------------------------------------------------ REFERRAL-LATE-LINK

    function test_registry_newUsersOnly_inEveryFactory() public {
        address existing = makeAddr("existing");
        shapes.giveVault(existing); // a user of a later factory (the first registry never looked there)
        vm.prank(existing);
        vm.expectRevert(ReferralRegistryV2.NotNewUser.selector);
        reg.setReferrer(inviter);
        // The same late link still works in the first registry, but it does not count here.
        vm.prank(existing);
        old.setReferrer(inviter);
        assertEq(reg.referrerOf(existing), inviter, "before the switch every old link counts");
        vm.prank(timelock);
        reg.setCutoff();
        skip(1);
        address late = makeAddr("late");
        shapes.giveVault(late);
        vm.prank(late);
        old.setReferrer(inviter); // after the switch
        assertEq(reg.referrerOf(late), address(0), "after the switch: ignored");
        assertEq(reg.referrerOf(existing), inviter, "made before the switch: kept");
        assertEq(reg.discountBps(late), 0);
        vm.prank(timelock);
        vm.expectRevert(ReferralRegistryV2.AlreadySet.selector);
        reg.setCutoff();
    }

    function test_registry_carriesOverLinksAndCodes() public {
        address early = makeAddr("early");
        vm.prank(inviter);
        old.registerCode(bytes8("tide2k9x"));
        vm.prank(early);
        old.setReferrerByCode(bytes8("tide2k9x"));
        skip(1 days);
        vm.prank(timelock);
        reg.setCutoff();
        assertEq(reg.referrerOf(early), inviter, "link from before the switch");
        assertEq(reg.discountBps(early), 1000);
        assertEq(reg.ownerOfCode(bytes8("tide2k9x")), inviter, "code carried over");
        assertEq(reg.codeOf(inviter), bytes8("tide2k9x"));
        vm.prank(inviter);
        vm.expectRevert(ReferralRegistryV2.HasCode.selector);
        reg.registerCode(bytes8("abcdefgh"));
        vm.prank(makeAddr("x"));
        vm.expectRevert(ReferralRegistryV2.CodeTaken.selector);
        reg.registerCode(bytes8("tide2k9x"));
        vm.prank(early);
        vm.expectRevert(ReferralRegistryV2.AlreadyLinked.selector);
        reg.setReferrer(makeAddr("other"));
        // A new user links by the old code here.
        address newbie = makeAddr("newbie");
        vm.prank(newbie);
        reg.setReferrerByCode(bytes8("tide2k9x"));
        assertEq(reg.referrerOf(newbie), inviter);
    }

    function test_registry_factoriesOnly() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(ReferralRegistryV2.NotFactory.selector);
        reg.setReferrerByCodeFor(makeAddr("y"), bytes8("tide2k9x"));
        vm.prank(inviter);
        reg.registerCode(bytes8("abcdefgh"));
        address y = makeAddr("y");
        shapes.link(address(reg), y, bytes8("abcdefgh"));
        assertEq(reg.referrerOf(y), inviter);
        FakeFactory later = new FakeFactory(keeper, address(0xEE));
        vm.expectRevert();
        reg.addFactory(address(later)); // timelock only
        vm.prank(timelock);
        reg.addFactory(address(later));
        assertEq(reg.factoryCount(), 3);
        later.giveVault(makeAddr("z"));
        vm.prank(makeAddr("z"));
        vm.expectRevert(ReferralRegistryV2.NotNewUser.selector);
        reg.setReferrer(inviter);
    }

    function test_feeDiscount_stakingPlusFriend_capped() public {
        FakeWell well = new FakeWell();
        FeeDiscount d = new FeeDiscount(address(well), address(reg));
        assertEq(d.discountBps(friend), 1000);
        well.set(friend, 4500);
        assertEq(d.discountBps(friend), 5000, "capped at 50%");
        skip(91 days);
        assertEq(d.discountBps(friend), 4500, "friend discount ended");
    }
}
