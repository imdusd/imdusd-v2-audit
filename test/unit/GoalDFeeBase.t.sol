// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit BFB-2 regression: the item's model; test_C4_zeroRecordRecursAfterLaunch FAILS before the fix (a later
// zero supply read as no record), passes after: lows are stored as supply + 1, only the launch's first write is no record.

import {Test} from "forge-std/Test.sol";
import {ImdUSD} from "src/ImdUSD.sol";
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";

contract HasCode2 { function governor() external pure returns (address) { return address(1); } }

/// Stands in for every minter route (hub spoke, Ledger, bridge): any mint / burn mix inside ONE transaction.
contract Minter is IERC3156FlashBorrower {
    ImdUSD usd;
    constructor(ImdUSD u) { usd = u; }
    function setToken(ImdUSD u) external { usd = u; }
    function mint(uint256 a) external { usd.mint(address(this), a); }
    function burn(uint256 a) external { usd.burn(address(this), a); }
    function burnMint(uint256 a, uint256 m) external { usd.burn(address(this), a); usd.mint(address(this), m); }
    function mintBurn(uint256 m, uint256 a) external { usd.mint(address(this), m); usd.burn(address(this), a); }
    function flashBurn(uint256 f, uint256 a) external {
        usd.approve(address(usd), type(uint256).max);
        usd.flashLoan(this, address(usd), f, abi.encode(a));
    }
    function onFlashLoan(address, address, uint256, uint256, bytes calldata d) external returns (bytes32) {
        uint256 a = abi.decode(d, (uint256));
        usd.burn(address(this), a); // burn + re-mint inside the loan: a refinance in one tx
        usd.mint(address(this), a);
        return keccak256("ERC3156FlashBorrower.onFlashLoan");
    }
}

contract FeeBaseModelTest is Test {
    uint256 constant W = 1 hours;
    ImdUSD usd;
    Minter m;
    // model: per minting/burning tx (bucket, supply at tx start, supply after)
    uint256[] txB; uint256[] txPre; uint256[] txPost;

    function setUp() public {
        vm.warp(1_800_000_000);
        usd = new ImdUSD(address(this), 1e30, address(0));
        m = new Minter(usd);
        usd.wire(address(new HasCode2()), address(m), address(new HasCode2()));
    }

    function _startOf(uint256 k) internal view returns (uint256 s) {
        for (uint256 i; i < txB.length; ++i) if (txB[i] < k) s = txPost[i];
    }

    /// The property's figure: min(circulating, supply at the start of the previous and the current bucket, the supply
    /// standing at the start of every minting/burning tx in those two buckets).
    function _expected() internal view returns (uint256 e) {
        uint256 b = block.timestamp / W;
        e = usd.totalSupply();
        uint256 s0 = _startOf(b - 1);
        uint256 s1 = _startOf(b);
        if (s0 < e) e = s0;
        if (s1 < e) e = s1;
        for (uint256 i; i < txB.length; ++i) if (txB[i] + 1 >= b && txPre[i] < e) e = txPre[i];
    }

    function _note(uint256 pre) internal {
        txB.push(block.timestamp / W); txPre.push(pre); txPost.push(usd.totalSupply());
    }

    /// C6 / P1 / P2 / C1: over any order of mints, burns, same-tx round trips and flash loans, several per block and over
    /// consecutive blocks and bucket edges, feeBase equals the model after every tx (a model figure of 0 aside: C4).
    function testFuzz_feeBaseMatchesModel(uint256[16] calldata ops) public {
        m.mint(1_000_000e18); _note(0);
        vm.warp(vm.getBlockTimestamp() + 3 * W);
        bool sawZero;
        for (uint256 i; i < 16; ++i) {
            uint256 o = ops[i];
            uint256 kind = o % 6;
            uint256 bal = usd.balanceOf(address(m));
            uint256 amt = bound(o >> 8, 0, bal + 100e18);
            uint256 dt = (o >> 200) % 5; // 0: same block; else up to ~1.5 h, edges hit with W multiples
            if (dt == 1) vm.warp(vm.getBlockTimestamp() + 12);
            else if (dt == 2) vm.warp((block.timestamp / W + 1) * W); // exactly at a bucket edge
            else if (dt == 3) vm.warp((block.timestamp / W + 1) * W - 1); // last second of the bucket
            else if (dt == 4) vm.warp(vm.getBlockTimestamp() + ((o >> 180) % (3 * W)));
            vm.roll(block.number + (dt == 0 ? 0 : 1));
            uint256 pre = usd.totalSupply();
            if (kind == 0) { if (amt == 0) continue; m.mint(amt); }
            else if (kind == 1) { amt = amt > bal ? bal : amt; if (amt == 0) continue; m.burn(amt); }
            else if (kind == 2) { amt = amt > bal ? bal : amt; if (amt == 0) continue; m.burnMint(amt, amt); }
            else if (kind == 3) { if (amt == 0) continue; m.mintBurn(amt, amt); }
            else if (kind == 4) { amt = amt > bal ? bal : amt; if (amt == 0) continue; m.flashBurn(1e18, amt); }
            else { /* time only */ }
            if (kind != 5) _note(pre);
            uint256 e = _expected();
            if (e == 0) { sawZero = true; continue; }
            assertEq(usd.feeBase(), e, "feeBase != min of standing supplies (prev+cur bucket)");
            assertLe(usd.feeBase(), usd.circulating());
        }
    }

    /// C4 beyond launch: whenever the supply standing at a tx start is 0 again (every holder on a spoke chain bridged
    /// out), the record reads as none and a fresh mint counts at once (P1), not only in a chain's first 1-2 h.
    function test_C4_zeroRecordRecursAfterLaunch() public {
        m.mint(100e18);
        vm.warp(vm.getBlockTimestamp() + 5 * W); // launch window long over
        vm.roll(block.number + 1);
        assertEq(usd.feeBase(), 100e18);
        m.burn(100e18); // tx1: every unit leaves (bridge send)
        vm.roll(block.number + 1);
        m.mint(1_000_000e18); // tx2, same bucket: fresh supply after a fall to 0
        vm.roll(block.number + 1);
        // P1: supply minted in the current bucket never counts before it stood across a bucket edge
        assertEq(usd.feeBase(), 0, "P1: 1,000,000 minted this bucket counts at once");
    }
}
