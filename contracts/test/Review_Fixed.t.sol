// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockUSDC} from "./MockUSDC.sol";
import {MeritJob} from "../src/MeritJob.sol";
import {Insurance} from "../src/Insurance.sol";
import {AttestationVerifier} from "../src/AttestationVerifier.sol";
import {IACPHook} from "../src/interfaces/IACPHook.sol";

/// Configurable hook: can revert / burn gas, and records the calls it receives.
contract FxHook is IACPHook {
    error HookBoom();

    bool public revertBefore;
    bool public revertAfter;
    bool public burnBefore;
    uint256 public beforeCalls;
    uint256 public afterCalls;
    bytes4 public lastBeforeSel;
    bytes4 public lastAfterSel;

    function set(bool rb, bool ra, bool bb) external {
        revertBefore = rb;
        revertAfter = ra;
        burnBefore = bb;
    }

    function beforeAction(uint256, bytes4 sel, bytes calldata) external {
        beforeCalls++;
        lastBeforeSel = sel;
        if (burnBefore) {
            assembly {
                for {} 1 {} {}
            }
        }
        if (revertBefore) revert HookBoom();
    }

    function afterAction(uint256, bytes4 sel, bytes calldata) external {
        afterCalls++;
        lastAfterSel = sel;
        if (revertAfter) revert HookBoom();
    }

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }
}

/// Malicious hook: it can also act as client/provider/evaluator (via exec) and, once armed, tries a list of
/// reentrant calls into the job from every beforeAction/afterAction.
contract FxReenterHook is IACPHook {
    address public target;
    bool public swallow;
    bool public armed;
    bytes[] internal attacks;
    uint256 public attempts;
    uint256 public succeeded;
    uint256 public blocked;
    bytes32 public lastRetHash;

    function arm(address t, bool sw, bytes[] calldata a) external {
        target = t;
        swallow = sw;
        armed = true;
        delete attacks;
        for (uint256 i; i < a.length; i++) attacks.push(a[i]);
    }

    function exec(address t, bytes calldata d) external returns (bytes memory r) {
        bool ok;
        (ok, r) = t.call(d);
        if (!ok) {
            assembly {
                revert(add(r, 32), mload(r))
            }
        }
    }

    function beforeAction(uint256, bytes4, bytes calldata) external {
        _go();
    }

    function afterAction(uint256, bytes4, bytes calldata) external {
        _go();
    }

    function _go() internal {
        if (!armed) return;
        for (uint256 i; i < attacks.length; i++) {
            attempts++;
            (bool ok, bytes memory ret) = target.call(attacks[i]);
            lastRetHash = keccak256(ret);
            if (ok) {
                succeeded++;
            } else {
                blocked++;
                if (!swallow) {
                    assembly {
                        revert(add(ret, 32), mload(ret))
                    }
                }
            }
        }
    }

    function supportsInterface(bytes4) external pure returns (bool) {
        return true;
    }
}

/// Token whose transferFrom records Insurance.poolOf(underwriter) at the moment tokens are pulled.
contract FxSpyToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    Insurance public ins;
    address public uw;
    uint256 public observedPool;
    uint256 public pulls;

    function configure(Insurance i, address u) external {
        ins = i;
        uw = u;
    }

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }

    function transferFrom(address from, address to, uint256 a) external returns (bool) {
        observedPool = ins.poolOf(uw);
        pulls++;
        allowance[from][msg.sender] -= a;
        balanceOf[from] -= a;
        balanceOf[to] += a;
        return true;
    }
}

