// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {Timelock} from "../../src/gov/Timelock.sol";

/// @notice The shared governance helper of every test (the structure pass): one Timelock per governor, and the old
/// propose / applyPending / cancel / pending* shapes spelled against it.
/// @dev A LIBRARY whose state lives in cheatcode storage (`vm.store` on `REG`), so every contract of a test (rigs,
/// handlers, the test itself) sees the same registry, and so a lookup makes NO external call: a `vm.prank` or a
/// `vm.expectRevert` placed before `Gov.tlOf(x).queue(..)`, `Gov.exec(x)` or `Gov.cancel(x)` still lands on the Timelock call.
///  - `Gov.tl(gov)`: the Timelock of governor `gov` (made on first use, at an address derived from `gov`).
///  - `Gov.tlOf(target)`: the Timelock a governed contract was built with (found in its code when several are registered).
///  - `Gov.exec(target[, kind])`: execute the oldest operation queued for the target (of that kind), AS THE GOVERNOR unless a
///    prank is already active. No such operation: the Timelock's `NothingPending`.
///  - `Gov.cancel(target[, kind])`: `Timelock.cancel` of that operation, as whoever the test pranks (a no-op for none).
///  - `Gov.go(target, payload)`: queue, wait the delay, execute, as the governor.
/// Timelock layout read here: slot 0 `count`, slot 1 `_ops`, slot 2 `epochOf`.
interface IGovernedView {
    function timelock() external view returns (address);
}

