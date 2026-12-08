// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockUSDC} from "./MockUSDC.sol";
import {MeritJob} from "../src/MeritJob.sol";
import {Insurance} from "../src/Insurance.sol";
import {AttestationVerifier} from "../src/AttestationVerifier.sol";
import {Escrow} from "../src/Escrow.sol";
import {Stake} from "../src/Stake.sol";
import {PredictionMarket} from "../src/PredictionMarket.sol";
import {MeritVerificationHook} from "../src/MeritVerificationHook.sol";
import {IACPHook} from "../src/interfaces/IACPHook.sol";

/// USDC-like token with a blocklist: transfers TO a blocked address revert.
contract OpBlockUSDC {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public blocked;

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function mint(address to, uint256 amt) external {
        balanceOf[to] += amt;
    }

    function approve(address s, uint256 amt) external returns (bool) {
        allowance[msg.sender][s] = amt;
        return true;
    }

    function transfer(address to, uint256 amt) external returns (bool) {
        _t(msg.sender, to, amt);
        return true;
    }

    function transferFrom(address from, address to, uint256 amt) external returns (bool) {
        allowance[from][msg.sender] -= amt;
        _t(from, to, amt);
        return true;
    }

    function _t(address from, address to, uint256 amt) internal {
        require(!blocked[to], "blocked");
        balanceOf[from] -= amt;
        balanceOf[to] += amt;
    }
}

/// Hook that reverts in beforeAction when told to.
contract OpHook is IACPHook {
    error HookBoom();

    bool public revertBefore;

    function setRevert(bool b) external {
        revertBefore = b;
    }

    function beforeAction(uint256, bytes4, bytes calldata) external view {
        if (revertBefore) revert HookBoom();
    }

    function afterAction(uint256, bytes4, bytes calldata) external {}

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }
}

contract OpHookFactory {
    function deploy() external returns (MeritVerificationHook) {
        return new MeritVerificationHook(address(0));
    }
}

