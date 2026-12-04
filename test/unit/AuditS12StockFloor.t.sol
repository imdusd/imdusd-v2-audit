// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StockOracleBase} from "../utils/StockOracleBase.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {Pulse} from "../../src/Pulse.sol";

/// An internal review (the answer floor and the sequencer grace): design S's lower bound and the sequencer
/// grace. Regression of the review's proof inverted (before the fix two rounds at 1/100 of the level price $1).
/// PROPERTIES:
///  F7 an answer under MIN_ANSWER never prices (either round), so a scale drop or a fall past a tenth of the deploy level fails
///     closed as a dead feed; at or above MIN_ANSWER two rounds within JUMP of each other still price any level (stated).
///  F8 with a Pulse, nothing prices while it reads a grace (a pending silence included); after the grace, the rule as before.
contract AuditS12StockFloorTest is StockOracleBase {
    function setUp() public {
        _deploy();
    }

    function test_F7_twoLowRoundsUnderMinAnswerAreUnpriced() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 10 minutes);
        assertEq(_priced(o), uint256(P));
        _print(monOpen + 90 minutes, P / 100); // the first low round
        _unpriced(o, StockOracle.BadAnswer.selector);
        _unpriced(oS, StockOracle.BadAnswer.selector);
        _print(monOpen + 92 minutes, P / 100); // the second: was priced at 1% before the fix
        _unpriced(o, StockOracle.BadAnswer.selector);
        _unpriced(oS, StockOracle.BadAnswer.selector);
        // one honest round after a low one: the round before it is under MIN_ANSWER, still unpriced until two honest rounds
        _print(monOpen + 95 minutes, P);
        _unpriced(o, StockOracle.BadAnswer.selector);
        _print(monOpen + 96 minutes, P);
        assertEq(_priced(o), uint256(P), "two honest rounds price again");
    }

    /// A real fall walked down in steps within JUMP prices to MIN_ANSWER and fails closed under it (as a dead feed).
    function test_F7_aFallPastMinAnswerFailsClosed() public {
        int256 a = P;
        uint256 t = monOpen + 1 minutes;
        _print(t, a);
        while (a * 96 / 100 >= int256(MIN_ANSWER)) {
            a = a * 96 / 100;
            t += 1 minutes;
            _print(t, a);
            assertEq(_priced(o), uint256(a), "priced down to MIN_ANSWER");
        }
        t += 1 minutes;
        _print(t, a * 96 / 100); // under MIN_ANSWER
        _unpriced(o, StockOracle.BadAnswer.selector);
    }

    /// The residual F7 states: at MIN_ANSWER two rounds within JUMP price it (no bound against an older level).
    function test_F7_residual_atMinAnswerTwoRoundsPrice() public {
        _print(monOpen + 1 minutes, int256(MIN_ANSWER) + 1);
        _print(monOpen + 2 minutes, int256(MIN_ANSWER));
        assertEq(_priced(o), MIN_ANSWER);
    }

    function test_F8_noPriceInTheSequencerGrace() public {
        _at(monOpen - 5 minutes);
        Pulse pulse = new Pulse(15 minutes, 1 hours); // 4663's numbers
        StockOracle.Config memory c = _cfg(false);
        c.pulse = address(pulse);
        StockOracle g = new StockOracle(c);
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _at(monOpen + 3 minutes);
        pulse.poke();
        assertEq(_priced(g), uint256(P), "a live chain prices as before");
        // a halt: 40 min with no block. Before anyone pokes, the pending silence already reads as grace.
        _at(monOpen + 43 minutes);
        _unpriced(g, StockOracle.Grace.selector);
        assertEq(_priced(o), uint256(P), "an oracle with no Pulse does not wait");
        pulse.poke(); // the first transaction after the halt opens a 1 h grace
        _unpriced(g, StockOracle.Grace.selector);
        for (uint256 k = 1; k <= 5; ++k) {
            _at(monOpen + 43 minutes + k * 10 minutes); // the chain is live again: pokes inside the gap
            pulse.poke();
            _unpriced(g, StockOracle.Grace.selector);
        }
        _at(monOpen + 43 minutes + 59 minutes);
        pulse.poke();
        _unpriced(g, StockOracle.Grace.selector);
        _at(monOpen + 43 minutes + 1 hours);
        pulse.poke();
        assertEq(_priced(g), uint256(P), "priced once the grace has run");
    }

    /// F4 with its duration (stated, not a rule change): a REAL move past JUMP printed in one round is unpriced until
    /// the feed prints a round within JUMP of it; on a flat tape that is the next 0.5% move or the 24 h heartbeat.
    function test_F4_residual_realJumpWaitsForTheNextRound() public {
        _print(monOpen + 1 minutes, P);
        _print(monOpen + 2 minutes, P);
        _print(monOpen + 30 minutes, P * 92 / 100);
        for (uint256 t = monOpen + 31 minutes; t < monClose; t += 30 minutes) {
            _at(t);
            _unpriced(o, StockOracle.Jump.selector);
        }
        _at(tueOpen + 10 minutes);
        _unpriced(o, StockOracle.Jump.selector);
        _print(tueOpen + 30 minutes, P * 92 / 100);
        assertEq(_priced(o), uint256(P) * 92 / 100);
    }
}
