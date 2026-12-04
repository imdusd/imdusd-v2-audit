// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;
// Goal audit CBS-2 regression: the verifier's port of the item's proof on the REAL src/backstop/Backstop.sol, with
// the item's Orc/Tok/Liq stand-ins. FAILS before the fix (the bucket converted without the re-priced holding), passes after:
// the dust rule's lastHigh is refreshed on every conversion step (here A's deposit), so once the feed dies the 27 imdUSD
// held is no longer dust and A's bucket waits (fail closed) instead of buying into it.
import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Backstop} from "src/backstop/Backstop.sol";
import {IBackstopOracle, ILedgerCover} from "src/backstop/IBackstop.sol";

contract Tok is ERC20 {
    constructor(string memory n) ERC20(n, n) {}
    function mint(address to, uint256 a) external { _mint(to, a); }
    function burn(address from, uint256 a) external { _burn(from, a); }
}
contract Orc is IBackstopOracle {
    struct P { uint256 low; uint256 high; bool ok; uint256 at; }
    mapping(address => P) public p;
    function set(address t, uint256 l, uint256 h, bool ok, uint256 at) external { p[t] = P(l, h, ok, at); }
    function priceOf(address t) external view returns (uint256, uint256, bool) { P memory x = p[t]; return (x.low, x.high, x.ok); }
    function pricedAt(address t) external view returns (uint256) { return p[t].at; }
}
/// Liquidator stand-in: open, the Ledger's burn + join.exit, close — in ONE call like Liquidator.standingBid (isolate=true).
contract Liq {
    function bid(Backstop s, Tok usd, Tok c, bytes32 ilk, uint256 spent, uint256 recv) external returns (uint256) {
        s.openBid(ilk);
        if (s.bidRoom(ilk) < spent) { s.closeBid(ilk, 0); return 0; }
        usd.burn(address(s), spent);
        c.mint(address(s), recv);
        s.closeBid(ilk, spent);
        return spent;
    }
}

contract Base is Test {
    Tok usd; Tok weth; Orc orc; Backstop s; Liq liq;
    bytes32 constant ILK = "ETH";
    function _setUp() internal {
        vm.warp(1_800_000_000);
        usd = new Tok("imdUSD"); weth = new Tok("WETH"); orc = new Orc(); liq = new Liq();
        s = new Backstop(IERC20(address(usd)), ILedgerCover(address(0x1ed)), IBackstopOracle(address(orc)), "b", "b");
        s.wire(address(liq), address(this));
        s.addIlk(ILK, address(weth));
        s.seal();
        orc.set(address(weth), 2000e18, 2010e18, true, block.timestamp);
    }
    function _dep(address who, uint256 a) internal {
        usd.mint(who, a);
        vm.startPrank(who); usd.approve(address(s), a); s.deposit(a, who); vm.stopPrank();
    }
}
contract SleeveTest is Base { function setUp() public { _setUp(); }
    /// Dust rule with a stale lastHigh (Backstop.sol:301): a holding bought as "dust" that the market has since
    /// re-priced is valued 0 when its feed dies; the converting bucket takes part of it from the holders.
    function test_dustRuleStaleLastHigh() public {
        _dep(address(0x11), 1000e18); vm.warp(1_800_000_000 + 2 days); s.realize(address(0x11));
        orc.set(address(weth), 1e18, 1e18, true, 1_800_000_000 + 2 days);
        liq.bid(s, usd, weth, ILK, 9e18, 9e18); // 9 tokens at 1: 9 < DUST_VALUE, lastHigh = 1
        // the market re-prices the token 3x (27 imdUSD held); no bucket matures, so nothing refreshes lastHigh
        orc.set(address(weth), 3e18, 3e18, true, 1_800_000_000 + 2 days + 1);
        _dep(address(0xA), 1000e18);
        orc.set(address(weth), 0, 0, false, 1_800_000_000 + 2 days + 1); // then its feed stalls
        vm.warp(1_800_000_000 + 4 days);
        s.realize(address(0xA));
        assertEq(s.lastHigh(address(weth)), 3e18, "the deposit's conversion step refreshed the dust reference");
        // property P1: a conversion never moves value to the converter: the held tokens are no dust at their last good price,
        // so A's bucket waits while they are unpriced and A holds no share of them
        assertEq(s.balanceOf(address(0xA)), 0, "A's bucket converted without the re-priced holding");
        (, bool ok) = s.nav();
        assertFalse(ok, "nav fails closed: 27 imdUSD of held collateral is unpriced");
        // the feed returns: the bucket converts at a nav that counts the holding
        orc.set(address(weth), 3e18, 3e18, true, 1_800_000_000 + 4 days + 1);
        s.realize(address(0xA));
        uint256 sh = s.balanceOf(address(0xA));
        assertGt(sh, 0);
        vm.prank(address(0xA)); s.requestWithdraw(sh);
        vm.warp(1_800_000_000 + 11 days);
        vm.prank(address(0xA)); s.withdraw(address(0xA));
        uint256 aw = weth.balanceOf(address(0xA));
        assertLe(usd.balanceOf(address(0xA)) + aw * 3, 1000e18 + 1, "converter took value from the holders");
    }
}