contract ReviewFixedTest is Test {
    MockUSDC internal usdc;
    MeritJob internal job;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal mallory = makeAddr("mallory");
    uint256 internal constant BUDGET = 100e6;
    uint256 internal constant N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function setUp() public {
        usdc = new MockUSDC();
        job = new MeritJob(address(usdc));
    }

    // ------------------------------------------------------------ helpers
    function _mkJob(address client, address provider, address evaluator, address hook) internal returns (uint256 id) {
        vm.prank(client);
        id = job.createJob(provider, evaluator, block.timestamp + 30 days, "d", hook);
    }

    function _toSubmitted(uint256 id, address client, address provider, uint256 amt) internal {
        vm.prank(provider);
        job.setBudget(id, amt, "");
        usdc.mint(client, amt);
        vm.prank(client);
        usdc.approve(address(job), amt);
        vm.prank(client);
        job.fund(id, "");
        vm.prank(provider);
        job.submit(id, bytes32("deliverable"), "");
    }

    function _status(uint256 id) internal view returns (MeritJob.JobStatus) {
        return job.getJob(id).status;
    }

    function _one(bytes memory a) internal pure returns (bytes[] memory r) {
        r = new bytes[](1);
        r[0] = a;
    }

    function _attacks(uint256 id) internal view returns (bytes[] memory r) {
        r = new bytes[](7);
        r[0] = abi.encodeCall(job.fund, (id, ""));
        r[1] = abi.encodeCall(job.submit, (id, bytes32(uint256(1)), ""));
        r[2] = abi.encodeCall(job.complete, (id, bytes32(uint256(1)), ""));
        r[3] = abi.encodeCall(job.reject, (id, bytes32(uint256(1)), ""));
        r[4] = abi.encodeCall(job.claimRefund, (id));
        r[5] = abi.encodeCall(job.setBudget, (id, 999e6, ""));
        r[6] = abi.encodeCall(job.setProvider, (id, address(0xBAD)));
    }

    // ------------------------------------------------------------ F-01
    function test_F01_bubbledHookRevertBlocksFundAndNothingMoves() public {
        FxReenterHook h = new FxReenterHook();
        uint256 id = _mkJob(alice, address(h), carol, address(h));
        h.exec(address(job), abi.encodeCall(job.setBudget, (id, BUDGET, "")));
        h.arm(address(job), false, _one(abi.encodeCall(job.setBudget, (id, 1_000_000e6, ""))));
        usdc.mint(alice, 1_000_000e6);
        vm.prank(alice);
        usdc.approve(address(job), type(uint256).max);

        vm.expectRevert(bytes("reentrant"));
        vm.prank(alice);
        job.fund(id, "");

        assertEq(usdc.balanceOf(alice), 1_000_000e6);
        assertEq(usdc.balanceOf(address(job)), 0);
        assertEq(job.getJob(id).budget, BUDGET);
        assertTrue(_status(id) == MeritJob.JobStatus.Open);
    }

    function test_F01_swallowedHookRevertCannotInflateBudget() public {
        FxReenterHook h = new FxReenterHook();
        uint256 id = _mkJob(alice, address(h), carol, address(h));
        h.exec(address(job), abi.encodeCall(job.setBudget, (id, BUDGET, "")));
        h.arm(address(job), true, _one(abi.encodeCall(job.setBudget, (id, 1_000_000e6, ""))));
        usdc.mint(alice, 1_000_000e6);
        vm.prank(alice);
        usdc.approve(address(job), type(uint256).max);

        vm.prank(alice);
        job.fund(id, "");

        assertTrue(_status(id) == MeritJob.JobStatus.Funded);
        assertEq(job.getJob(id).budget, BUDGET);
        assertEq(usdc.balanceOf(address(job)), job.getJob(id).budget);
        assertEq(usdc.balanceOf(alice), 1_000_000e6 - BUDGET);
        assertEq(h.attempts(), 2); // beforeAction + afterAction
        assertEq(h.succeeded(), 0);
        assertEq(h.blocked(), 2);
    }

    function test_F01_setProviderReentrancyBlocked() public {
        FxReenterHook h = new FxReenterHook();
        // hook is the CLIENT, so without the guard setProvider (job still Open inside fund's beforeAction) would succeed
        uint256 id = _mkJob(address(h), bob, carol, address(h));
        vm.prank(bob);
        job.setBudget(id, BUDGET, "");
        usdc.mint(address(h), BUDGET);
        h.exec(address(usdc), abi.encodeCall(usdc.approve, (address(job), BUDGET)));
        h.arm(address(job), true, _one(abi.encodeCall(job.setProvider, (id, mallory))));

        h.exec(address(job), abi.encodeCall(job.fund, (id, "")));

        assertEq(job.getJob(id).provider, bob);
        assertEq(h.succeeded(), 0);
        assertEq(h.attempts(), 2);
        assertEq(h.lastRetHash(), keccak256(abi.encodeWithSignature("Error(string)", "reentrant")));
        assertTrue(_status(id) == MeritJob.JobStatus.Funded);

        // bubbling variant: fund reverts and the provider is unchanged
        uint256 id2 = _mkJob(address(h), bob, carol, address(h));
        h.arm(address(job), true, new bytes[](0)); // disarm attacks while bob quotes
        vm.prank(bob);
        job.setBudget(id2, BUDGET, "");
        usdc.mint(address(h), BUDGET);
        h.exec(address(usdc), abi.encodeCall(usdc.approve, (address(job), BUDGET)));
        h.arm(address(job), false, _one(abi.encodeCall(job.setProvider, (id2, mallory))));
        bytes memory callData = abi.encodeCall(job.fund, (id2, ""));
        vm.expectRevert(bytes("reentrant"));
        h.exec(address(job), callData);
        assertEq(job.getJob(id2).provider, bob);
        assertTrue(_status(id2) == MeritJob.JobStatus.Open);
    }

    function test_F01_drainAttemptCannotTakeMoreThanFunded() public {
        // honest job holds 1000 USDC
        uint256 honest = _mkJob(alice, bob, carol, address(0));
        _toSubmitted(honest, alice, bob, 1000e6);
        assertEq(usdc.balanceOf(address(job)), 1000e6);

        // attacker is client/provider/evaluator/hook, funded with only 100
        FxReenterHook h = new FxReenterHook();
        uint256 id = _mkJob(address(h), address(h), address(h), address(h));
        usdc.mint(address(h), BUDGET);
        h.exec(address(usdc), abi.encodeCall(usdc.approve, (address(job), type(uint256).max)));
        bytes[] memory a = new bytes[](3);
        a[0] = abi.encodeCall(job.setBudget, (id, 1000e6, ""));
        a[1] = abi.encodeCall(job.fund, (id, ""));
        a[2] = abi.encodeCall(job.complete, (id, bytes32(0), ""));
        h.arm(address(job), true, a);

        h.exec(address(job), abi.encodeCall(job.setBudget, (id, BUDGET, "")));
        h.exec(address(job), abi.encodeCall(job.fund, (id, "")));
        h.exec(address(job), abi.encodeCall(job.submit, (id, bytes32("x"), "")));
        h.exec(address(job), abi.encodeCall(job.complete, (id, bytes32("ok"), "")));

        assertEq(h.succeeded(), 0);
        assertEq(usdc.balanceOf(address(h)), BUDGET, "attacker got exactly what it funded");
        assertEq(usdc.balanceOf(address(job)), 1000e6, "honest escrow intact");
        assertTrue(_status(honest) == MeritJob.JobStatus.Submitted);
        vm.prank(carol);
        job.complete(honest, bytes32("ok"), "");
        assertEq(usdc.balanceOf(bob), 1000e6);
    }

    // ------------------------------------------------------------ F-20 / F-22
    function _armedAllRolesJob(FxReenterHook h) internal returns (uint256 id) {
        id = _mkJob(address(h), address(h), address(h), address(h));
        usdc.mint(address(h), BUDGET);
        h.exec(address(usdc), abi.encodeCall(usdc.approve, (address(job), BUDGET)));
        h.arm(address(job), true, _attacks(id));
    }

    function test_F20_F22_reentrantHookCannotChangeStateAlongHappyPath() public {
        FxReenterHook h = new FxReenterHook();
        uint256 id = _armedAllRolesJob(h);

        h.exec(address(job), abi.encodeCall(job.setBudget, (id, BUDGET, "")));
        assertTrue(_status(id) == MeritJob.JobStatus.Open);
        assertEq(job.getJob(id).budget, BUDGET);

        h.exec(address(job), abi.encodeCall(job.fund, (id, "")));
        assertTrue(_status(id) == MeritJob.JobStatus.Funded);
        assertEq(job.getJob(id).budget, BUDGET);

        h.exec(address(job), abi.encodeCall(job.submit, (id, bytes32("x"), "")));
        assertTrue(_status(id) == MeritJob.JobStatus.Submitted);

        h.exec(address(job), abi.encodeCall(job.complete, (id, bytes32("ok"), "")));
        assertTrue(_status(id) == MeritJob.JobStatus.Completed);
        assertEq(job.getJob(id).budget, BUDGET);
        assertEq(job.getJob(id).provider, address(h));

        assertEq(h.attempts(), 4 * 2 * 7);
        assertEq(h.succeeded(), 0);
        assertEq(h.blocked(), h.attempts());
        assertEq(usdc.balanceOf(address(h)), BUDGET);
        assertEq(usdc.balanceOf(address(job)), 0);
    }

    function test_F20_F22_reentrantHookCannotChangeStateOnRejectPath() public {
        FxReenterHook h = new FxReenterHook();
        uint256 id = _armedAllRolesJob(h);
        h.exec(address(job), abi.encodeCall(job.setBudget, (id, BUDGET, "")));
        h.exec(address(job), abi.encodeCall(job.fund, (id, "")));
        h.exec(address(job), abi.encodeCall(job.submit, (id, bytes32("x"), "")));
        h.exec(address(job), abi.encodeCall(job.reject, (id, bytes32("no"), "")));

        assertTrue(_status(id) == MeritJob.JobStatus.Rejected);
        assertEq(job.getJob(id).budget, BUDGET);
        assertEq(h.succeeded(), 0);
        assertEq(usdc.balanceOf(address(h)), BUDGET);
        assertEq(usdc.balanceOf(address(job)), 0);
    }

    // ------------------------------------------------------------ F-05
    function _hookedSubmitted() internal returns (uint256 id, FxHook h) {
        h = new FxHook();
        id = _mkJob(alice, bob, carol, address(h));
        _toSubmitted(id, alice, bob, BUDGET);
    }

    function _assertRefunded(uint256 id) internal view {
        assertTrue(_status(id) == MeritJob.JobStatus.Rejected);
        assertEq(usdc.balanceOf(alice), BUDGET);
        assertEq(usdc.balanceOf(address(job)), 0);
    }

    function test_F05_rejectRefundsWhenHookRevertsInBefore() public {
        (uint256 id, FxHook h) = _hookedSubmitted();
        h.set(true, false, false);
        vm.prank(carol);
        job.reject(id, bytes32("no"), "");
        _assertRefunded(id);
    }

    function test_F05_rejectRefundsWhenHookRevertsInAfter() public {
        (uint256 id, FxHook h) = _hookedSubmitted();
        h.set(false, true, false);
        vm.prank(carol);
        job.reject(id, bytes32("no"), "");
        _assertRefunded(id);
    }

    function test_F05_rejectRefundsWhenHookBurnsAllGas() public {
        (uint256 id, FxHook h) = _hookedSubmitted();
        h.set(false, false, true);
        vm.prank(carol);
        job.reject{gas: 1_000_000}(id, bytes32("no"), "");
        _assertRefunded(id);
    }

    function test_F05_rejectRefundsWhenHookIsEOA() public {
        address hookAddr = makeAddr("hookAddr");
        vm.etch(hookAddr, address(new FxHook()).code);
        uint256 id = _mkJob(alice, bob, carol, hookAddr);
        _toSubmitted(id, alice, bob, BUDGET);
        vm.etch(hookAddr, ""); // hook address now has no code
        assertEq(hookAddr.code.length, 0);
        vm.prank(carol);
        job.reject(id, bytes32("no"), "");
        _assertRefunded(id);
    }

    function test_F05_completeStillGatedByRevertingHook() public {
        (uint256 id, FxHook h) = _hookedSubmitted();
        h.set(true, false, false);
        vm.expectRevert(FxHook.HookBoom.selector);
        vm.prank(carol);
        job.complete(id, bytes32("ok"), "");
        assertTrue(_status(id) == MeritJob.JobStatus.Submitted);
        assertEq(usdc.balanceOf(bob), 0);
        assertEq(usdc.balanceOf(address(job)), BUDGET);
    }

    function test_F05_healthyHookStillNotifiedOnReject() public {
        (uint256 id, FxHook h) = _hookedSubmitted();
        uint256 b0 = h.beforeCalls();
        uint256 a0 = h.afterCalls();
        vm.prank(carol);
        job.reject(id, bytes32("no"), "");
        assertEq(h.beforeCalls(), b0 + 1);
        assertEq(h.afterCalls(), a0 + 1);
        assertEq(h.lastBeforeSel(), job.reject.selector);
        assertEq(h.lastAfterSel(), job.reject.selector);
        _assertRefunded(id);
    }

    // ------------------------------------------------------------ F-09
    function _sig(uint256 pk, bytes32 d) internal pure returns (uint8 v, bytes32 r, bytes32 s) {
        (v, r, s) = vm.sign(pk, d);
    }

    function test_F09_malleableTwinRejectedOriginalAccepted() public {
        uint256 pk = 0xA11CE;
        AttestationVerifier ver = new AttestationVerifier(vm.addr(pk));
        bytes32 d = keccak256("attestation");
        (uint8 v, bytes32 r, bytes32 s) = _sig(pk, d);
        uint8 v2 = v == 27 ? 28 : 27;
        bytes32 s2 = bytes32(N - uint256(s));
        assertEq(ecrecover(d, v2, r, s2), vm.addr(pk), "twin is a genuine malleable signature");
        assertTrue(ver.verify(d, v, r, s));
        assertFalse(ver.verify(d, v2, r, s2));
    }

    function test_F09_invalidVValuesRejected() public {
        uint256 pk = 0xA11CE;
        AttestationVerifier ver = new AttestationVerifier(vm.addr(pk));
        bytes32 d = keccak256("attestation");
        (, bytes32 r, bytes32 s) = _sig(pk, d);
        uint8[4] memory bad = [uint8(0), 1, 29, 255];
        for (uint256 i; i < bad.length; i++) {
            assertFalse(ver.verify(d, bad[i], r, s));
        }
    }

    function testFuzz_F09_originalOnlyForAuditorTwinNeverPasses(uint256 key, bytes32 d) public {
        key = bound(key, 1, (1 << 128) - 2);
        AttestationVerifier ver = new AttestationVerifier(vm.addr(key));
        AttestationVerifier other = new AttestationVerifier(vm.addr(key + 1));
        (uint8 v, bytes32 r, bytes32 s) = _sig(key, d);
        assertTrue(ver.verify(d, v, r, s));
        assertFalse(other.verify(d, v, r, s));
        assertFalse(ver.verify(d, v == 27 ? 28 : 27, r, bytes32(N - uint256(s))));
    }

    // ------------------------------------------------------------ F-21
    function test_F21_bindUpdatesPoolBeforePullingPremium() public {
        FxSpyToken spy = new FxSpyToken();
        Insurance ins = new Insurance(address(spy), makeAddr("arbiter"));
        address uw = makeAddr("uw");
        spy.configure(ins, uw);
        spy.mint(uw, 1000e6);
        vm.prank(uw);
        spy.approve(address(ins), type(uint256).max);
        vm.prank(uw);
        ins.deposit(1000e6);
        spy.mint(alice, 50e6);
        vm.prank(alice);
        spy.approve(address(ins), type(uint256).max);
        uint256 pullsBefore = spy.pulls();

        vm.prank(alice);
        ins.bind(bytes32("p1"), uw, 50e6, 400e6);

        assertEq(spy.pulls(), pullsBefore + 1);
        assertEq(spy.observedPool(), 1000e6 - 400e6 + 50e6, "pool already updated when premium is pulled");
        // end state identical to pre-fix semantics
        assertEq(ins.poolOf(uw), 650e6);
        assertEq(ins.reservedOf(uw), 400e6);
        assertEq(spy.balanceOf(address(ins)), 1050e6);
        assertEq(spy.balanceOf(alice), 0);
        (address buyer, address under, uint256 prem, uint256 cov, Insurance.State st) = ins.policies(bytes32("p1"));
        assertEq(buyer, alice);
        assertEq(under, uw);
        assertEq(prem, 50e6);
        assertEq(cov, 400e6);
        assertTrue(st == Insurance.State.Bound);
    }
}
