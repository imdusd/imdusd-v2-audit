// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import {ImdUSD} from "../../src/ImdUSD.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";

/// @dev A spoke the test drives one hub call at a time. It approves the hub once (for `payReserve`).
contract TestSpoke {
    MinterHub public immutable hub;
    ImdUSD public immutable usd;

    constructor(MinterHub hub_) {
        hub = hub_;
        usd = hub_.token();
        usd.approve(address(hub_), type(uint256).max);
    }

    function mint(address to, uint256 amount) external returns (bool) {
        return hub.mint(to, amount);
    }

    function burn(uint256 amount) external returns (bool) {
        return hub.burn(amount);
    }

    /// @dev Obligation (b): pull with an allowance, then burn the spoke's own balance.
    function burnFrom(address from, uint256 amount) external {
        usd.transferFrom(from, address(this), amount);
        hub.burn(amount);
    }

    function report(uint256 amount) external returns (uint256) {
        return hub.reportLoss(amount);
    }

    function pay(uint256 amount) external {
        hub.payReserve(amount);
    }

    function restore(uint256 amount) external returns (uint256) {
        return hub.restore(amount);
    }

    function assets() external view returns (uint256) {
        return usd.balanceOf(address(this));
    }
}

struct Call {
    address target;
    bytes data;
}

/// @dev A hostile spoke: anyone may make it send ANY sequence of calls (to the hub, the token, the Ledger, anything) in
/// one transaction, plainly or from inside an imdUSD flash loan's callback (the only callback the token ever makes).
/// Failed calls are tolerated so a sequence explores past a refusal.
contract HostileSpoke is TestSpoke, IERC3156FlashBorrower {
    uint256 public lastOk; // bit i = call i of the last run succeeded
    bytes public lastReturn; // the return data of the last call of the last run

    constructor(MinterHub hub_) TestSpoke(hub_) {}

    /// @dev Brackets each call of `run`, so a reader of recorded logs can drop the logs of a call that reverted (forge 1.8.3
    /// keeps a reverted frame's events in `vm.getRecordedLogs()`, later versions drop them: HubHandler reads both the same).
    event CallBegin();
    event CallEnd(bool ok);

    function run(Call[] memory calls) public returns (uint256 ok) {
        for (uint256 i; i < calls.length; ++i) {
            emit CallBegin();
            (bool s, bytes memory ret) = calls[i].target.call(calls[i].data);
            emit CallEnd(s);
            if (s) ok |= 1 << i;
            if (i == calls.length - 1) lastReturn = ret;
        }
        lastOk = ok;
    }

    function flash(uint256 amount, Call[] calldata calls) external {
        usd.flashLoan(this, address(usd), amount, abi.encode(calls));
    }

    function onFlashLoan(address, address, uint256 amount, uint256, bytes calldata data) external returns (bytes32) {
        require(msg.sender == address(usd), "not the token");
        run(abi.decode(data, (Call[])));
        usd.approve(address(usd), amount);
        return keccak256("ERC3156FlashBorrower.onFlashLoan");
    }
}
