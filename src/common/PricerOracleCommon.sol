// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IFeed} from "../interfaces/IFeed.sol";
import {IBackstopOracle} from "../backstop/IBackstop.sol";

/// @notice A Backstop sleeve's prices: imdUSD per 1e18 raw units of a collateral token, read from the Pricer quote
/// of the type that pays out that token. One type per token, set by the deployer for every genesis token a sleeve covers, then
/// sealed. After the seal only Parameters may map a NEW token (its timelocked ADD_SLEEVE_ILK, for a type listed after launch).
/// Nothing can ever repoint a token. SHARED by the core's PricerOracle and the house's, which read their own Pricer (`_read`)
/// and name the legs a price needs (`pricedAt`).
abstract contract PricerOracleCommon is IBackstopOracle {
    address public immutable deployer;
    /// @notice Parameters: the only mapper after the seal (new tokens only).
    address public immutable params;
    bool public sealed_;
    mapping(address token => bytes32) public ilkOf;

    error Unauthorized();
    error Sealed();
    error Exists();

    constructor(address params_) {
        params = params_;
        deployer = msg.sender;
    }

    function setIlk(address token, bytes32 ilk) external {
        if (sealed_ ? msg.sender != params : msg.sender != deployer) revert Unauthorized();
        if (ilkOf[token] != bytes32(0) || ilk == bytes32(0)) revert Exists();
        ilkOf[token] = ilk;
    }

    function seal() external {
        if (msg.sender != deployer) revert Unauthorized();
        sealed_ = true;
    }

    /// @notice The type's `low` and `high`, and whether they may be used (`_read`).
    /// @dev A token with no type reads as unpriced (ok = false): the sleeve then refuses to value it.
    function priceOf(address token) external view returns (uint256 low, uint256 high, bool ok) {
        bytes32 ilk = ilkOf[token];
        if (ilk == bytes32(0)) return (0, 0, false);
        return _read(ilk);
    }

    /// @dev The type's quote: ok only if it may value held collateral; all zero if the quote reverts.
    function _read(bytes32 ilk) internal view virtual returns (uint256 low, uint256 high, bool ok);

    /// @dev When `f` last updated; 0 if it reverts (a leg that reverts reads as never updated).
    function _updatedAt(IFeed f) internal view returns (uint256) {
        try f.latestValue() returns (uint256, uint64 t) {
            return t;
        } catch {
            return 0;
        }
    }
}
