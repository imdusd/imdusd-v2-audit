// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit house-proven-pool-feeds F1 and F3 regressions, the item's proofs ported by the verifier. FAIL before the fix
// (F1: one future-dated window locked a remote leaf out for days; F3: a core composite read attester-free), pass after:
// SwarmFeed stores lastToBlock capped at the clock; the core composites answer converged(). (F2 is restated.)
// Verifier port of house-proven-pool-feeds F1/F2/F3 (the item ran a pragma-relaxed copy under solc 0.8.26 with
// src/house/Parameters.sol REPLACED by a 4-getter stub). Here: the REAL src at ff1c192 compiled with the repo build;
// the Pricer reads a ParamStub (config/storedRisk/cap/maxLull, the same ABI the Pricer calls) cast to Parameters.
import {Test} from "forge-std/Test.sol";
import {IFeed} from "src/house/interfaces/IFeed.sol";
import {SwarmFeed} from "src/house/feeds/SwarmFeed.sol";
import {SwarmPricePolicy} from "src/house/feeds/SwarmFeeds.sol";
import {ProductFeed} from "src/house/feeds/ProductFeed.sol";
import {ProductFeed as CoreProductFeed} from "src/feeds/ProductFeed.sol";
import {IFeed as IFeedCore} from "src/interfaces/IFeed.sol";
import {Pricer} from "src/house/Pricer.sol";
import {Parameters} from "src/house/Parameters.sol";
import {ParametersBase} from "src/house/ParametersBase.sol";

contract ParamStub {
    mapping(bytes32 => ParametersBase.Config) internal _c;
    mapping(bytes32 => ParametersBase.Risk) internal _r;
    uint64 public maxLull;
    mapping(bytes32 => uint256) public cap;
    function set(bytes32 ilk, ParametersBase.Config memory c, ParametersBase.Risk memory r) external { _c[ilk] = c; _r[ilk] = r; }
    function config(bytes32 ilk) external view returns (ParametersBase.Config memory) { return _c[ilk]; }
    function storedRisk(bytes32 ilk) external view returns (ParametersBase.Risk memory) { return _r[ilk]; }
}
/// The production sIMD median leaf's policy (question, spans, 67/100, no stale widening), signed by a test attester.
contract TLeaf is SwarmPricePolicy {
    constructor(address att, uint256 dataChain, uint256 maxAge_, uint256 cap_) SwarmFeed(att, address(0), dataChain, 3, maxAge_, cap_) {}
}
/// Chainlink-like: no traits (attester-free).
contract PlainFeed is IFeed {
    uint256 public v; constructor(uint256 v_) { v = v_; }
    function set(uint256 v_) external { v = v_; }
    function latestValue() external view returns (uint256, uint64) { return (v, uint64(block.timestamp)); }
    function isStale() external view returns (bool) { return v == 0; }
    function maxAge() external pure returns (uint256) { return 1 days; }
}
/// Stands for ProvenPoolPrice after ONE pushed proof (value = the pushed end-of-block price); same traits (proven() = true).
contract ProvenStub is PlainFeed {
    constructor(uint256 v_) PlainFeed(v_) {}
    function proven() external pure returns (bool) { return true; }
}

