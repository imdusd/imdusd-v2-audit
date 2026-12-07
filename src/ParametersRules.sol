// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import "./ParametersBase.sol";

/// @notice Parameters' per-kind validation and application (EIP-170 split; the LedgerSettlement pattern). Deployed
/// on its own before Parameters (audit wave 3), which takes its address; run ONLY by delegatecall, on the caller's storage; a
/// direct call is refused.
/// @dev Parameters' own BATCH dry run (audit wave 2), reached by a self-call: this module runs in Parameters' context.
interface IBatchCheck {
    function checkBatch(bytes[] calldata items) external;
}

interface ILedgerAccrue {
    function accrue(bytes32 ilk) external;
}

contract ParametersRules is ParametersBase {
    address private immutable self;
    uint256 internal constant SLEEVE_MAX_TOKENS = 10; // Backstop.MAX_TOKENS
    uint256 internal constant SLEEVE_MAX_ILKS = 12; // Backstop.MAX_ILKS

    error NotDelegated();

    constructor(address governor_) ParametersBase(governor_, address(1)) {
        self = address(this);
    }

    function validateKind(bytes memory payload) external {
        if (address(this) == self) revert NotDelegated();
        _validate(payload);
    }

    function applyKind(bytes memory payload) external {
        if (address(this) == self) revert NotDelegated();
        _apply(payload);
    }

    function _validate(bytes memory payload) internal override {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == SET_RISK) {
            (, bytes32 ilk, Risk memory r) = abi.decode(payload, (uint8, bytes32, Risk));
            if (!exists(ilk)) revert UnknownIlk();
            _checkRisk(_config[ilk], r);
            // A dust raise at most doubles the dust in force (or reaches DUST_STEP); re-checked at apply.
            uint256 od = _risk[ilk].dust;
            if (r.dust > od && r.dust > 2 * od && r.dust > DUST_STEP) revert OutOfBounds();
        } else if (kind == ADD_ILK) {
            (, bytes32 ilk, Config memory c, Risk memory r) = abi.decode(payload, (uint8, bytes32, Config, Risk));
            _checkIlk(ilk, c, r);
        } else if (kind == SET_BRIDGE) {
            (, address minter) = abi.decode(payload, (uint8, address));
            // Audit wave 1: ImdUSD names the bridge once (AlreadySet), so a second proposal could never apply. Wave-5 pre-fix
            // audit wave 5: a bridge must be an ImdBridge wired to this chain (ImdUSD.checkBridge reverts otherwise, here and at apply).
            if (minter.code.length == 0 || IBridgeSettable(token).checkBridge(minter) != address(0)) revert BadConfig();
        } else if (kind == SET_SAVINGS_SHARE) {
            (, uint64 share) = abi.decode(payload, (uint8, uint64));
            if (savings == address(0) || share > MAX_SAVINGS_SHARE) revert OutOfBounds();
            // Re-checked at apply (Governed validates again), against the share then in force.
            uint256 cur = savingsShare;
            if (share > cur + MAX_SAVINGS_STEP || share + MAX_SAVINGS_STEP < cur) revert OutOfBounds();
        } else if (kind == SET_UNBACKED_BRAKE) {
            (, uint64 brake) = abi.decode(payload, (uint8, uint64));
            if (brake > MAX_UNBACKED_BRAKE) revert OutOfBounds();
        } else if (kind == SET_EXOTIC_MARGIN) {
            (, uint256 margin) = abi.decode(payload, (uint8, uint256));
            if (margin > MAX_EXOTIC_MARGIN) revert OutOfBounds();
        } else if (kind == SET_TARGET) {
            (, bytes32 ilk, uint64 buffer) = abi.decode(payload, (uint8, bytes32, uint64));
            if (!exists(ilk)) revert UnknownIlk();
            if (buffer > MAX_TARGET_BUFFER) revert OutOfBounds();
        } else if (kind == ADD_SLEEVE_ILK) {
            (, bytes32 ilk) = abi.decode(payload, (uint8, bytes32));
            if (!exists(ilk)) revert UnknownIlk();
            Config memory c = _config[ilk];
            address sleeve = blueBackstop;
            if (sleeve == address(0)) revert BadConfig();
            (address listed,, bool on) = ISleeve(sleeve).ilks(ilk);
            if (listed != address(0) && (on || listed != c.token)) revert BadConfig(); // a disabled type may be re-listed
            // refuse at propose (and again at apply) what the apply would fail on or harm with: a NEW token in a
            // sleeve already holding MAX_TOKENS, a NEW type in a sleeve already listing MAX_ILKS, and a token the sleeve's
            // oracle maps to another type. The limits are Backstop's
            // constants, written out to save code size (a test pins them to Backstop.MAX_TOKENS / MAX_ILKS).
            if (!ISleeve(sleeve).isToken(c.token) && ISleeve(sleeve).tokenCount() >= SLEEVE_MAX_TOKENS) revert OutOfBounds();
            if (listed == address(0) && ISleeve(sleeve).ilkCount() >= SLEEVE_MAX_ILKS) revert OutOfBounds();
            bytes32 mapped = ISleeveOracle(ISleeve(sleeve).oracle()).ilkOf(c.token);
            if (mapped != bytes32(0) && mapped != ilk) revert BadConfig();
        } else if (kind == RETIRE_SLEEVE_TOKEN) {
            // Wave-6 hub J4: the tuple `_apply` decodes, so a short payload is refused here (alone and inside a BATCH).
            (, address t,) = abi.decode(payload, (uint8, address, bool));
            address sleeve = blueBackstop;
            if (sleeve == address(0) || !ISleeve(sleeve).isToken(t)) revert BadConfig();
        } else if (kind == SET_CAP) {
            // A raise of an existing ceiling, at most to max(2 x the one in force, the live low), re-checked at
            // apply against the cap and the low then. Setting a first ceiling or lowering one is `lowerCap`.
            (, bytes32 ilk, uint256 cap_) = abi.decode(payload, (uint8, bytes32, uint256));
            uint256 cur = cap[ilk];
            if (!exists(ilk)) revert UnknownIlk();
            if (cur == 0 || cap_ <= cur || (cap_ > 2 * cur && cap_ > _liveLow(ilk))) revert OutOfBounds();
            // FR2-1: a new raise proposed = the Safe has seen the cap standing; the pre-raise record goes (at apply the
            // apply below writes it again, so this clear only bites at propose).
            delete capBeforeRaise[ilk];
        } else if (kind == BATCH) {
            (, bytes[] memory items) = abi.decode(payload, (uint8, bytes[]));
            if (items.length == 0 || items.length > MAX_BATCH) revert OutOfBounds();
            for (uint256 i; i < items.length; ++i) {
                if (abi.decode(items[i], (uint8)) == BATCH) revert UnknownKind();
                _validate(items[i]);
            }
            // Each item above was checked against the state BEFORE the batch; apply re-checks item i after items 0..i-1
            // (audit wave 2, low): `Parameters.checkBatch` dry-runs it in order and refuses an item broken by an earlier one.
            IBatchCheck(address(this)).checkBatch(items);
        } else if (kind == OPEN_NOTE_SERIES) {
            (, uint64 tenor, uint32 discountBps, uint128 cap) = abi.decode(payload, (uint8, uint64, uint32, uint128));
            if (notes == address(0)) revert BadConfig();
            if (tenor != 30 days && tenor != 90 days && tenor != 180 days) revert OutOfBounds();
            if (discountBps == 0 || discountBps > MAX_NOTE_DISCOUNT_BPS || cap == 0) revert OutOfBounds();
        } else if (kind == SET_CHAIN_LINE) {
            (, uint256 line) = abi.decode(payload, (uint8, uint256));
            if (!chainCapped || line > MAX_CHAIN_LINE) revert OutOfBounds();
        } else {
            revert UnknownKind();
        }
    }
    /// @dev When a new liquidation-risk version `n` binds. It binds NOW only if, per field (every
    /// field of LiqRisk, `_harsher`), it is no harsher than the version in force (the newest whose bindAt has passed) AND
    /// every pending version after it. Otherwise it binds at max(now + RISK_GRACE, the latest pending bindAt), so bindAt never
    /// decreases and a softening cannot jump ahead of a pending raise. Each pending version the new one is no harsher than is
    /// postponed to the same bindAt (old positions then go straight from the version in force to the new one, never through
    /// the superseded harsher one; a postponement only delays a stricter rule).
    function _bindAt(bytes32 ilk, LiqRisk memory n) private returns (uint256 at) {
        LiqRisk[] storage vs = _versions[ilk];
        uint256 i = vs.length;
        uint256 first = i; // the oldest pending version
        bool harsher;
        at = block.timestamp;
        while (i > 0) {
            LiqRisk storage v = vs[--i];
            if (_harsher(n, v)) harsher = true;
            if (v.bindAt <= block.timestamp) break; // the version in force: compared, then stop
            first = i;
            if (v.bindAt > at) at = v.bindAt;
        }
        if (!harsher) return block.timestamp;
        if (at < block.timestamp + RISK_GRACE) at = block.timestamp + RISK_GRACE;
        for (i = first; i < vs.length; ++i) {
            LiqRisk storage v = vs[i];
            if (!_harsher(n, v)) {
                v.bindAt = uint64(at);
                emit RiskVersioned(ilk, i, v.mat, v.chop, at);
            }
        }
    }

    /// @dev Whether `n` is harsher than `v` for an open position in any field a liquidation reads (goal audit GLP-1/2/3): a
    /// higher mat (a higher bar), chop (a larger penalty), skew (agreeing legs set `low` to the lower one), yieldFee (less
    /// harvest credit before health is measured) or dust (more full closes), or a buffer that takes more (0 = close in full is
    /// the most; otherwise the larger buffer).
    function _harsher(LiqRisk memory n, LiqRisk storage v) private view returns (bool) {
        uint256 vb = v.buffer;
        return n.mat > v.mat || n.chop > v.chop || n.skew > v.skew || n.yieldFee > v.yieldFee || n.dust > v.dust
            || (vb != 0 && (n.buffer == 0 || n.buffer > vb));
    }

    /// @dev Push a new version of `ilk`'s liquidation risk if `n` differs from the newest in any field (the newest always
    /// carries the stored Risk and targetBuffer).
    function _version(bytes32 ilk, LiqRisk memory n) private {
        LiqRisk storage v = _versions[ilk][_versions[ilk].length - 1];
        if (
            n.mat != v.mat || n.chop != v.chop || n.skew != v.skew || n.yieldFee != v.yieldFee || n.buffer != v.buffer
                || n.dust != v.dust
        ) {
            n.bindAt = uint64(_bindAt(ilk, n));
            _pushVersion(ilk, n);
        }
    }

    /// @dev Settle every type's interest at the split in force before a change to the split lands (goal audit: the applier
    /// must not pick which side of a SET_SAVINGS_SHARE the interest since the last accrual falls on).
    function _accrueAll() private {
        uint256 n = ilks.length;
        for (uint256 i; i < n; ++i) ILedgerAccrue(ledger).accrue(ilks[i]);
    }

    function _apply(bytes memory payload) internal override {
        uint8 kind = abi.decode(payload, (uint8));
        if (kind == SET_RISK) {
            (, bytes32 ilk, Risk memory r) = abi.decode(payload, (uint8, bytes32, Risk));
            _version(ilk, _liqOf(ilk, r, 0));
            _risk[ilk] = r;
            emit RiskSet(ilk, r);
        } else if (kind == ADD_ILK) {
            (, bytes32 ilk, Config memory c, Risk memory r) = abi.decode(payload, (uint8, bytes32, Config, Risk));
            _addIlk(ilk, c, r);
        } else if (kind == SET_SAVINGS_SHARE) {
            (, uint64 share) = abi.decode(payload, (uint8, uint64));
            _accrueAll();
            savingsShare = share;
            emit SavingsSet(savings, share);
        } else if (kind == SET_BRIDGE) {
            (, address bridge) = abi.decode(payload, (uint8, address));
            IBridgeSettable(token).setBridge(bridge);
        } else if (kind == SET_UNBACKED_BRAKE) {
            (, uint64 brake) = abi.decode(payload, (uint8, uint64));
            unbackedBrake = brake;
            emit UnbackedBrakeSet(brake);
        } else if (kind == SET_EXOTIC_MARGIN) {
            (, uint256 margin) = abi.decode(payload, (uint8, uint256));
            exoticMargin = margin;
            emit ExoticMarginSet(margin);
        } else if (kind == SET_CAP) {
            (, bytes32 ilk, uint256 cap_) = abi.decode(payload, (uint8, bytes32, uint256));
            capBeforeRaise[ilk] = cap[ilk]; // goal-2 M1 / FR2-1: the cap standing before THIS raise (non-zero: a raise)
            _setCap(ilk, cap_);
        } else if (kind == SET_TARGET) {
            (, bytes32 ilk, uint64 buffer) = abi.decode(payload, (uint8, bytes32, uint64));
            targetBuffer[ilk] = buffer;
            _version(ilk, _liqOf(ilk, _risk[ilk], 0)); // GLP-3: a liquidation-size change is versioned like mat and chop
            emit TargetSet(ilk, buffer);
        } else if (kind == ADD_SLEEVE_ILK) {
            (, bytes32 ilk) = abi.decode(payload, (uint8, bytes32));
            address sleeve = blueBackstop;
            address token = _config[ilk].token;
            ISleeveOracle o = ISleeveOracle(ISleeve(sleeve).oracle());
            // A token already mapped to this type stays mapped (a mapping to another type is refused in _validate).
            if (o.ilkOf(token) == bytes32(0)) o.setIlk(token, ilk);
            ISleeve(sleeve).addIlk(ilk, token);
            emit SleeveIlkAdded(ilk);
        } else if (kind == RETIRE_SLEEVE_TOKEN) {
            (, address t, bool on) = abi.decode(payload, (uint8, address, bool));
            ISleeve(blueBackstop).retire(t, on);
        } else if (kind == BATCH) {
            (, bytes[] memory items) = abi.decode(payload, (uint8, bytes[]));
            for (uint256 i; i < items.length; ++i) {
                _validate(items[i]);
                _apply(items[i]);
            }
        } else if (kind == OPEN_NOTE_SERIES) {
            (, uint64 tenor, uint32 discountBps, uint128 cap) = abi.decode(payload, (uint8, uint64, uint32, uint128));
            uint256 id = INoteSeries(notes).open(tenor, discountBps, cap);
            emit NoteSeriesOpened(id, tenor, discountBps, cap);
        } else if (kind == SET_CHAIN_LINE) {
            (, uint256 line) = abi.decode(payload, (uint8, uint256));
            chainLine = uint128(line);
            emit ChainLineSet(line);
        }
    }
}