contract ReviewOpenTest is Test {
    MockUSDC internal usdc;
    MeritJob internal job;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal mallory = makeAddr("mallory");

    function setUp() public {
        usdc = new MockUSDC();
        job = new MeritJob(address(usdc));
    }

    // ---------------------------------------------------------- helpers
    function _approve(address tokenAddr, address who, address spender, uint256 amt) internal {
        MockUSDC(tokenAddr).mint(who, amt);
        vm.prank(who);
        MockUSDC(tokenAddr).approve(spender, type(uint256).max);
    }

    function _mkJob(address client, address provider, address evaluator, uint256 exp, address hook)
        internal
        returns (uint256 id)
    {
        vm.prank(client);
        id = job.createJob(provider, evaluator, exp, "d", hook);
    }

    function _fundSubmit(uint256 id, address client, address provider, uint256 amt) internal {
        vm.prank(provider);
        job.setBudget(id, amt, "");
        _approve(address(usdc), client, address(job), amt);
        vm.prank(client);
        job.fund(id, "");
        vm.prank(provider);
        job.submit(id, bytes32("d"), "");
    }

    // ---------------------------------------------------------- F-02
    /// OPEN FINDING F-02: provider can change the budget after the client saw it; fund() has no expected-amount binding.
    function test_F02_providerRepricesBeforeFundAndClientPaysNewPrice() public {
        uint256 id = _mkJob(alice, bob, carol, block.timestamp + 1 days, address(0));
        vm.prank(bob);
        job.setBudget(id, 100e6, "");
        assertEq(job.getJob(id).budget, 100e6); // client inspects 100
        vm.prank(bob);
        job.setBudget(id, 500e6, ""); // provider re-quotes
        _approve(address(usdc), alice, address(job), 1000e6);
        vm.prank(alice);
        job.fund(id, "");
        assertEq(usdc.balanceOf(address(job)), 500e6);
        assertEq(usdc.balanceOf(alice), 500e6);
    }

    // ---------------------------------------------------------- F-03
    /// OPEN FINDING F-03: anyone can bind a zero-premium policy covering an underwriter's whole free pool, locking it.
    function test_F03_anyoneCanLockUnderwriterPoolWithZeroPremium() public {
        Insurance ins = new Insurance(address(usdc), makeAddr("arbiter"));
        address uw = makeAddr("uw");
        _approve(address(usdc), uw, address(ins), 1000e6);
        vm.prank(uw);
        ins.deposit(1000e6);

        vm.prank(mallory); // no USDC, no relation to uw
        ins.bind(bytes32("grief"), uw, 0, 1000e6);

        assertEq(ins.poolOf(uw), 0);
        assertEq(ins.reservedOf(uw), 1000e6);
        vm.prank(uw);
        vm.expectRevert(Insurance.InsufficientPool.selector);
        ins.withdraw(1);
    }

    // ---------------------------------------------------------- F-04
    /// OPEN FINDING F-04: a late 1-wei YES staker, just before the oracle resolves YES, takes the entire pool.
    function test_F04_lateYesStakerCollectsWholeNoPool() public {
        PredictionMarket pm = new PredictionMarket(address(usdc), makeAddr("oracle"));
        bytes32 m = bytes32("m");
        _approve(address(usdc), carol, address(pm), 100e6);
        _approve(address(usdc), dave, address(pm), 1);
        vm.prank(carol);
        pm.stake(m, false, 100e6);
        vm.prank(dave);
        pm.stake(m, true, 1);
        vm.prank(pm.oracle());
        pm.resolve(m, true);

        vm.prank(dave);
        pm.redeem(m);
        assertEq(usdc.balanceOf(dave), 100e6 + 1);
        assertEq(usdc.balanceOf(address(pm)), 0);
        vm.prank(carol);
        vm.expectRevert(PredictionMarket.NothingToRedeem.selector);
        pm.redeem(m);
    }

    // ---------------------------------------------------------- F-06
    /// OPEN FINDING F-06: a blocklisted payee makes Escrow.release revert, leaving the job Locked forever.
    function test_F06_escrowReleaseToBlocklistedPayeeReverts() public {
        OpBlockUSDC t = new OpBlockUSDC();
        Escrow esc = new Escrow(address(t));
        t.mint(alice, 100e6);
        vm.prank(alice);
        t.approve(address(esc), type(uint256).max);
        vm.prank(alice);
        esc.lock(bytes32("j"), bob, carol, 100e6);
        t.setBlocked(bob, true);

        vm.prank(carol);
        vm.expectRevert(bytes("blocked"));
        esc.release(bytes32("j"));
        assertTrue(esc.stateOf(bytes32("j")) == Escrow.State.Locked);
        assertEq(t.balanceOf(address(esc)), 100e6);
    }

    /// OPEN FINDING F-06: a blocklisted buyer makes Insurance.resolve(valid) revert, leaving the reservation in place.
    function test_F06_insuranceValidClaimToBlocklistedBuyerReverts() public {
        OpBlockUSDC t = new OpBlockUSDC();
        address arbiter = makeAddr("arbiter");
        Insurance ins = new Insurance(address(t), arbiter);
        address uw = makeAddr("uw");
        t.mint(uw, 100e6);
        vm.prank(uw);
        t.approve(address(ins), type(uint256).max);
        vm.prank(uw);
        ins.deposit(100e6);
        vm.prank(alice);
        ins.bind(bytes32("p"), uw, 0, 60e6);
        t.setBlocked(alice, true);

        vm.prank(arbiter);
        vm.expectRevert(bytes("blocked"));
        ins.resolve(bytes32("p"), true);
        assertEq(ins.reservedOf(uw), 60e6);
        (,,,, Insurance.State st) = ins.policies(bytes32("p"));
        assertTrue(st == Insurance.State.Bound);
    }

    /// OPEN FINDING F-06: a blocklisted provider makes MeritJob.complete revert, so the job cannot be paid out.
    function test_F06_meritJobCompleteToBlocklistedProviderReverts() public {
        OpBlockUSDC t = new OpBlockUSDC();
        MeritJob j = new MeritJob(address(t));
        vm.prank(alice);
        uint256 id = j.createJob(bob, carol, block.timestamp + 1 days, "d", address(0));
        vm.prank(bob);
        j.setBudget(id, 10e6, "");
        t.mint(alice, 10e6);
        vm.prank(alice);
        t.approve(address(j), type(uint256).max);
        vm.prank(alice);
        j.fund(id, "");
        vm.prank(bob);
        j.submit(id, bytes32("d"), "");
        t.setBlocked(bob, true);

        vm.prank(carol);
        vm.expectRevert(bytes("blocked"));
        j.complete(id, bytes32("ok"), "");
        assertTrue(j.getJob(id).status == MeritJob.JobStatus.Submitted);
    }

    // ---------------------------------------------------------- F-07
    /// OPEN FINDING F-07: if the Escrow validator goes inactive, the buyer has no way to recover locked funds.
    function test_F07_escrowFundsUnrecoverableWithInactiveValidator() public {
        Escrow esc = new Escrow(address(usdc));
        _approve(address(usdc), alice, address(esc), 100e6);
        vm.prank(alice);
        esc.lock(bytes32("j"), bob, carol, 100e6);
        vm.warp(block.timestamp + 365 days);

        vm.startPrank(alice);
        vm.expectRevert(Escrow.NotValidator.selector);
        esc.refund(bytes32("j"));
        esc.dispute(bytes32("j"));
        vm.expectRevert(Escrow.NotValidator.selector);
        esc.resolve(bytes32("j"), false);
        vm.stopPrank();
        assertEq(usdc.balanceOf(address(esc)), 100e6);
        assertEq(usdc.balanceOf(alice), 0);
    }

    /// OPEN FINDING F-07: if the Insurance arbiter goes inactive, the reservation is stuck and the pool cannot be freed.
    function test_F07_insuranceReservationStuckWithInactiveArbiter() public {
        Insurance ins = new Insurance(address(usdc), makeAddr("arbiter"));
        address uw = makeAddr("uw");
        _approve(address(usdc), uw, address(ins), 100e6);
        vm.prank(uw);
        ins.deposit(100e6);
        vm.prank(alice);
        ins.bind(bytes32("p"), uw, 0, 100e6);
        vm.warp(block.timestamp + 365 days);

        vm.prank(alice);
        vm.expectRevert(Insurance.NotArbiter.selector);
        ins.resolve(bytes32("p"), true);
        vm.prank(uw);
        vm.expectRevert(Insurance.InsufficientPool.selector);
        ins.withdraw(1);
        assertEq(ins.reservedOf(uw), 100e6);
    }

    /// OPEN FINDING F-07: if the PredictionMarket oracle goes inactive, stakers cannot recover their stake.
    function test_F07_marketStakeUnrecoverableWithInactiveOracle() public {
        PredictionMarket pm = new PredictionMarket(address(usdc), makeAddr("oracle"));
        _approve(address(usdc), alice, address(pm), 50e6);
        vm.prank(alice);
        pm.stake(bytes32("m"), true, 50e6);
        vm.warp(block.timestamp + 365 days);

        vm.prank(alice);
        vm.expectRevert(PredictionMarket.NotResolved.selector);
        pm.redeem(bytes32("m"));
        vm.prank(alice);
        vm.expectRevert(PredictionMarket.NotOracle.selector);
        pm.resolve(bytes32("m"), true);
        assertEq(usdc.balanceOf(address(pm)), 50e6);
    }

    /// OPEN FINDING F-07: a MeritJob created with expiredAt == 0 can never be claimRefund'ed by the client.
    function test_F07_meritJobWithZeroExpiryCannotBeRefunded() public {
        uint256 id = _mkJob(alice, bob, carol, 0, address(0));
        _fundSubmit(id, alice, bob, 10e6);
        vm.warp(block.timestamp + 365 days);
        vm.prank(alice);
        vm.expectRevert(MeritJob.NotExpired.selector);
        job.claimRefund(id);
        assertEq(usdc.balanceOf(address(job)), 10e6);
    }

    // ---------------------------------------------------------- F-08
    /// OPEN FINDING F-08: createJob accepts a past expiry, so the client can claimRefund a Submitted job at once.
    function test_F08_pastExpiryLetsClientRefundSubmittedJobBeforeEvaluator() public {
        vm.warp(1000);
        uint256 id = _mkJob(alice, bob, carol, 1, address(0)); // expiredAt already in the past
        assertEq(job.getJob(id).expiredAt, 1);
        _fundSubmit(id, alice, bob, 10e6);

        vm.prank(alice);
        job.claimRefund(id); // client wins the race
        assertEq(usdc.balanceOf(alice), 10e6);
        assertTrue(job.getJob(id).status == MeritJob.JobStatus.Expired);

        vm.prank(carol); // evaluator would have approved
        vm.expectRevert(MeritJob.BadState.selector);
        job.complete(id, bytes32("ok"), "");
        assertEq(usdc.balanceOf(bob), 0);
    }

    // ---------------------------------------------------------- F-10
    /// OPEN FINDING F-10: verify() accepts any digest the auditor ever signed, with no chain/contract binding.
    function test_F10_verifyAcceptsUnrelatedDigestWithNoDomainBinding() public {
        uint256 pk = 0xA11CE;
        AttestationVerifier v1 = new AttestationVerifier(vm.addr(pk));
        AttestationVerifier v2 = new AttestationVerifier(vm.addr(pk));
        bytes32 unrelated = keccak256("some unrelated message the auditor signed elsewhere");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, unrelated);
        assertTrue(v1.verify(unrelated, v, r, s));
        assertTrue(v2.verify(unrelated, v, r, s)); // other contract instance
        vm.chainId(999);
        assertTrue(v1.verify(unrelated, v, r, s)); // other chain
    }

    // ---------------------------------------------------------- F-11
    /// OPEN FINDING F-11: MeritVerificationHook(address(0)) silently makes the deployer (msg.sender) the validator.
    function test_F11_zeroValidatorFallsBackToDeployer() public {
        MeritVerificationHook h = new MeritVerificationHook(address(0));
        assertEq(h.validator(), address(this));
    }

    /// OPEN FINDING F-11: deployed through a factory, the validator becomes the factory contract.
    function test_F11_zeroValidatorViaFactoryIsFactory() public {
        OpHookFactory f = new OpHookFactory();
        MeritVerificationHook h = f.deploy();
        assertEq(h.validator(), address(f));
        vm.prank(alice);
        vm.expectRevert(MeritVerificationHook.NotValidator.selector);
        h.recordVerdict(address(job), 1, true, bytes32(0));
    }

    // ---------------------------------------------------------- F-12
    /// OPEN FINDING F-12: a verified=true verdict can be recorded before submission and is not bound to the deliverable.
    function test_F12_verdictRecordedBeforeSubmitReleasesAnyDeliverable() public {
        address validator = makeAddr("validator");
        MeritVerificationHook h = new MeritVerificationHook(validator);
        uint256 id = _mkJob(alice, bob, carol, block.timestamp + 1 days, address(h));
        vm.prank(validator);
        h.recordVerdict(address(job), id, true, bytes32("early"));
        assertTrue(job.getJob(id).status == MeritJob.JobStatus.Open);
        assertTrue(h.verdictOf(address(job), id).verified);

        _fundSubmit(id, alice, bob, 10e6); // provider submits whatever deliverable it likes
        vm.prank(carol);
        job.complete(id, bytes32("ok"), "");
        assertEq(usdc.balanceOf(bob), 10e6);
    }

    /// OPEN FINDING F-12: the validator can overwrite an earlier verified=true verdict with verified=false.
    function test_F12_validatorCanOverwriteVerdict() public {
        address validator = makeAddr("validator");
        MeritVerificationHook h = new MeritVerificationHook(validator);
        vm.startPrank(validator);
        h.recordVerdict(address(job), 1, true, bytes32("a"));
        assertTrue(h.verdictOf(address(job), 1).verified);
        h.recordVerdict(address(job), 1, false, bytes32("b"));
        vm.stopPrank();
        assertFalse(h.verdictOf(address(job), 1).verified);
        assertEq(h.verdictOf(address(job), 1).proofHash, bytes32("b"));
    }

    // ---------------------------------------------------------- F-13
    /// OPEN FINDING F-13: Escrow.lock is first-come on jobId, so an attacker can squat a victim's chosen jobId.
    function test_F13_attackerSquatsVictimsJobId() public {
        Escrow esc = new Escrow(address(usdc));
        _approve(address(usdc), mallory, address(esc), 1);
        _approve(address(usdc), alice, address(esc), 100e6);
        bytes32 id = bytes32("victim-job");
        vm.prank(mallory);
        esc.lock(id, mallory, mallory, 1);

        vm.prank(alice);
        vm.expectRevert(Escrow.AlreadyExists.selector);
        esc.lock(id, bob, carol, 100e6);
    }

    // ---------------------------------------------------------- F-14
    /// OPEN FINDING F-14: with cooldown == 0 a source requests and withdraws in one block, so a later slash finds nothing.
    function test_F14_zeroCooldownLetsSourceEscapeSlash() public {
        address slasher = makeAddr("slasher");
        Stake st = new Stake(address(usdc), slasher, makeAddr("treasury"), 0);
        _approve(address(usdc), alice, address(st), 100e6);
        vm.startPrank(alice);
        st.stake(100e6);
        st.requestWithdraw();
        st.withdraw(); // same block
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), 100e6);

        vm.prank(slasher);
        vm.expectRevert(Stake.NothingStaked.selector);
        st.slash(alice, 100e6, "late");
    }

    // ---------------------------------------------------------- F-18
    /// OPEN FINDING F-18: Escrow.resolve on a non-disputed (Locked) job reverts with the misleading NotLocked error.
    function test_F18_resolveOnLockedJobRevertsNotLocked() public {
        Escrow esc = new Escrow(address(usdc));
        _approve(address(usdc), alice, address(esc), 10e6);
        vm.prank(alice);
        esc.lock(bytes32("j"), bob, carol, 10e6);
        assertTrue(esc.stateOf(bytes32("j")) == Escrow.State.Locked);
        vm.prank(carol);
        vm.expectRevert(Escrow.NotLocked.selector);
        esc.resolve(bytes32("j"), true);
    }

    // ---------------------------------------------------------- F-19
    /// OPEN FINDING F-19: pro-rata integer division in redeem strands dust in the market after all winners redeem.
    function test_F19_redeemRoundingLeavesDust() public {
        PredictionMarket pm = new PredictionMarket(address(usdc), makeAddr("oracle"));
        bytes32 m = bytes32("m");
        address[3] memory yes = [alice, bob, carol];
        for (uint256 i; i < 3; i++) {
            _approve(address(usdc), yes[i], address(pm), 1);
            vm.prank(yes[i]);
            pm.stake(m, true, 1);
        }
        _approve(address(usdc), dave, address(pm), 7);
        vm.prank(dave);
        pm.stake(m, false, 7); // yesPool 3, noPool 7, total 10
        vm.prank(pm.oracle());
        pm.resolve(m, true);
        for (uint256 i; i < 3; i++) {
            vm.prank(yes[i]);
            pm.redeem(m); // each: 1 * 10 / 3 = 3
            assertEq(usdc.balanceOf(yes[i]), 3);
        }
        assertEq(usdc.balanceOf(address(pm)), 1);
    }

    // ---------------------------------------------------------- F-25
    /// OPEN FINDING F-25: a client-chosen hook that reverts in beforeAction on submit blocks the provider forever.
    function test_F25_clientChosenHookBlocksSubmit() public {
        OpHook h = new OpHook();
        uint256 id = _mkJob(alice, bob, carol, block.timestamp + 1 days, address(h));
        vm.prank(bob);
        job.setBudget(id, 10e6, "");
        _approve(address(usdc), alice, address(job), 10e6);
        vm.prank(alice);
        job.fund(id, "");
        h.setRevert(true);

        vm.prank(bob);
        vm.expectRevert(OpHook.HookBoom.selector);
        job.submit(id, bytes32("d"), "");
        assertTrue(job.getJob(id).status == MeritJob.JobStatus.Funded);
    }
}