library Gov {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant REG = address(uint160(uint256(keccak256("test.gov.registry"))));

    function tl(address gov) internal returns (address a) {
        a = address(uint160(uint256(keccak256(abi.encode("test.timelock", gov)))));
        if (a.code.length == 0) {
            // Under `isolate` a call from the test contract is its own transaction and bumps the caller's nonce: put it back,
            // so an address a test predicted from its nonce before this helper ran is still the one it creates at.
            uint64 nonce = vm.getNonce(address(this));
            vm.etch(a, abi.encodePacked(type(Timelock).creationCode, abi.encode(gov)));
            (bool ok, bytes memory runtime) = a.call("");
            require(ok, "Gov: timelock");
            vm.etch(a, runtime);
            vm.setNonceUnsafe(address(this), nonce);
            vm.label(a, "Timelock");
            _register(a, gov);
        }
    }

    /// @dev A Timelock made elsewhere (a deploy script): make `tlOf` / `exec` find it.
    function register(address timelock) internal {
        _register(timelock, Timelock(timelock).governor());
    }

    function _register(address a, address gov) private {
        uint256 n = uint256(vm.load(REG, 0));
        for (uint256 i; i < n; ++i) {
            if (address(uint160(uint256(vm.load(REG, bytes32(1 + i))))) == a) return;
        }
        vm.store(REG, bytes32(1 + n), bytes32(uint256(uint160(a))));
        vm.store(REG, keccak256(abi.encode(a)), bytes32(uint256(uint160(gov))));
        vm.store(REG, 0, bytes32(n + 1));
    }

    function governorOf(Timelock t) internal view returns (address g) {
        g = address(uint160(uint256(vm.load(REG, keccak256(abi.encode(address(t)))))));
        if (g == address(0)) g = t.governor(); // not registered: a call (see `tlOf`)
    }

    /// @dev The Timelock `target` was built with. No external call.
    function tlOf(address target) internal view returns (Timelock) {
        uint256 n = uint256(vm.load(REG, 0));
        bytes memory code = target.code;
        for (uint256 i; i < n; ++i) {
            address a = address(uint160(uint256(vm.load(REG, bytes32(1 + i)))));
            if (_contains(code, a)) return Timelock(a);
        }
        // Not registered (a deploy script made it): ask the target. This IS a call: it takes a pending prank / expectRevert,
        // so a test that pranks first registers the script's Timelock in its setUp (`Gov.register`).
        return Timelock(IGovernedView(target).timelock());
    }

    function _contains(bytes memory code, address a) private pure returns (bool found) {
        uint256 n = code.length;
        if (n < 20) return false;
        assembly ("memory-safe") {
            let p := add(code, 0x20)
            let end := add(p, sub(n, 19))
            for {} lt(p, end) { p := add(p, 1) } {
                if eq(shr(96, mload(p)), a) {
                    found := 1
                    break
                }
            }
        }
    }

    // ---------------------------------------------------------------- reading the Timelock without a call

    function _op(Timelock t, uint256 id) private view returns (address target, uint256 eta_, uint256 epoch, bytes32 base) {
        base = keccak256(abi.encode(id, uint256(1)));
        uint256 w = uint256(vm.load(address(t), base));
        (target, eta_, epoch) = (address(uint160(w)), (w >> 160) & 0xffffffffffff, w >> 208);
    }

    function _epoch(Timelock t, address target) private view returns (uint256) {
        return uint256(vm.load(address(t), keccak256(abi.encode(target, uint256(2))))) & 0xffffffffffff;
    }

    function _payload(Timelock t, bytes32 base) private view returns (bytes memory out) {
        bytes32 slot = bytes32(uint256(base) + 1);
        uint256 w = uint256(vm.load(address(t), slot));
        if (w & 1 == 0) {
            uint256 len = (w & 0xff) / 2;
            out = new bytes(len);
            for (uint256 i; i < len; ++i) out[i] = bytes32(w)[i];
        } else {
            uint256 len = (w - 1) / 2;
            out = new bytes(len);
            uint256 d = uint256(keccak256(abi.encode(slot)));
            for (uint256 i; i < len; i += 32) {
                bytes32 word = vm.load(address(t), bytes32(d + i / 32));
                assembly ("memory-safe") {
                    mstore(add(add(out, 0x20), i), word)
                }
            }
        }
    }

    function _first(Timelock t, bytes32 base) private view returns (uint256) {
        bytes32 slot = bytes32(uint256(base) + 1);
        return uint256(vm.load(address(t), bytes32(uint256(keccak256(abi.encode(slot))))));
    }

    uint256 private constant ANY = type(uint256).max;

    /// @dev The oldest operation queued for `target` (of `kind`, or any) that was neither executed nor cancelled and can
    /// still land; failing that the oldest expired one (its execute reverts `Expired`, as the old slot's did). 0 = none.
    function _find(address target, uint256 kind) private view returns (Timelock t, uint256 id) {
        t = tlOf(target);
        uint256 n = uint256(vm.load(address(t), 0));
        uint256 e = _epoch(t, target);
        uint256 nowT = vm.getBlockTimestamp();
        uint256 expired;
        for (uint256 i = 1; i <= n; ++i) {
            (address tg, uint256 eta_, uint256 ep, bytes32 base) = _op(t, i);
            if (tg == target && eta_ != 0 && ep == e && (kind == ANY || _first(t, base) == kind)) {
                if (nowT <= eta_ + 7 days) return (t, i); // the oldest that can still land
                if (expired == 0) expired = i;
            }
        }
        id = expired; // none can land: the oldest expired one (its execute reverts `Expired`, its cancel clears it)
    }

    function idOf(address target) internal view returns (uint256 id) {
        (, id) = _find(target, ANY);
    }

    function idOf(address target, uint256 kind) internal view returns (uint256 id) {
        (, id) = _find(target, kind);
    }

    /// @notice How many operations are queued for `target` (not executed, not cancelled).
    function countOf(address target) internal view returns (uint256 k) {
        Timelock t = tlOf(target);
        uint256 n = uint256(vm.load(address(t), 0));
        uint256 e = _epoch(t, target);
        for (uint256 i = 1; i <= n; ++i) {
            (address tg, uint256 eta_, uint256 ep,) = _op(t, i);
            if (tg == target && eta_ != 0 && ep == e) ++k;
        }
    }

    /// @notice Bit k set = an operation of kind k (first payload word, kinds under 256) is queued for `target`.
    function kinds(address target) internal view returns (uint256 bits) {
        Timelock t = tlOf(target);
        uint256 n = uint256(vm.load(address(t), 0));
        uint256 e = _epoch(t, target);
        for (uint256 i = 1; i <= n; ++i) {
            (address tg, uint256 eta_, uint256 ep, bytes32 base) = _op(t, i);
            if (tg == target && eta_ != 0 && ep == e) {
                uint256 k = _first(t, base);
                if (k < 256) bits |= uint256(1) << k;
            }
        }
    }

    function eta(address target) internal view returns (uint256 eta_) {
        (Timelock t, uint256 id) = _find(target, ANY);
        if (id != 0) (, eta_,,) = _op(t, id);
    }

    function eta(address target, uint256 kind) internal view returns (uint256 eta_) {
        (Timelock t, uint256 id) = _find(target, kind);
        if (id != 0) (, eta_,,) = _op(t, id);
    }

    function pending(address target) internal view returns (bytes memory p) {
        (Timelock t, uint256 id) = _find(target, ANY);
        if (id != 0) {
            (,,, bytes32 base) = _op(t, id);
            p = _payload(t, base);
        }
    }

    function pendingOf(address target, uint256 kind) internal view returns (bytes memory p, uint256 eta_) {
        (Timelock t, uint256 id) = _find(target, kind);
        if (id != 0) {
            bytes32 base;
            (, eta_,, base) = _op(t, id);
            p = _payload(t, base);
        }
    }

    // ---------------------------------------------------------------- acting

    function _asGovernor(Timelock t) private {
        (VmSafe.CallerMode mode,,) = vm.readCallers();
        if (mode == VmSafe.CallerMode.None) vm.prank(governorOf(t));
    }

    /// @notice Prank the governor of `target`'s Timelock for the next call, unless the test already pranks someone.
    function asGov(address target) internal {
        _asGovernor(tlOf(target));
    }

    /// @notice Prank the governor for the next call even while another prank is active (inside a mock a test calls under a
    /// prank: the outer prank has been applied, so it may be replaced for one call).
    function asGovForce(address target) internal {
        vm.prank(governorOf(tlOf(target)));
    }

    /// @notice Queue as the governor (unless the test already pranks someone).
    function q(address target, bytes memory payload) internal returns (uint256 id) {
        Timelock t = tlOf(target);
        _asGovernor(t);
        return t.queue(target, payload);
    }

    function exec(address target) internal {
        (Timelock t, uint256 id) = _find(target, ANY);
        _asGovernor(t);
        t.execute(id);
    }

    function exec(address target, uint256 kind) internal {
        (Timelock t, uint256 id) = _find(target, kind);
        _asGovernor(t);
        t.execute(id);
    }

    /// @notice The converted "a stranger applies the matured change" step: `who` (not the governor) tries to execute and is
    /// refused `NotGovernor`; then the governor executes. With `who` the governor it is a plain execute.
    function execNotBy(address who, address target) internal {
        (Timelock t, uint256 id) = _find(target, ANY);
        _execNotBy(who, t, id);
    }

    function execNotBy(address who, address target, uint256 kind) internal {
        (Timelock t, uint256 id) = _find(target, kind);
        _execNotBy(who, t, id);
    }

    function _execNotBy(address who, Timelock t, uint256 id) private {
        address g = governorOf(t);
        if (who != g) {
            vm.prank(who);
            (bool ok, bytes memory ret) = address(t).call(abi.encodeCall(Timelock.execute, (id)));
            require(!ok && bytes4(ret) == Timelock.NotGovernor.selector, "Gov: a stranger executed a queued change");
        }
        vm.prank(g);
        t.execute(id);
    }

    /// @notice The operation of `kind` queued for `target` is still queued, and a stranger cannot execute it.
    function strangerCannotExec(address target, uint256 kind) internal {
        (Timelock t, uint256 id) = _find(target, kind);
        require(id != 0, "Gov: nothing queued of that kind");
        vm.prank(address(0xBADBAD));
        (bool ok, bytes memory ret) = address(t).call(abi.encodeCall(Timelock.execute, (id)));
        require(!ok && bytes4(ret) == Timelock.NotGovernor.selector, "Gov: a stranger executed a queued change");
    }

    function execId(address target, uint256 id) internal {
        Timelock t = tlOf(target);
        _asGovernor(t);
        t.execute(id);
    }

    /// @dev As whoever the test pranks (the old `cancel` was governor-only too): no prank is added.
    function cancel(address target) internal {
        (Timelock t, uint256 id) = _find(target, ANY);
        t.cancel(id);
    }

    function cancel(address target, uint256 kind) internal {
        (Timelock t, uint256 id) = _find(target, kind);
        t.cancel(id);
    }

    /// @notice The first leg of the Safe's incident batch [timelock.cancelAll(target), target.<instant act>()], as the
    /// governor (unless the test already pranks someone).
    function clear(address target) internal {
        Timelock t = tlOf(target);
        _asGovernor(t);
        t.cancelAll(target);
    }

    /// @notice The targeted form of the incident batch's first leg: the governor cancels every operation of `kind` queued
    /// for `target` (`Timelock.cancel(id)` each). Never reverts.
    function drop(address target, uint256 kind) internal {
        Timelock t = tlOf(target);
        address g = governorOf(t);
        for (uint256 id = idOf(target, kind); id != 0; id = idOf(target, kind)) {
            vm.prank(g);
            t.cancel(id);
        }
    }

    /// @notice Old calldata -> the call that does the same thing today (for tests that build a Safe batch from calldata):
    /// propose(bytes) -> Timelock.queue(target, payload); cancel() -> Timelock.cancelAll(target); cancel(uint8) ->
    /// Timelock.cancel(id of that kind); applyPending() / applyPending(uint8) -> Timelock.execute(id). Anything else is
    /// returned as it is. The caller makes the call (as itself: a stranger's execute is refused by the Timelock).
    function route(address target, bytes memory data) internal view returns (address to, bytes memory out) {
        (to, out) = (target, data);
        if (data.length < 4) return (to, out);
        bytes4 sel = bytes4(data);
        bytes memory args = new bytes(data.length - 4);
        for (uint256 i; i < args.length; ++i) args[i] = data[i + 4];
        if (sel == bytes4(keccak256("propose(bytes)"))) {
            return (address(tlOf(target)), abi.encodeCall(Timelock.queue, (target, abi.decode(args, (bytes)))));
        } else if (sel == bytes4(keccak256("cancel()"))) {
            return (address(tlOf(target)), abi.encodeCall(Timelock.cancelAll, (target)));
        } else if (sel == bytes4(keccak256("cancel(uint8)"))) {
            return (address(tlOf(target)), abi.encodeCall(Timelock.cancel, (idOf(target, abi.decode(args, (uint8))))));
        } else if (sel == bytes4(keccak256("applyPending()"))) {
            return (address(tlOf(target)), abi.encodeCall(Timelock.execute, (idOf(target))));
        } else if (sel == bytes4(keccak256("applyPending(uint8)"))) {
            return (address(tlOf(target)), abi.encodeCall(Timelock.execute, (idOf(target, abi.decode(args, (uint8))))));
        }
    }

    /// @notice Queue, wait out the delay and execute, as the governor.
    function go(address target, bytes memory payload) internal {
        Timelock t = tlOf(target);
        address g = governorOf(t);
        vm.prank(g);
        uint256 id = t.queue(target, payload);
        vm.warp(vm.getBlockTimestamp() + 48 hours);
        vm.prank(g);
        t.execute(id);
    }
}
