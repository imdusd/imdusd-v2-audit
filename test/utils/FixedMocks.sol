// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice A token that, when armed, calls back on EVERY movement and records what the callback got.
contract HookedToken is ERC20 {
    address public target;
    bytes public data;
    uint256 public calls;
    uint256 public entered; // callbacks that did not revert
    bytes4 public lastErr;

    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 x) external {
        _mint(to, x);
    }

    function burn(address from, uint256 x) external {
        _burn(from, x);
    }

    /// @dev Share rate of the collateral stand-in: 8 underlying per 1e24 shares... (sIMD's 24 decimals).
    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares * 8 / 1e6;
    }

    function arm(address target_, bytes memory data_) external {
        (target, data, calls, entered, lastErr) = (target_, data_, 0, 0, bytes4(0));
    }

    function _update(address from, address to, uint256 v) internal override {
        super._update(from, to, v);
        if (target == address(0)) return;
        (address t, bytes memory d) = (target, data);
        target = address(0); // not again inside the callback
        ++calls;
        (bool ok, bytes memory ret) = t.call(d);
        if (ok) ++entered;
        else lastErr = bytes4(ret);
        target = t;
    }
}

/// @notice A hub stand-in: the hub's accounting for one spoke, no caps, every call countable; can be told to refuse.
contract StubHub {
    HookedToken public token;
    uint256 public outstanding;
    uint256 public bad;
    uint256 public share = 5_000;
    bool public refuse; // mint, room, reserveShare, payReserve, cover: everything an exit must not need

    constructor(HookedToken t) {
        token = t;
    }

    function setRefuse(bool on) external {
        refuse = on;
    }

    modifier mayRefuse() {
        require(!refuse, "refused");
        _;
    }

    function mint(address to, uint256 x) external mayRefuse returns (bool) {
        outstanding += x;
        token.mint(to, x);
        return true;
    }

    function burn(uint256 x) external returns (bool) {
        outstanding -= x;
        token.burn(msg.sender, x);
        return true;
    }

    function reportLoss(uint256 x) external returns (uint256) {
        outstanding -= x;
        bad += x;
        return x;
    }

    function payReserve(uint256 x) external mayRefuse {
        token.transferFrom(msg.sender, address(this), x);
    }

    function cover(uint256, uint256) external mayRefuse returns (uint256) {
        return 0;
    }

    function room(address) external view mayRefuse returns (uint256) {
        return type(uint128).max;
    }

    function reserveShare(address) external view mayRefuse returns (uint256) {
        return share;
    }
}

/// @notice A COARSE collateral: one raw share = 1.0 underlying (0 decimals). Unlike sIMD (24 decimals, a raw share worth ~1e-5 wei),
/// a raw share here is worth more than a wei of debt, so a dust debt can be below one share's price (P8's one-share rule).
contract CoarseShare is ERC20 {
    constructor() ERC20("COARSE", "COARSE") {}

    function decimals() public pure override returns (uint8) {
        return 0;
    }

    function mint(address to, uint256 x) external {
        _mint(to, x);
    }

    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares * 1e18;
    }
}
