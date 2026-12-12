// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

/// @notice Where a leg of the stable module may put the part of its reserve that is not idle. One adapter
/// serves one vault of one stable and takes orders from one module only. It holds the vault's shares itself.
interface IYieldAdapter {
    /// @notice The stable this adapter takes and returns.
    function asset() external view returns (address);
    /// @notice The only caller of `deposit` and `withdraw`.
    function module() external view returns (address);
    /// @notice What the shares held can be redeemed for now, in the stable's units, rounded down.
    function assets() external view returns (uint256);
    /// @notice The part of `assets()` the vault would release in this block.
    function liquid() external view returns (uint256);
    /// @notice Put `amount` of the stable, already sent to this adapter, into the vault.
    function deposit(uint256 amount) external;
    /// @notice Take exactly `amount` of the stable out of the vault to `to`. Reverts if the vault does not release it. The
    /// module calls it plainly: a revert here (or a short delivery) reverts the module's call, which records nothing.
    function withdraw(uint256 amount, address to) external;
}

/// @notice The 1:1 stable module: what users, the site and arbitrageurs call.
interface IStableModule {
    /// @notice Everything that defines a leg: at construction and in ADD_LEG.
    struct LegConfig {
        address stable;
        address feed; //            Chainlink USD aggregator of the stable
        uint32 maxAge; //           oldest answer accepted (the feed's heartbeat + 1 h)
        uint16 bandBps; //          mint only while |answer - $1| <= this (100 = 0.99-1.01)
        uint32 reopenDelay; //      seconds in band, as seen by `poke`, before minting reopens (6 h)
        bytes4 freezeSelector; //   `f(address) returns (bool)` on the stable: is this account frozen (0 = none)
        uint128 cap; //             on imdUSD outstanding through this leg
        uint128 dailyCap; //        imdUSD a day this leg mints (a bucket that refills in a straight line)
        uint128 target; //          T: liquid reserve (18 decimals) at which the exit fee is lowest
        uint64 feeMin; //           exit fee at or above the target (1e18 = 100%)
        uint64 feeMax; //           exit fee when the liquid reserve is empty
        uint64 mintFeeMax; //       mint fee at or above the target (0 when empty)
        address adapter; //         yield adapter (0 = the leg holds everything idle)
        uint16 yieldBps; //         most of the reserve the adapter may hold
        uint16 idleBps; //          idle >= this share of the reserve ...
        uint128 idleFloor; //       ... and >= the first `idleFloor` of it (18 decimals)
        uint16 maxYieldBps; //      yield recognised a year, at most, as a share of the amount in the vault
    }

    /// @notice Pay `amountIn` of `stable`, receive imdUSD at min($1, the feed) less the mint fee. Needs the leg open.
    function mint(address stable, uint256 amountIn, uint256 minOut, address to) external returns (uint256 out);
    /// @notice Pay `amountIn` imdUSD, receive `stable` 1:1 less the exit fee. Never paused; needs liquid reserve only.
    /// Pays from the idle balance first and takes only the rest from the leg's vault. NEVER RETURNS 0: it pays `out > 0` or
    /// reverts with nothing moved. If the vault does not deliver what the exit needs from it, the call reverts and nothing
    /// is recorded (the structure pass): ask for an amount the idle balance covers (`stable.balanceOf(module)`; such an exit
    /// never calls the vault), or try again later. `quoteRedeem` / `maxRedeem` assume the vault releases what it says.
    function redeem(address stable, uint256 amountIn, uint256 minOut, address to) external returns (uint256 out);
    /// @notice Re-read the leg's feed and freeze flag (closes minting, or runs the reopen clock), report the shortfall that
    /// stands on the module's own books (idle + booked under the outstanding; no vault is read for it), and pay the module's
    /// hub row loss with held imdUSD and this leg's owned value (what `settleLoss()` did; removed for size).
    function poke(address stable) external;
    /// @notice Move idle <-> vault toward the buffer rule. Returns the new amount in the vault. Reverts (recording nothing)
    /// if the vault does not take or deliver what the move needs.
    function rebalance(address stable) external returns (uint256 inVault);
    /// @notice Recognise the vault's yield, under the leg's rate cap. Returns what was recognised.
    function harvest(address stable) external returns (uint256 recognised);

    function quoteMint(address stable, uint256 amountIn) external view returns (uint256 out, uint256 fee);
    function quoteRedeem(address stable, uint256 amountIn) external view returns (uint256 out, uint256 fee);
    // `liquid(stable)` and `reserve(stable)` were removed for size (wave-6 fixes): read them off chain as `_snap` does:
    // idle = stable.balanceOf(module); vault = min(leg.booked, adapter.assets()); vaultLiquid = min(adapter.liquid(), vault);
    // reserve = idle + vault; liquid = (frozen ? 0 : idle) + vaultLiquid (test/utils/StableKit.sol StableViews).
    /// @notice The most imdUSD `redeem` takes for this stable now (the cost of the whole liquid reserve).
    function maxRedeem(address stable) external view returns (uint256);
    // `maxMint(stable)` was removed for size (wave-7 panel-2 fixes): off chain it is 0 unless `mintOpen(stable)`, else the
    // least of hub.room(module), leg.cap - leg.minted, the daily bucket's room (dailyCap - dayUsed decayed at dailyCap a day
    // since dayAt), each plus held imdUSD above hub.lossOf(module) for the first (test/utils/StableKit.sol StableViews.maxMint).
    /// @notice The spoke's own estimate, in imdUSD, of what backs its outstanding (hub obligation d). Never read on chain.
    function assets() external view returns (uint256);
}
