// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ParametersBase} from "../../src/ParametersBase.sol";
import {Parameters} from "../../src/Parameters.sol";
import {MinterHub} from "../../src/hub/MinterHub.sol";
import {StableModule} from "../../src/peg/StableModule.sol";
import {IYieldAdapter} from "../../src/peg/IStableModule.sol";
import {FixedLoans} from "../../src/spokes/FixedLoans.sol";
import {MorphoLender} from "../../src/morpho/MorphoLender.sol";
import {StockOracle} from "../../src/stocks/StockOracle.sol";
import {MarketParams, Id, IMorpho} from "../../src/vendor/morpho/IMorpho.sol";
import {DeployTypes, StocksConfig} from "../DeployConfig.sol";
import {Timelock} from "../../src/gov/Timelock.sol";
import {Governed} from "../../src/Governed.sol";
import {LaunchBase, EthEntry, RobinhoodEntry, BaseChainEntry} from "./LaunchBase.sol";

interface IHouseParams {
    function SET_RISK() external view returns (uint8);
    function BATCH() external view returns (uint8);
    function storedRisk(bytes32) external view returns (HouseRisk memory);
}

/// @dev The house's Risk struct (src/house/ParametersBase.sol: the pre-strip shape, with `redeemCap`).
struct HouseRisk {
    uint64 mat;
    uint64 chop;
    uint64 cut;
    uint64 chip;
    uint64 rateFloor;
    uint64 yieldFee;
    uint64 skew;
    uint64 pegFloor;
    uint128 line;
    uint128 dust;
    uint64 redeemFloor;
    uint64 redeemDivisor;
    uint128 redeemCap;
}

interface IFeedRead {
    function read() external view returns (uint256 price, bool ok);
}

