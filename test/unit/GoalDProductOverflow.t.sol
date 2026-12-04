// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit core-pricer-feeds F1 regression, the verifier's port: FAILS before the fix (ProductFeed.latestValue
// panicked while isStale was false), passes after: a product too large to compute reads as no value (0, 0).
import {Test} from "forge-std/Test.sol";
import {ChainlinkFeed} from "src/feeds/ChainlinkFeed.sol";
import {ProductFeed} from "src/feeds/ProductFeed.sol";
import {IFeed} from "src/interfaces/IFeed.sol";

contract Agg {
    uint8 public decimals = 8; int256 public ans; uint256 public at; uint256 public cap;
    bool public rev; bytes public raw;
    function set(int256 a, uint256 t) external { ans = a; at = t; }
    function setDec(uint8 d) external { decimals = d; }
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) { return (1, ans, at, at, 1); }
}

contract ProductOverflowTest is Test {
// finding: ProductFeed multiplication overflows (panic) for in-cap legs; consumers w/o try/catch revert
    function test_F1_productOverflowReadsUnpriced() public {
        Agg btc = new Agg(); Agg ratio = new Agg();
        btc.set(1e26, block.timestamp);           // $1e18 per BTC: at the sanity cap, reads as a price
        ratio.setDec(18); ratio.set(1e32, block.timestamp); // 1e14 BTC per WBTC: under its cap (1e36)
        ChainlinkFeed fb = new ChainlinkFeed(address(btc), 8, 1 days);
        ChainlinkFeed fr = new ChainlinkFeed(address(ratio), 18, 1 days);
        (uint256 vb,) = fb.latestValue(); (uint256 vr,) = fr.latestValue();
        assertGt(vb, 0); assertGt(vr, 0);
        ProductFeed p = new ProductFeed(IFeed(address(fb)), IFeed(address(fr)));
        (uint256 v, uint64 t) = p.latestValue(); // never a Panic
        assertEq(v, 0, "too large reads as no value (unpriced, fail closed)");
        assertEq(t, 0);
    }}
