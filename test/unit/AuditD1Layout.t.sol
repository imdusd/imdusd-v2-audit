// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";

/// Found by an internal review
/// PROPERTY: each delegatecall pair shares ONE storage layout: the host and its module (core and house: Ledger /
/// LedgerSettlement, Parameters / ParametersRules) each inherit exactly the same single STATEFUL base; what else they inherit
/// (the shared code in src/common, structure pass: one Ledger) and they themselves declare no state variable (only constants
/// and immutables, which take no slot), so every slot means the same thing on both sides. A
/// source scan, read-only (fs_permissions ./src): a state variable added to either side, or a different `is` list, fails
/// here. The same check against the compiler's own layouts runs before a launch plan (deploy/mainnet/layout.py, launch.sh).
contract AuditD1LayoutTest is Test {
    string[5] internal SKIP = ["function", "event", "error", "modifier", "using"];

    function test_delegatecallPairsShareOneLayout() public {
        _pair(
            "src/Ledger.sol", "Ledger", "src/LedgerSettlement.sol", "LedgerSettlement",
            "LedgerBase", ", LedgerActions", ", SettlementCommon"
        );
        _pair(
            "src/Parameters.sol", "Parameters", "src/ParametersRules.sol", "ParametersRules",
            "ParametersBase", ", ParametersActions", ", ParametersRulesCommon"
        );
        _pair(
            "src/house/Ledger.sol", "Ledger", "src/house/LedgerSettlement.sol", "LedgerSettlement",
            "LedgerBase", ", LedgerActions", ", SettlementCommon"
        );
        _pair(
            "src/house/Parameters.sol", "Parameters", "src/house/ParametersRules.sol", "ParametersRules",
            "ParametersBase", ", ParametersActions", ", ParametersRulesCommon"
        );
        // the shared code beside the stateful base: no state
        assertEq(_stateVars(vm.readFile("src/common/ParametersActions.sol"), "ParametersActions"), 0);
        assertEq(_stateVars(vm.readFile("src/common/ParametersRulesCommon.sol"), "ParametersRulesCommon"), 0);
        assertEq(_stateVars(vm.readFile("src/common/LedgerActions.sol"), "LedgerActions"), 0);
        assertEq(_stateVars(vm.readFile("src/common/SettlementCommon.sol"), "SettlementCommon"), 0);
    }

    /// The scan is not hollow: it finds the state variables the bases do declare.
    function test_scanSeesStateVariables() public {
        assertGt(_stateVars(vm.readFile("src/common/LedgerCommon.sol"), "LedgerCommon"), 3);
        assertGt(_stateVars(vm.readFile("src/house/LedgerBase.sol"), "LedgerBase"), 3);
        assertGt(_stateVars(vm.readFile("src/house/ParametersBase.sol"), "ParametersBase"), 3);
        assertGt(_stateVars(vm.readFile("src/common/ParametersCommon.sol"), "ParametersCommon"), 3);
    }

    /// `base`: the one stateful base of both; `xa`, `xb`: the stateless shared code each side adds.
    function _pair(
        string memory a, string memory ca, string memory b, string memory cb,
        string memory base, string memory xa, string memory xb
    ) internal {
        _side(a, ca, string.concat(base, xa));
        _side(b, cb, string.concat(base, xb));
    }

    function _side(string memory path, string memory name, string memory base) internal {
        string memory src = vm.readFile(path);
        assertTrue(
            vm.contains(src, string.concat("\ncontract ", name, " is ", base, " {\n")),
            string.concat(path, ": must inherit exactly ", base)
        );
        assertEq(_stateVars(src, name), 0, string.concat(path, ": declares a state variable outside ", base));
    }

    /// @dev State variable declarations at member level (4 spaces) of contract `name` in `src`: lines that are not a
    /// comment, a brace, a function/event/error/modifier/using/struct/enum/constructor head, and not a constant or immutable.
    function _stateVars(string memory src, string memory name) internal returns (uint256 n) {
        string[] memory parts = vm.split(src, string.concat("contract ", name, " is "));
        assertEq(parts.length, 2, "one contract of that name");
        string[] memory lines = vm.split(parts[1], "\n");
        for (uint256 i = 1; i < lines.length; ++i) {
            bytes memory l = bytes(lines[i]);
            if (l.length > 0 && l[0] == "}") break; // the contract's end
            if (l.length < 5 || l[0] != " " || l[1] != " " || l[2] != " " || l[3] != " " || l[4] == " ") continue;
            string memory t = vm.trim(lines[i]);
            bytes memory tb = bytes(t);
            if (tb[0] == "/" || tb[0] == "*" || tb[0] == "}" || tb[0] == "{" || tb[0] == ")") continue;
            if (_startsWithAny(t)) continue;
            if (vm.contains(t, " constant ") || vm.contains(t, " immutable ")) continue;
            ++n;
            emit log_named_string("state variable", t);
        }
    }

    function _startsWithAny(string memory t) internal returns (bool) {
        for (uint256 i; i < SKIP.length; ++i) {
            if (vm.indexOf(t, string.concat(SKIP[i], " ")) == 0) return true;
        }
        return vm.indexOf(t, "struct ") == 0 || vm.indexOf(t, "enum ") == 0 || vm.indexOf(t, "constructor(") == 0
            || vm.indexOf(t, "receive(") == 0 || vm.indexOf(t, "fallback(") == 0;
    }
}