contract ProvenFeedsTest is Test {
    uint256 constant PK = 0xA11CE;
    uint256 constant M0 = 4e15; // IMD/ETH wei per 1e18 IMD (the market, held by the median)
    bytes32 constant ILK = "SIMD";
    uint256 nonce;

    function _att(TLeaf f, uint256 value, uint64 fromB, uint64 toB, uint64 issuedAt)
        internal returns (SwarmFeed.OracleAttestation memory a, bytes memory sig)
    {
        a.requestId = bytes32(++nonce); a.chainId = f.attestationChainId(); a.questionHash = f.expectedQuestionHash(fromB, toB);
        a.answerType = 3; a.answer = abi.encode(value); a.fromBlock = fromB; a.toBlock = toB;
        a.panelSize = 100; a.quorum = 67; a.agreed = 100; a.issuedAt = issuedAt; a.expiresAt = issuedAt + 1 days;
        bytes32 h = keccak256(bytes.concat(
            abi.encode(f.ATTESTATION_TYPEHASH(), a.requestId, a.chainId, a.questionHash, a.answerType, keccak256(a.answer), a.figure, a.fromBlock),
            abi.encode(a.toBlock, a.blockHash, a.panelJobId, a.panelSize, a.quorum, a.agreed, a.issuedAt, a.expiresAt)));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(PK, keccak256(abi.encodePacked("\x19\x01", f.DOMAIN_SEPARATOR(), h)));
        sig = abi.encodePacked(r, s, v);
    }
    function _submit(TLeaf f, uint256 value, uint64 fromB, uint64 toB, uint64 issuedAt) internal {
        (SwarmFeed.OracleAttestation memory a, bytes memory sig) = _att(f, value, fromB, toB, issuedAt);
        f.submitAttestation(a, sig);
    }
    function _risk() internal pure returns (ParametersBase.Risk memory r) {
        r.mat = 1.7e18; r.chop = 0.2e18; r.skew = 0.05e18; // DeployConfig _r: skew 0.05e18
    }

    /// P3 / C4: remote time clock (a feed whose data chain is not this chain and has no block clock: Base attesting
    /// Ethereum). ONE validly signed window dated at the origin bound `most` (accepted: toBlock <= most) caps the CLOCK at
    /// projection + PARENT_SLACK, but lastToBlock takes the uncapped toBlock: honest windows are refused (WindowNotAdvancing)
    /// until the honest head passes it. Fuzzed over the feed's age; property: no lock-out past the leaf's maxAge.
    function testFuzz_P3_remoteFutureWindowLocksOut(uint256 ageDays) public {
        ageDays = bound(ageDays, 1, 365);
        vm.chainId(8453);
        uint64 t0 = 1_790_000_000; vm.warp(t0);
        TLeaf leaf = new TLeaf(vm.addr(PK), 1, 1 hours, 2000);
        uint64 b0 = 21_000_000;
        _submit(leaf, M0, b0 - 400, b0, t0); // first value: deployer-only rule (this contract deployed the leaf)
        uint64 t1 = t0 + uint64(ageDays) * 1 days; vm.warp(t1);
        // honest window just before (keeps the clock honest; 1% of slots missed)
        uint64 h1 = b0 + uint64((t1 - t0) * 99 / 100 / 12);
        _submit(leaf, M0, h1 - 400, h1, t1);
        uint64 most = uint64(uint256(b0) + (t1 - t0) / 12 + leaf.PARENT_SLACK());
        _submit(leaf, M0, most - 400, most, t1); // signed, future-dated, within the bound: accepted
        assertLe(leaf.clockBlock(), leaf.projectedHead(t1) + 300, "clock capped (wave-3 fix holds)");
        assertLe(leaf.lastToBlock(), leaf.clockBlock(), "lastToBlock is capped at the clock (goal audit proven-pool F1)");
        uint256 dt;
        for (dt = 1 minutes; dt < 30 days; dt += 1 minutes) {
            uint64 h = b0 + uint64((t1 + dt - t0) * 99 / 100 / 12);
            vm.warp(t1 + dt);
            (SwarmFeed.OracleAttestation memory a, bytes memory sig) = _att(leaf, M0, h - 400, h, uint64(t1 + dt));
            try leaf.submitAttestation(a, sig) { break; } catch {}
        }
        emit log_named_uint("feed age (days)", ageDays);
        emit log_named_uint("honest windows refused for (s)", dt);
        // at most PARENT_SLACK blocks of honest progress (1% of slots missed here) plus the 1-minute grid, at ANY feed age
        assertLe(dt, leaf.PARENT_SLACK() * 12 * 100 / 99 + 1 minutes, "remote leaf locked out by one future-dated window");
    }
    function test_P3_age365() public { testFuzz_P3_remoteFutureWindowLocksOut(365); }

    /// P1 / C1: a composite that is not a FeedTraits implementer (the core src/feeds/ProductFeed) over a swarm leaf reads
    /// attester-free, so the house ProductFeed reports PROVEN (and converged) with an attester (clamped) in its other input.
    function test_P1_coreCompositeHidesAttester() public {
        vm.chainId(1); vm.roll(30_000_000); vm.warp(1_790_000_000);
        TLeaf leaf = new TLeaf(vm.addr(PK), 1, 2 hours, 2000);
        _submit(leaf, 1e18, uint64(block.number - 400), uint64(block.number - 1), uint64(block.timestamp));
        vm.roll(30_000_100); vm.warp(1_790_000_000 + 20 minutes);
        _submit(leaf, 0.5e18, uint64(30_000_100 - 400), uint64(30_000_099), uint64(1_790_000_000 + 20 minutes)); // clamped
        assertFalse(leaf.converged());
        CoreProductFeed hidden = new CoreProductFeed(IFeedCore(address(leaf)), IFeedCore(address(new PlainFeed(1e18))));
        ProductFeed composite = new ProductFeed(new ProvenStub(1e18), IFeed(address(hidden)));
        assertFalse(composite.proven(), "P1: proven with an attester (clamped swarm leaf) in the other input");
    }

}
