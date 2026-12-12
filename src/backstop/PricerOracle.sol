// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Pricer} from "../Pricer.sol";
import {PricerOracleCommon} from "../common/PricerOracleCommon.sol";

/// @notice The core sleeve's prices (PricerOracleCommon): low = the quote's `low`, high = its `high`, ok = `priced`.
contract PricerOracle is PricerOracleCommon {
    Pricer public immutable pricer;

    constructor(Pricer pricer_, address params_) PricerOracleCommon(params_) {
        pricer = pricer_;
    }

    /// @dev A quote that reverts reads as unpriced (ok = false): the sleeve then refuses to value it.
    function _read(bytes32 ilk) internal view override returns (uint256, uint256, bool) {
        try pricer.quote(ilk) returns (Pricer.Quote memory q) {
            return (q.low, q.high, q.priced && q.low != 0);
        } catch {
            return (0, 0, false);
        }
    }

    /// @dev The leg `Pricer.quote` needs for `priced`: the median. A leg that reverts reads as never updated.
    function pricedAt(address token) external view returns (uint256) {
        bytes32 ilk = ilkOf[token];
        return ilk == bytes32(0) ? 0 : _updatedAt(pricer.params().config(ilk).median);
    }
}