/// @notice THE SAFE'S LAUNCH FILES, one per call, as Safe Transaction Builder JSON. Each is SIMULATED FROM THE
/// SAFE on the live chain first, then applied in the simulation by a stranger after its timelock (one second early must
/// fail), and only then written. Every gate of 07 L8 is a REFUSAL here (the Safe at threshold could still sign by hand:
/// accepted, public for 48 h). Files go to <LAUNCH_OUT>/safe/. Numbers: config().launch (PLACEHOLDERS).
///   (E = Ethereum, R = Robinhood Chain, B = Base; a file a chain has no pieces for is refused there)
///   h1()   E,R,B hub ADD_SPOKE [StableModule]                                  written at D after the close
///   c1()   E,R,B Parameters BATCH of SET_RISK lines (0 -> the config's)        refused until H1 applied and the module's
///                                                                            liquid reserve >= launch.seedMin
///   h2()   E     hub ADD_SPOKE [house Ledger, FixedLoans]                     refused until H1 applied and the module seeded
///   hl()   E     house Parameters BATCH: SIMD + SEAT lines                    refused until LAUNCH_LEGS_CHECKED=yes and every
///                                                                            house leg reads a price now (and the seed)
///   h3()   R     hub ADD_SPOKE [MorphoLender]                                 refused until H1 applied and the module seeded, and where
///                                                                            launch.lenderCap is 0 (B: its lender has no row on day 1)
///   ml(i)  R     MorphoLender APPROVE ticker i (its market, LLTV, cap)         refused unless the market exists in Morpho with
///                                                                            the dead deposit and borrow (lender's own check)
///   h4()   E     hub ADD_SPOKE [Migrator], small                              refused until C1 and HL applied and
///                                                                            LAUNCH_WEEK_OF_BORROWING=yes
///   fl()   E     FixedLoans lowerLendPrice + affirm(configHash) (both instant), on the    refused until H2 applied, without LAUNCH_LEND_PRICE
///                day H2 applies and then every week (min(current,        (0.4 x the trailing 30-day low, 18 decimals), or with
///                0.4 x the 30-day low))                                         a lend price over the one in force
abstract contract SafeBatch is LaunchBase {
    struct Tx {
        address to;
        bytes data;
    }

    function _dir() internal virtual returns (string memory dir) {
        _landed();
        dir = string.concat(_out(), "/safe");
        vm.createDir(dir, true);
    }

    // ---------------------------------------------------------------- the files

    function h1() external {
        string memory dir = _dir();
        StableModule m = _module();
        require(address(m) != address(0), "this chain has no stable module");
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](1);
        rows[0] = MinterHub.NewSpoke(address(m), config().launch.moduleCap, false, 0);
        _spokes(dir, "H1", "Hub row: the stable module", rows);
    }

    function c1() external {
        string memory dir = _dir();
        _seeded();
        DeployTypes.Config memory cfg = config();
        Parameters p = _params();
        bytes[] memory items = new bytes[](cfg.ilks.length);
        string memory what;
        for (uint256 i; i < cfg.ilks.length; ++i) {
            ParametersBase.Risk memory r = p.storedRisk(cfg.ilks[i].ilk);
            require(r.line == 0, "C1: a core line has moved from genesis: decide any change by hand");
            r.line = cfg.launch.lines[i];
            items[i] = abi.encode(p.SET_RISK(), cfg.ilks[i].ilk, r);
            what = string.concat(what, i == 0 ? "" : ", ", _s(cfg.ilks[i].ilk), " ", vm.toString(uint256(r.line) / 1e18));
        }
        require(_queuedKinds(address(p)) & ((uint256(1) << p.SET_RISK()) | (uint256(1) << p.BATCH())) == 0, "C1: a SET_RISK or BATCH is queued for Parameters: execute or cancel it first");
        Tx[] memory t = new Tx[](1);
        t[0] = _queueTx(address(p), abi.encode(p.BATCH(), items));
        uint256 at = vm.getBlockTimestamp();
        _exec(t);
        _land(dir, "C1", "Core lines 0 -> first lines", address(p));
        for (uint256 i; i < cfg.ilks.length; ++i) require(p.storedRisk(cfg.ilks[i].ilk).line == cfg.launch.lines[i], "simulated: line");
        _write(dir, "C1", at, "Core lines 0 -> first lines (borrowing opens)", string.concat(
            "Timelock.queue(Parameters, BATCH of SET_RISK): ", what, " imdUSD. Written only once the stable module holds its seed minimum (",
            vm.toString(cfg.launch.seedMin / 1e18), " imdUSD of liquid reserve). Timelock.queue: the Safe executes it 48 h later (file C1-X)."
        ), t);
    }

    function h2() external {
        string memory dir = _dir();
        _seeded();
        address house = _piece("house/Ledger");
        require(house != address(0), "H2: no house on this chain");
        address fixedLoans = _piece("FixedLoans");
        require(fixedLoans != address(0), "H2: no FixedLoans in the plan");
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](2);
        rows[0] = MinterHub.NewSpoke(house, config().launch.houseCap, true, config().launch.houseReserveBps);
        rows[1] = MinterHub.NewSpoke(fixedLoans, config().launch.fixedCap, true, config().launch.fixedReserveBps);
        _spokes(dir, "H2", "Hub rows: the IMD house and fixed loans", rows);
    }

    function hl() external {
        string memory dir = _dir();
        _seeded();
        require(
            keccak256(bytes(vm.envOr("LAUNCH_LEGS_CHECKED", string("")))) == keccak256("yes"),
            "HL: check the sIMD, NHI and seat legs by hand (seeded, fresh, within 5% of the pool), then LAUNCH_LEGS_CHECKED=yes"
        );
        require(_piece("house/Parameters") != address(0), "HL: no house on this chain");
        IHouseParams p = IHouseParams(_piece("house/Parameters"));
        // Every house price node reads a price NOW (a node priced 0 or failing means a leg is not seeded).
        for (uint256 i;; ++i) {
            address f = _piece("house/feed", i);
            if (f == address(0)) break;
            (bool ok, bytes memory r) = f.staticcall(abi.encodeWithSignature("read()"));
            require(ok && r.length >= 64, "HL: a house price node does not read");
            (uint256 px, bool good) = abi.decode(r, (uint256, bool));
            require(good && px != 0, "HL: a house price node is unpriced or stale: seed it first");
        }
        bytes32[2] memory ilks = [bytes32("SIMD"), "SEAT"];
        uint128[2] memory lines = [HL_SIMD_LINE, HL_SEAT_LINE];
        bytes[] memory items = new bytes[](2);
        for (uint256 i; i < 2; ++i) {
            HouseRisk memory r = p.storedRisk(ilks[i]);
            require(r.line == 0, "HL: a house line has moved from genesis");
            r.line = lines[i];
            items[i] = abi.encode(p.SET_RISK(), ilks[i], r);
        }
        Tx[] memory t = new Tx[](1);
        t[0] = _queueTx(address(p), abi.encode(p.BATCH(), items));
        uint256 at = vm.getBlockTimestamp();
        _exec(t);
        _land(dir, "HL", "House lines: SIMD and SEAT", address(p));
        _write(dir, "HL", at, "House lines: SIMD and SEAT", string.concat(
            "Timelock.queue(house Parameters, BATCH of SET_RISK): SIMD ", vm.toString(uint256(HL_SIMD_LINE) / 1e18), ", SEAT ",
            vm.toString(uint256(HL_SEAT_LINE) / 1e18), " imdUSD (the depth rule re-checks the SIMD line at apply). Written only after the legs were checked. The Safe executes it 48 h later (file HL-X)."
        ), t);
    }

    /// @dev HL's lines: PLACEHOLDERS (OPEN: house cap, SIMD line under the depth rule, seat limits).
    uint128 internal constant HL_SIMD_LINE = 25_000e18; // PLACEHOLDER(eth: house SIMD first line 25k, file HL)
    uint128 internal constant HL_SEAT_LINE = 40_000e18; // PLACEHOLDER(eth: house SEAT first line 40k, file HL)

    function h3() external {
        string memory dir = _dir();
        _seeded();
        address lender = _piece("MorphoLender");
        require(lender != address(0), "H3: no lender on this chain");
        require(config().launch.lenderCap != 0, "H3: the lender gets no hub row at launch on this chain (launch.lenderCap is 0)");
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](1);
        rows[0] = MinterHub.NewSpoke(lender, config().launch.lenderCap, true, config().launch.lenderReserveBps);
        _spokes(dir, "H3", "Hub row: the Morpho lender", rows);
    }

    function ml(uint256 i) external {
        string memory dir = _dir();
        require(_piece("StockOracle") != address(0), "ML: no stock markets on this chain");
        MorphoLender lender = MorphoLender(_piece("MorphoLender"));
        StocksConfig.Ticker memory tk = StocksConfig.tickers()[i];
        MarketParams memory mp = MarketParams(address(_usd()), tk.token, _piece("StockOracle", i), StocksConfig.IRM, tk.lltv);
        Id id = Id.wrap(keccak256(abi.encode(mp)));
        require(IMorpho(StocksConfig.MORPHO).market(id).lastUpdate != 0, "ML: the market does not exist yet (07 3.4 step 1: seeder.create in a regular session)");
        Tx[] memory t = new Tx[](1);
        t[0] = _queueTx(address(lender), abi.encode(uint8(1), mp, uint256(tk.cap)));
        uint256 at = vm.getBlockTimestamp();
        _exec(t);
        _land(dir, string.concat("ML-", _s(tk.name)), string.concat("Morpho market approval: ", _s(tk.name)), address(lender));
        require(lender.indexOf(id) != 0, "simulated: market approved");
        _write(dir, string.concat("ML-", _s(tk.name)), at, string.concat("Morpho market approval: ", _s(tk.name)), string.concat(
            "Timelock.queue(MorphoLender, APPROVE, market ", vm.toString(Id.unwrap(id)), ", LLTV ", vm.toString(tk.lltv), ", cap ",
            vm.toString(uint256(tk.cap) / 1e18), " imdUSD). LLTV and cap are governance's. The Safe executes it 48 h later (file ML-<ticker>-X)."
        ), t);
    }

    function h4() external {
        string memory dir = _dir();
        address mig = _piece("Migrator");
        require(mig != address(0), "H4: no Migrator on this chain");
        require(_params().storedRisk(config().ilks[0].ilk).line != 0, "H4: C1 (core lines) has not applied");
        require(IHouseParams(_piece("house/Parameters")).storedRisk("SIMD").line != 0, "H4: HL (house lines) has not applied");
        require(
            keccak256(bytes(vm.envOr("LAUNCH_WEEK_OF_BORROWING", string("")))) == keccak256("yes"),
            "H4: the Migrator row opens after a week of open borrowing (07 O4): LAUNCH_WEEK_OF_BORROWING=yes"
        );
        MinterHub.NewSpoke[] memory rows = new MinterHub.NewSpoke[](1);
        rows[0] = MinterHub.NewSpoke(mig, config().launch.migratorCap, true, 0);
        _spokes(dir, "H4", "Hub row: the Migrator (small)", rows);
    }

    /// @dev Instant acts: no timelock to simulate. The file is refused where signing it would not open the product as meant.
    function fl() external {
        string memory dir = _dir();
        FixedLoans f = FixedLoans(_piece("FixedLoans"));
        require(address(f) != address(0), "FL: no FixedLoans in the plan");
        require(_hub().indexOf(address(f)) != 0, "FL: H2 (the FixedLoans hub row) has not applied");
        uint256 p = vm.envOr("LAUNCH_LEND_PRICE", uint256(0));
        require(p != 0 && p <= type(uint128).max, "FL: LAUNCH_LEND_PRICE=<0.4 x the trailing 30-day low of IMD, imdUSD per IMD, 18 decimals>");
        require(p <= f.lendPrice(), "FL: over the lend price in force (a raise is SET_LEND_PRICE, 48 h); pass min(current, 0.4 x low)");
        // The structure pass: the file is [lowerLendPrice(p), affirm(h)], h = the hash of (p, terms,
        // limits) read here. Only the Safe executes a queued SET_TERMS / SET_LIMITS, so nothing changes the numbers between
        // this build and the file unless the Safe itself executes one first: then the affirm reverts ConfigChanged and the
        // file with it (rebuild FL after the execute, or put the execute in front of a file built against the new numbers).
        // The FL gate (FlGate) and the one-call `lowerAndAffirm` existed for a stranger's apply in front: both are gone.
        Tx[] memory t = new Tx[](2);
        t[0] = Tx(address(f), abi.encodeCall(f.lowerLendPrice, (uint128(p))));
        t[1] = Tx(address(f), abi.encodeCall(f.affirm, (keccak256(abi.encode(uint128(p), f.terms(), f.limits())))));
        uint256 at = vm.getBlockTimestamp();
        _exec(t);
        require(f.lendPrice() == p && f.affirmedAt() == at && f.issuedSinceAffirm() == 0, "simulated: FL");
        require(f.paused() || f.openRoom() != 0, "simulated: nothing could be borrowed after FL (bucket, surge or hub room)");
        _write(dir, "FL", at, "Fixed loans: lend price and affirm", string.concat(
            "FixedLoans.lowerLendPrice(", vm.toString(p), " = imdUSD per IMD, 18 decimals) then affirm(configHash ",
            vm.toString(keccak256(abi.encode(uint128(p), f.terms(), f.limits()))),
            " = these numbers: if the Safe executes a queued SET_TERMS / SET_LIMITS before this file, the file reverts as a whole; rebuild it). Instant. New loans stay open ",
            vm.toString(uint256(f.limits().affirmEvery) / 1 days), " days; issuable now ", vm.toString(f.openRoom() / 1e18), " imdUSD."
        ), t);
    }

    // ---------------------------------------------------------------- helpers

    /// @dev 07 L8: the module is a spoke (H1 applied) and holds at least the seed minimum as liquid reserve.
    function _seeded() internal view {
        StableModule m = _module();
        require(address(m) != address(0) && _hub().indexOf(address(m)) != 0, "gate: H1 (the module's hub row) has not applied");
        require(liquidReserve() >= config().launch.seedMin, "gate: the stable module holds less than the seed minimum (seed it first)");
    }

    /// @notice The module's liquid reserve over every leg, in imdUSD units (1e18): Σ liquid x 10^(18 - decimals), where liquid =
    /// the idle balance (none while the issuer's freeze flag reads 1) + what the vault releases, capped at min(booked, assets())
    /// (the module's own `_snap`; its `liquid(stable)` view was removed for size in the wave-6 fixes).
    function liquidReserve() public view returns (uint256 sum) {
        StableModule m = _module();
        for (uint256 i; i < m.legCount(); ++i) {
            StableModule.Leg memory l = m.leg(i);
            if (m.legIndex(l.stable) != i + 1) continue; // a leg replaced by a relisting
            uint256 idle = IERC20(l.stable).balanceOf(address(m));
            if (l.freezeSelector != bytes4(0)) {
                (bool ok, bytes memory d) = l.stable.staticcall(abi.encodeWithSelector(l.freezeSelector, address(m)));
                if (ok && d.length >= 32 && abi.decode(d, (uint256)) == 1) idle = 0;
            }
            uint256 vl;
            if (l.booked != 0) {
                uint256 v = IYieldAdapter(l.adapter).assets();
                if (v > l.booked) v = l.booked;
                vl = IYieldAdapter(l.adapter).liquid();
                if (vl > v) vl = v;
            }
            sum += (idle + vl) * 10 ** l.exp;
        }
    }

    function _spokes(string memory dir, string memory n, string memory name, MinterHub.NewSpoke[] memory rows) internal {
        MinterHub h = _hub();
        for (uint256 i; i < rows.length; ++i) require(h.indexOf(rows[i].spoke) == 0, "already a spoke");
        require(_queuedKinds(address(h)) & (uint256(1) << h.ADD_SPOKE()) == 0, "a hub ADD_SPOKE is queued: execute or cancel it first");
        Tx[] memory t = new Tx[](1);
        t[0] = _queueTx(address(h), abi.encode(h.ADD_SPOKE(), rows));
        uint256 at = vm.getBlockTimestamp();
        _exec(t);
        _land(dir, n, name, address(h));
        string memory what;
        for (uint256 i; i < rows.length; ++i) {
            require(h.indexOf(rows[i].spoke) != 0 && h.room(rows[i].spoke) == rows[i].cap, "simulated: row");
            what = string.concat(what, i == 0 ? "" : "; ", vm.toString(rows[i].spoke), " cap ", vm.toString(uint256(rows[i].cap) / 1e18),
                rows[i].exotic ? " exotic" : " blue-chip", " reserve share ", vm.toString(uint256(rows[i].reserveShareBps)), " bps");
        }
        _write(dir, n, at, name, string.concat(
            "Timelock.queue(MinterHub, ADD_SPOKE, [", what, "]). All rows or none, re-validated at execute. The Safe executes it 48 h later (file ", n, "-X)."
        ), t);
    }

    function _exec(Tx[] memory t) internal {
        address safe = config().governor;
        for (uint256 i; i < t.length; ++i) {
            vm.prank(safe);
            (bool ok, bytes memory ret) = t[i].to.call(t[i].data);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    // ---------------------------------------------------------------- the Timelock (the structure pass)
    // A 48 h change is TWO Safe files: <n> queues it (Timelock.queue(target, payload)) and <n>-X executes it
    // (Timelock.execute(id)), from the ETA for 7 days. Nobody but the Safe can execute: the Safe picks the moment.

    function _timelockOf(address target) internal view returns (Timelock) {
        return Timelock(Governed(target).timelock());
    }

    function _queueTx(address target, bytes memory payload) internal view returns (Tx memory) {
        return Tx(address(_timelockOf(target)), abi.encodeCall(Timelock.queue, (target, payload)));
    }

    /// @dev Bit k set = a live operation of kind k (the payload's first word) is queued for `target`.
    function _queuedKinds(address target) internal view returns (uint256 bits) {
        Timelock tl = _timelockOf(target);
        uint256[] memory ids = tl.liveOf(target);
        for (uint256 i; i < ids.length; ++i) {
            (, bytes memory payload,,) = tl.operation(ids[i]);
            if (payload.length >= 32) {
                uint256 k = abi.decode(payload, (uint256));
                if (k < 256) bits |= uint256(1) << k;
            }
        }
    }

    /// @dev After the simulated queue (the newest operation): one second early is refused, a stranger is refused at the ETA,
    /// then the Safe executes; and the execute file <n>-X is written for that id.
    function _land(string memory dir, string memory n, string memory name, address target) internal returns (uint256 id) {
        Timelock tl = _timelockOf(target);
        id = tl.count();
        (address tg,, uint256 eta, bool live) = tl.operation(id);
        require(tg == target && live, "simulated: the queue did not land");
        Tx[] memory x = new Tx[](1);
        x[0] = Tx(address(tl), abi.encodeCall(Timelock.execute, (id)));
        address safe = config().governor;
        vm.warp(eta - 1);
        vm.prank(safe);
        (bool early,) = x[0].to.call(x[0].data);
        require(!early, "simulated: executed before the timelock");
        vm.warp(eta);
        vm.prank(address(0xdead));
        (bool stranger,) = x[0].to.call(x[0].data);
        require(!stranger, "simulated: a stranger executed");
        _exec(x);
        _write(dir, string.concat(n, "-X"), eta, string.concat(name, ": execute"), string.concat(
            "Timelock.execute(", vm.toString(id), "): lands the change file ", n, " queued. Only the Safe can; valid from the ETA for 7 days, then it must be queued again. ",
            "The id is the one file ", n, " gets if nothing else is queued on this Timelock before it: check its Queued event, and rebuild this file (x) if the id differs."
        ), x);
    }

    /// @notice An execute file for an operation ALREADY queued on chain (LAUNCH_OP_ID): simulated at its ETA (or now, if later).
    function x() external {
        string memory dir = _dir();
        uint256 id = vm.envUint("LAUNCH_OP_ID");
        Timelock tl = _timelockOf(address(_hub()));
        (address target, bytes memory payload, uint256 eta, bool live) = tl.operation(id);
        require(live, "x: no live operation with this id (executed, cancelled or expired)");
        if (vm.getBlockTimestamp() < eta) vm.warp(eta);
        Tx[] memory t = new Tx[](1);
        t[0] = Tx(address(tl), abi.encodeCall(Timelock.execute, (id)));
        _exec(t);
        _write(dir, string.concat("X-", vm.toString(id)), eta, string.concat("Execute queued change ", vm.toString(id)), string.concat(
            "Timelock.execute(", vm.toString(id), ") on ", vm.toString(target), ", payload ", vm.toString(payload),
            ". Only the Safe can; valid from the ETA for 7 days."
        ), t);
    }

    function _s(bytes32 b) internal pure returns (string memory) {
        uint256 n;
        while (n < 32 && b[n] != 0) ++n;
        bytes memory r = new bytes(n);
        for (uint256 i; i < n; ++i) r[i] = b[i];
        return string(r);
    }

    function _write(string memory dir, string memory n, uint256 notBefore, string memory name, string memory description, Tx[] memory t)
        internal
    {
        _writeFile(dir, n, notBefore, name, description, config().governor, t);
    }

    function _writeFile(
        string memory dir,
        string memory n,
        uint256 notBefore,
        string memory name,
        string memory description,
        address safe,
        Tx[] memory t
    ) internal virtual {
        string memory txs;
        for (uint256 i; i < t.length; ++i) {
            txs = string.concat(
                txs,
                i == 0 ? "" : ",",
                '{"to":"',
                vm.toString(t[i].to),
                '","value":"0","data":"',
                vm.toString(t[i].data),
                '","contractMethod":null,"contractInputsValues":null}'
            );
        }
        string memory date = _date(notBefore);
        string memory json = string.concat(
            '{"version":"1.0","chainId":"',
            vm.toString(block.chainid),
            '","createdAt":',
            vm.toString(vm.unixTime()),
            ',"meta":{"name":"',
            name,
            '","description":"',
            string.concat(description, " Earliest: ", date, " (unix ", vm.toString(notBefore), "). Simulated from the Safe in order."),
            '","txBuilderVersion":"1.18.0","createdFromSafeAddress":"',
            vm.toString(safe),
            '","createdFromOwnerAddress":""},"transactions":[',
            txs,
            "]}"
        );
        string memory path = string.concat(dir, "/", n, "-", date, ".json");
        vm.writeFile(path, json);
        console2.log(string.concat("  wrote ", path, "  ", name));
    }

    /// @dev YYYY-MM-DD (UTC) from a unix time (Hinnant's days-to-civil).
    function _date(uint256 ts) internal pure returns (string memory) {
        int256 z = int256(ts / 1 days) + 719468;
        int256 era = z / 146097;
        int256 doe = z - era * 146097;
        int256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        int256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        int256 mp = (5 * doy + 2) / 153;
        int256 day = doy - (153 * mp + 2) / 5 + 1;
        int256 month = mp < 10 ? mp + 3 : mp - 9;
        int256 year = yoe + era * 400 + (month <= 2 ? int256(1) : int256(0));
        return string.concat(vm.toString(uint256(year)), "-", _two(uint256(month)), "-", _two(uint256(day)));
    }

    function _two(uint256 v) internal pure returns (string memory) {
        return v < 10 ? string.concat("0", vm.toString(v)) : vm.toString(v);
    }
}

contract SafeBatchEth is SafeBatch, EthEntry {}

contract SafeBatchRobinhood is SafeBatch, RobinhoodEntry {}

contract SafeBatchBaseChain is SafeBatch, BaseChainEntry {}
