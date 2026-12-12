// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Ledger, IPulse} from "./Ledger.sol";
import {Pricer} from "./Pricer.sol";
import {Parameters} from "./Parameters.sol";
import {LiquidatorCommon} from "./common/LiquidatorCommon.sol";

interface ITreasuryCover {
    function coverBadDebt(bytes32 ilk) external;
}

/// @notice The core's Liquidator (LiquidatorCommon): no grace, the one Backstop sleeve, and the Treasury covers a loss at once.
contract Liquidator is LiquidatorCommon {
    Ledger public immutable ledger;
    Pricer public immutable pricer;
    Parameters public immutable params;

    /// @notice Per position: when its latest mark was set, and the type's paused clock then.
    struct Grace {
        uint64 markedAt;
        uint64 pausedAtMark;
    }

    mapping(uint256 id => Grace) public graces;

    constructor(Ledger ledger_, Pricer pricer_) LiquidatorCommon(address(ledger_)) {
        ledger = ledger_;
        pricer = pricer_;
        params = ledger_.params();
    }

    function _liqQuote(bytes32 ilk, uint256 version) internal view override returns (LiqPx memory) {
        Pricer.Quote memory q = pricer.liqQuote(ilk, version);
        return LiqPx(q.low, 0, q.priced, q.agree);
    }

    function _pricedNow(bytes32 ilk) internal view override returns (bool priced) {
        try pricer.quote(ilk) returns (Pricer.Quote memory q) {
            priced = q.priced;
        } catch {}
    }

    function _close(uint256 id, uint256 price, address payer, address marker)
        internal
        override
        returns (uint256, uint256, uint256, uint256)
    {
        return ledger.liquidatePosition(id, price, payer, marker);
    }

    function _coverLoss(bytes32 ilk) internal override {
        try ITreasuryCover(ledger.treasury()).coverBadDebt(ilk) {} catch {}
    }

    function _sleeve(bytes32) internal view override returns (address) {
        return params.blueBackstop();
    }

    function _marked(bytes32 ilk, uint256 id, LiqPx memory) internal override {
        graces[id] = Grace({markedAt: uint64(block.timestamp), pausedAtMark: clocks[ilk].paused});
    }

    function _pausedAtMark(uint256 id) internal view override returns (uint256) {
        return graces[id].pausedAtMark;
    }
}
