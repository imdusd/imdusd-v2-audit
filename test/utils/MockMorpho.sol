// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MarketParams, Market, Position, Id} from "../../src/vendor/morpho/IMorpho.sol";
import {IOracle} from "../../src/vendor/morpho/IOracle.sol";
import {IIrm} from "../../src/vendor/morpho/IIrm.sol";

/// @notice Morpho Blue's accounting for unit tests, written from morpho-blue 339a885 `Morpho.sol` (supply, withdraw,
/// borrow, repay, supplyCollateral, withdrawCollateral, liquidate with bad-debt realisation, accrueInterest with the fee,
/// virtual shares 1e6 / assets 1, the same rounding directions). No callbacks, no flash loans, no signatures: what the
/// lender, the seeder and the liquidator touch. The fork test runs the same scenarios against live Morpho on 4663.
contract MockMorpho {
    uint256 constant WAD = 1e18;
    uint256 constant VS = 1e6;
    uint256 constant VA = 1;
    uint256 constant SCALE = 1e36;
    uint256 constant MAX_LIF = 1.15e18;
    uint256 constant CURSOR = 0.3e18;

    address public feeRecipient;
    mapping(address => bool) public isIrmEnabled;
    mapping(uint256 => bool) public isLltvEnabled;
    mapping(Id => Market) internal _market;
    mapping(Id => mapping(address => Position)) internal _position;
    mapping(Id => MarketParams) internal _params;

    constructor(address irm, address feeRecipient_) {
        isIrmEnabled[irm] = true;
        isIrmEnabled[address(0)] = true;
        feeRecipient = feeRecipient_;
        uint256[6] memory l = [uint256(0.385e18), 0.625e18, 0.77e18, 0.86e18, 0.915e18, 0.945e18];
        for (uint256 i; i < 6; ++i) {
            isLltvEnabled[l[i]] = true;
        }
    }

    // ---------------------------------------------------------------- math
    function _toSharesDown(uint256 a, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return a * (ts + VS) / (ta + VA);
    }

    function _toSharesUp(uint256 a, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return (a * (ts + VS) + (ta + VA - 1)) / (ta + VA);
    }

    function _toAssetsDown(uint256 s, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return s * (ta + VA) / (ts + VS);
    }

    function _toAssetsUp(uint256 s, uint256 ta, uint256 ts) internal pure returns (uint256) {
        return (s * (ta + VA) + (ts + VS - 1)) / (ts + VS);
    }

    function _mulDivUp(uint256 x, uint256 y, uint256 d) internal pure returns (uint256) {
        return (x * y + (d - 1)) / d;
    }

    function _id(MarketParams memory p) internal pure returns (Id) {
        return Id.wrap(keccak256(abi.encode(p)));
    }

    // ---------------------------------------------------------------- views
    function market(Id id) external view returns (Market memory) {
        return _market[id];
    }

    function position(Id id, address user) external view returns (Position memory) {
        return _position[id][user];
    }

    function idToMarketParams(Id id) external view returns (MarketParams memory) {
        return _params[id];
    }

    // ---------------------------------------------------------------- owner (any caller here: a test lever)
    function setFee(MarketParams memory p, uint256 fee) external {
        _accrue(p, _id(p));
        _market[_id(p)].fee = uint128(fee);
    }

    // ---------------------------------------------------------------- market
    function createMarket(MarketParams memory p) external {
        Id id = _id(p);
        require(isIrmEnabled[p.irm], "IRM not enabled");
        require(isLltvEnabled[p.lltv], "LLTV not enabled");
        require(_market[id].lastUpdate == 0, "market already created");
        _market[id].lastUpdate = uint128(block.timestamp);
        _params[id] = p;
    }

    function supply(MarketParams memory p, uint256 assets, uint256 shares, address onBehalf, bytes memory)
        external
        returns (uint256, uint256)
    {
        Id id = _id(p);
        Market storage m = _market[id];
        require(m.lastUpdate != 0, "market not created");
        require((assets == 0) != (shares == 0), "inconsistent input");
        _accrue(p, id);
        if (assets > 0) shares = _toSharesDown(assets, m.totalSupplyAssets, m.totalSupplyShares);
        else assets = _toAssetsUp(shares, m.totalSupplyAssets, m.totalSupplyShares);
        _position[id][onBehalf].supplyShares += shares;
        m.totalSupplyShares += uint128(shares);
        m.totalSupplyAssets += uint128(assets);
        IERC20(p.loanToken).transferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function withdraw(MarketParams memory p, uint256 assets, uint256 shares, address onBehalf, address receiver)
        external
        returns (uint256, uint256)
    {
        Id id = _id(p);
        Market storage m = _market[id];
        require(m.lastUpdate != 0, "market not created");
        require((assets == 0) != (shares == 0), "inconsistent input");
        require(msg.sender == onBehalf, "unauthorized");
        _accrue(p, id);
        if (assets > 0) shares = _toSharesUp(assets, m.totalSupplyAssets, m.totalSupplyShares);
        else assets = _toAssetsDown(shares, m.totalSupplyAssets, m.totalSupplyShares);
        _position[id][onBehalf].supplyShares -= shares;
        m.totalSupplyShares -= uint128(shares);
        m.totalSupplyAssets -= uint128(assets);
        require(m.totalBorrowAssets <= m.totalSupplyAssets, "insufficient liquidity");
        IERC20(p.loanToken).transfer(receiver, assets);
        return (assets, shares);
    }

    function borrow(MarketParams memory p, uint256 assets, uint256 shares, address onBehalf, address receiver)
        external
        returns (uint256, uint256)
    {
        Id id = _id(p);
        Market storage m = _market[id];
        require(m.lastUpdate != 0, "market not created");
        require((assets == 0) != (shares == 0), "inconsistent input");
        require(msg.sender == onBehalf, "unauthorized");
        _accrue(p, id);
        if (assets > 0) shares = _toSharesUp(assets, m.totalBorrowAssets, m.totalBorrowShares);
        else assets = _toAssetsDown(shares, m.totalBorrowAssets, m.totalBorrowShares);
        _position[id][onBehalf].borrowShares += uint128(shares);
        m.totalBorrowShares += uint128(shares);
        m.totalBorrowAssets += uint128(assets);
        require(_isHealthy(p, id, onBehalf), "insufficient collateral");
        require(m.totalBorrowAssets <= m.totalSupplyAssets, "insufficient liquidity");
        IERC20(p.loanToken).transfer(receiver, assets);
        return (assets, shares);
    }

    function repay(MarketParams memory p, uint256 assets, uint256 shares, address onBehalf, bytes memory)
        external
        returns (uint256, uint256)
    {
        Id id = _id(p);
        Market storage m = _market[id];
        require(m.lastUpdate != 0, "market not created");
        require((assets == 0) != (shares == 0), "inconsistent input");
        _accrue(p, id);
        if (assets > 0) shares = _toSharesDown(assets, m.totalBorrowAssets, m.totalBorrowShares);
        else assets = _toAssetsUp(shares, m.totalBorrowAssets, m.totalBorrowShares);
        _position[id][onBehalf].borrowShares -= uint128(shares);
        m.totalBorrowShares -= uint128(shares);
        m.totalBorrowAssets = m.totalBorrowAssets > assets ? uint128(m.totalBorrowAssets - assets) : 0;
        IERC20(p.loanToken).transferFrom(msg.sender, address(this), assets);
        return (assets, shares);
    }

    function supplyCollateral(MarketParams memory p, uint256 assets, address onBehalf, bytes memory) external {
        Id id = _id(p);
        require(_market[id].lastUpdate != 0, "market not created");
        _position[id][onBehalf].collateral += uint128(assets);
        IERC20(p.collateralToken).transferFrom(msg.sender, address(this), assets);
    }

    function withdrawCollateral(MarketParams memory p, uint256 assets, address onBehalf, address receiver) external {
        Id id = _id(p);
        require(_market[id].lastUpdate != 0, "market not created");
        require(msg.sender == onBehalf, "unauthorized");
        _accrue(p, id);
        _position[id][onBehalf].collateral -= uint128(assets);
        require(_isHealthy(p, id, onBehalf), "insufficient collateral");
        IERC20(p.collateralToken).transfer(receiver, assets);
    }

    function liquidate(MarketParams memory p, address borrower, uint256 seizedAssets, uint256 repaidShares, bytes memory)
        external
        returns (uint256, uint256)
    {
        Id id = _id(p);
        Market storage m = _market[id];
        require(m.lastUpdate != 0, "market not created");
        require((seizedAssets == 0) != (repaidShares == 0), "inconsistent input");
        _accrue(p, id);
        uint256 price = IOracle(p.oracle).price();
        require(!_isHealthyAt(p, id, borrower, price), "position is healthy");
        uint256 lif = WAD * WAD / (WAD - CURSOR * (WAD - p.lltv) / WAD);
        if (lif > MAX_LIF) lif = MAX_LIF;
        if (seizedAssets > 0) {
            uint256 quoted = _mulDivUp(seizedAssets, price, SCALE);
            repaidShares = _toSharesUp(_mulDivUp(quoted, WAD, lif), m.totalBorrowAssets, m.totalBorrowShares);
        } else {
            seizedAssets = _toAssetsDown(repaidShares, m.totalBorrowAssets, m.totalBorrowShares) * lif / WAD * SCALE / price;
        }
        uint256 repaidAssets = _toAssetsUp(repaidShares, m.totalBorrowAssets, m.totalBorrowShares);
        Position storage pos = _position[id][borrower];
        pos.borrowShares -= uint128(repaidShares);
        m.totalBorrowShares -= uint128(repaidShares);
        m.totalBorrowAssets = m.totalBorrowAssets > repaidAssets ? uint128(m.totalBorrowAssets - repaidAssets) : 0;
        pos.collateral -= uint128(seizedAssets);
        if (pos.collateral == 0) {
            uint256 badShares = pos.borrowShares;
            uint256 bad = _toAssetsUp(badShares, m.totalBorrowAssets, m.totalBorrowShares);
            if (bad > m.totalBorrowAssets) bad = m.totalBorrowAssets;
            m.totalBorrowAssets -= uint128(bad);
            m.totalSupplyAssets -= uint128(bad);
            m.totalBorrowShares -= uint128(badShares);
            pos.borrowShares = 0;
        }
        IERC20(p.collateralToken).transfer(msg.sender, seizedAssets);
        IERC20(p.loanToken).transferFrom(msg.sender, address(this), repaidAssets);
        return (seizedAssets, repaidAssets);
    }

    function accrueInterest(MarketParams memory p) external {
        Id id = _id(p);
        require(_market[id].lastUpdate != 0, "market not created");
        _accrue(p, id);
    }

    // ---------------------------------------------------------------- internals
    function _accrue(MarketParams memory p, Id id) internal {
        Market storage m = _market[id];
        uint256 elapsed = block.timestamp - m.lastUpdate;
        if (elapsed == 0) return;
        if (p.irm != address(0)) {
            uint256 rate = IIrm(p.irm).borrowRate(p, m);
            uint256 first = rate * elapsed;
            uint256 second = first * first / (2 * WAD);
            uint256 third = second * first / (3 * WAD);
            uint256 interest = uint256(m.totalBorrowAssets) * (first + second + third) / WAD;
            m.totalBorrowAssets += uint128(interest);
            m.totalSupplyAssets += uint128(interest);
            if (m.fee != 0) {
                uint256 feeAmount = interest * m.fee / WAD;
                uint256 feeShares = _toSharesDown(feeAmount, m.totalSupplyAssets - feeAmount, m.totalSupplyShares);
                _position[id][feeRecipient].supplyShares += feeShares;
                m.totalSupplyShares += uint128(feeShares);
            }
        }
        m.lastUpdate = uint128(block.timestamp);
    }

    function _isHealthy(MarketParams memory p, Id id, address b) internal view returns (bool) {
        if (_position[id][b].borrowShares == 0) return true;
        return _isHealthyAt(p, id, b, IOracle(p.oracle).price());
    }

    function _isHealthyAt(MarketParams memory p, Id id, address b, uint256 price) internal view returns (bool) {
        Market storage m = _market[id];
        Position storage pos = _position[id][b];
        uint256 borrowed = _toAssetsUp(pos.borrowShares, m.totalBorrowAssets, m.totalBorrowShares);
        uint256 maxBorrow = uint256(pos.collateral) * price / SCALE * p.lltv / WAD;
        return maxBorrow >= borrowed;
    }
}

/// @notice A rate model with a settable per-second rate (WAD).
contract MockIrm {
    uint256 public rate;

    function set(uint256 r) external {
        rate = r;
    }

    function borrowRate(MarketParams memory, Market memory) external view returns (uint256) {
        return rate;
    }

    function borrowRateView(MarketParams memory, Market memory) external view returns (uint256) {
        return rate;
    }
}

/// @notice A stock-oracle stand-in: `price()` = the set price, or reverts when unpriced; the `StockOracle` reads the
/// lender checks at approval.
contract MockStockOracle {
    uint256 public constant VERSION = 2; // design S (StockOracle.VERSION)
    address public token;
    address public loanToken;
    address public morpho;
    uint256 public px;
    bool public unpriced;
    // what MorphoLender's APPROVE binds (an internal review): set by `bind`
    address public governor;
    address public calendar;
    address public pulse; // goal audit 2 SO-2: APPROVE binds it too
    uint256 public JUMP = 500;

    constructor(address token_, address loanToken_, address morpho_, uint256 px_) {
        (token, loanToken, morpho, px) = (token_, loanToken_, morpho_, px_);
    }

    function set(uint256 p) external {
        px = p;
    }

    function bind(address governor_, address calendar_, address pulse_) external {
        (governor, calendar, pulse) = (governor_, calendar_, pulse_);
    }

    function setJump(uint256 j) external {
        JUMP = j;
    }

    function setUnpriced(bool u) external {
        unpriced = u;
    }

    function price() external view returns (uint256) {
        require(!unpriced, "unpriced");
        return px;
    }
}
