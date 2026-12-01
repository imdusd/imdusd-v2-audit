// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho, MarketParams, Id} from "../vendor/morpho/IMorpho.sol";

/// @notice A borrower with no functions: its constructor borrows `amount` against collateral already
/// supplied on its behalf and sends the imdUSD to `receiver`; its runtime has no function, so the position can never be
/// repaid or withdrawn by it (anyone may still repay on its behalf: Morpho allows that for any position).
contract DeadBorrower {
    constructor(IMorpho morpho, MarketParams memory p, uint256 amount, address receiver) {
        morpho.borrow(p, amount, 0, address(this), receiver);
    }
}

/// @notice Market creation in one transaction, run by the Safe or the keeper in a regular session with the
/// market's oracle priced (the dead borrow needs a price): create the Morpho market if it does not exist, supply
/// `deadSupply` of the loan token on behalf of 0x...dEaD, and open a permanent borrow of `deadBorrow` against
/// `collateral` from a `DeadBorrower` (CREATE2, salt = the market id: one per market). The caller funds both legs and gets
/// the borrowed imdUSD back. Holds nothing after the call; no owner; mints nothing.
contract StockMarketSeeder {
    using SafeERC20 for IERC20;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    IMorpho public immutable morpho;

    event Seeded(Id indexed id, address borrower, uint256 deadSupply, uint256 collateral, uint256 deadBorrow);

    constructor(IMorpho morpho_) {
        morpho = morpho_;
    }

    function create(MarketParams calldata p, uint256 deadSupply, uint256 collateral, uint256 deadBorrow)
        external
        returns (address borrower)
    {
        Id id = Id.wrap(keccak256(abi.encode(p)));
        if (morpho.market(id).lastUpdate == 0) morpho.createMarket(p);
        IERC20 loan = IERC20(p.loanToken);
        loan.safeTransferFrom(msg.sender, address(this), deadSupply);
        loan.forceApprove(address(morpho), deadSupply);
        morpho.supply(p, deadSupply, 0, DEAD, "");
        borrower = predict(p, msg.sender, deadBorrow);
        IERC20 coll = IERC20(p.collateralToken);
        coll.safeTransferFrom(msg.sender, address(this), collateral);
        coll.forceApprove(address(morpho), collateral);
        morpho.supplyCollateral(p, collateral, borrower, "");
        address made = address(new DeadBorrower{salt: Id.unwrap(id)}(morpho, p, deadBorrow, msg.sender));
        assert(made == borrower);
        emit Seeded(id, borrower, deadSupply, collateral, deadBorrow);
    }

    /// @notice Where the dead borrower of market `p` lands for this caller and amount.
    function predict(MarketParams calldata p, address receiver, uint256 deadBorrow) public view returns (address) {
        bytes32 h = keccak256(
            abi.encodePacked(type(DeadBorrower).creationCode, abi.encode(morpho, p, deadBorrow, receiver))
        );
        bytes32 salt = keccak256(abi.encode(p));
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, h)))));
    }
}
