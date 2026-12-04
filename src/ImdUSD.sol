// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ERC20FlashMint} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20FlashMint.sol";
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice imdUSD (v2). Minted only by its Ledger, the minter hub and one bridge.
/// @dev No owner, upgrade, pause, blocklist or rescue. Three minters, each fixed once; nothing can add, replace or remove
/// one (day 1):
///  - `ledger` and `hub` are wired once by the deployer, in the deploy transaction sequence, and the
///    wirer has no other power (v1's deferred `setVault` pattern).
///  - `bridge` is set once by `bridgeSetter` (the timelocked Parameters contract, so adding a bridge
///    minter is public for 48h first). It is meant for LayerZero's `MintBurnOFTAdapter`,
///    which calls `mint`/`burn` with the `IMintableBurnable` signatures below; rate limits and peers live
///    in the adapter, so this token stays the same on every chain.
///  - `hub` is the MinterHub (src/hub/MinterHub.sol): it mints only for a spoke with a row in it, inside that row's cap and
///    the hub's totals; every spoke (the stable module, the IMD house, the v1 Migrator, ...) arrives there by a 48 h
///    proposal. It took the slot of the peg keeper; the Migrator is no longer a minter of its own.
/// Payments: EIP-2612 permit, EIP-3009 transfer/receive-with-authorization (x402 facilitators settle
/// these gaslessly; the `bytes` overloads accept ERC-1271 signers), ERC-3156 flash mint at zero fee up
/// to `flashCap` IN FLIGHT AT ANY MOMENT: loans in flight are counted in transient storage (`flashOutstanding`), so
/// nested loans share the cap (review T1); a loan repaid frees its room, so sequential loans in one transaction each
/// get the full cap (audit wave 1: this said "per transaction"). `circulating()` is the supply before the transaction's
/// first mint or burn, for every rule that nothing earlier in the same transaction may move.
/// @dev What `checkBridge` reads from a candidate bridge (ImdBridge's public views) and from this chain's Parameters / Ledger.
interface IBridgeWiring {
    function token() external view returns (address);
    function endpoint() external view returns (address);
    function governor() external view returns (address);
    function treasury() external view returns (address);
}

contract ImdUSD is ERC20, ERC20Permit, ERC20FlashMint {
    /// @notice The address allowed to call `wire` exactly once.
    address public immutable wirer;
    /// @notice Most imdUSD flash-minted and not yet repaid at any moment of a transaction.
    uint256 public immutable flashCap;
    /// @notice This chain's LayerZero EndpointV2: the only endpoint a bridge minter may use (`checkBridge`). Given by the deploy
    /// config, so the token knows no chain by number. Zero = this token can NEVER have a bridge (offline tests; the deploy
    /// plan refuses it: StageCore `BadEndpoint`).
    address public immutable lzEndpoint;
    /// @dev Transient slot holding the flash loans in flight: keccak256("imdusd.flashOutstanding").
    uint256 private constant FLASH_SLOT = 0x43bba977711567fa248257e733d781f48e8e6b2665846d63f26d68e91b5ab029;
    /// @dev Transient slot holding `totalSupply() + 1` before the transaction's first mint or burn (0: none yet):
    /// keccak256("imdusd.supplyAtTxStart").
    uint256 private constant TX_SUPPLY_SLOT = 0x654c867b2e0cd8bac45bebbff143cd6989a37592126a64fcb154d5200677e52f;

    address public ledger;
    address public bridge;
    /// @notice The minter hub: mints for its spokes inside their caps, burns only what its caller holds.
    address public hub;
    /// @notice The redemption fee base's window (audit wave 3): `feeBase` is at most the lowest supply in the current and the
    /// previous FEE_BASE_WINDOW bucket, so debt counts in a redemption's fee only once it has stood for 1-2 hours.
    uint256 public constant FEE_BASE_WINDOW = 1 hours;
    /// @dev bucket (32 bits, timestamp / FEE_BASE_WINDOW) | 1 + the lowest supply standing at the START of a transaction that
    /// minted or burned in that bucket (112) | the same for the bucket before it (112). Written only by a transaction's first
    /// mint or burn (the fee-base rule: a dip inside one transaction leaves no trace; a supply added inside the bucket never raises
    /// the record).
    uint256 private _lows;
    /// @notice The address allowed to call `setBridge` exactly once (wired: Parameters).
    address public bridgeSetter;

    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant CANCEL_AUTHORIZATION_TYPEHASH =
        keccak256("CancelAuthorization(address authorizer,bytes32 nonce)");

    /// @notice EIP-3009: whether `nonce` of `authorizer` has been used or cancelled.
    mapping(address authorizer => mapping(bytes32 nonce => bool)) public authorizationState;

    error Unauthorized();
    error AlreadySet();
    error InvalidMinter();
    error AuthorizationNotYetValid();
    error AuthorizationExpired();
    error AuthorizationAlreadyUsed();
    error InvalidSignature();

    event Wired(address ledger, address hub);
    event BridgeSet(address bridge);
    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);
    event AuthorizationCanceled(address indexed authorizer, bytes32 indexed nonce);

    constructor(address wirer_, uint256 flashCap_, address lzEndpoint_) ERC20("imdUSD", "imdUSD") ERC20Permit("imdUSD") {
        if (wirer_ == address(0) || (lzEndpoint_ != address(0) && lzEndpoint_.code.length == 0)) revert InvalidMinter();
        wirer = wirer_;
        flashCap = flashCap_;
        lzEndpoint = lzEndpoint_;
    }

    // ---------------------------------------------------------------- minters

    function wire(address ledger_, address hub_, address bridgeSetter_) external {
        if (msg.sender != wirer) revert Unauthorized();
        if (ledger != address(0)) revert AlreadySet();
        if (ledger_.code.length == 0 || hub_.code.length == 0 || bridgeSetter_.code.length == 0) {
            revert InvalidMinter();
        }
        ledger = ledger_;
        hub = hub_;
        bridgeSetter = bridgeSetter_;
        emit Wired(ledger_, hub_);
    }

    /// @notice The bridge already set (0 if none), after checking that `b` is wired to THIS chain (fixed before audit wave 5): its
    /// `token()` is this imdUSD, its `governor()` the governor of Parameters (the Safe), its `treasury()` the Ledger's
    /// Treasury, and its `endpoint()` this chain's LayerZero EndpointV2 (`lzEndpoint`, fixed at deploy; zero refuses every
    /// bridge). Reverts `InvalidMinter` otherwise, or if a view is missing. Parameters calls it at SET_BRIDGE's propose and
    /// `setBridge` at apply. It reads the candidate's own views: a contract written to report this wiring passes, so a
    /// bridge that is not ImdBridge's code is still caught only by reading it in the 48 h before SET_BRIDGE applies.
    function checkBridge(address b) public view returns (address) {
        if (b.code.length == 0) revert InvalidMinter();
        IBridgeWiring w = IBridgeWiring(b);
        if (
            lzEndpoint == address(0) || w.endpoint() != lzEndpoint || w.token() != address(this)
                || w.governor() != IBridgeWiring(bridgeSetter).governor() || w.treasury() != IBridgeWiring(ledger).treasury()
        ) revert InvalidMinter();
        return bridge;
    }

    function setBridge(address bridge_) external {
        if (msg.sender != bridgeSetter) revert Unauthorized();
        if (checkBridge(bridge_) != address(0)) revert AlreadySet();
        bridge = bridge_;
        emit BridgeSet(bridge_);
    }

    function isMinter(address account) public view returns (bool) {
        return account != address(0)
            && (account == ledger || account == bridge || account == hub);
    }

    /// @notice Mint, by a minter. Returns true for LayerZero's `IMintableBurnable`.
    function mint(address to, uint256 amount) external returns (bool) {
        if (!isMinter(msg.sender)) revert Unauthorized();
        _mint(to, amount);
        return true;
    }

    /// @notice Burn from `from` without an allowance, by a minter (each minter only burns on an action
    /// `from` initiated through it, as v1's vault does, with one exception: the Ledger burns a Backstop sleeve's
    /// imdUSD as the standing bid's payment in a liquidation anyone may call, within the room the sleeve opened for
    /// that bid; the hub burns only its caller's balance or its own reserve). Returns true for `IMintableBurnable`.
    function burn(address from, uint256 amount) external returns (bool) {
        if (!isMinter(msg.sender)) revert Unauthorized();
        _burn(from, amount);
        return true;
    }

    // ---------------------------------------------------------------- flash mint

    /// @notice What may still be flash-minted in this transaction: the cap less the loans in flight.
    function maxFlashLoan(address token) public view override returns (uint256) {
        if (token != address(this)) return 0;
        uint256 inFlight = flashOutstanding();
        uint256 room = flashCap > inFlight ? flashCap - inFlight : 0;
        uint256 headroom = type(uint256).max - totalSupply();
        return room < headroom ? room : headroom;
    }

    /// @notice imdUSD flash-minted and not yet repaid in this transaction (zero between transactions).
    function flashOutstanding() public view returns (uint256 out) {
        assembly ("memory-safe") {
            out := tload(FLASH_SLOT)
        }
    }

    /// @notice The supply as it stood before this transaction's first mint or burn, so nothing done earlier in the same
    /// transaction moves it. The savings uptake divides by it; the Redeemer's fee ramp and base-rate rise and the unbacked
    /// brake divide by `feeBase()`, which is at most this. Equals `totalSupply()` outside a transaction that has minted or
    /// burned.
    /// History: it was the supply less flash loans in flight (review T1), then held at the outermost loan's start (audit
    /// wave 1, panel 2: a minter burn of flash-minted imdUSD under-read it). Audit wave 2 (medium): real debt borrowed earlier in
    /// the transaction and repaid before its end still raised it, diluting a redemption's fee and base-rate rise (a 9,000
    /// redemption on a 90,000 supply paid 3% instead of 5% behind 90,000 of same-transaction debt).
    function circulating() public view returns (uint256) {
        uint256 start;
        assembly ("memory-safe") {
            start := tload(TX_SUPPLY_SLOT)
        }
        return start == 0 ? totalSupply() : start - 1;
    }

    /// @notice What the Redeemer's fee ramp and base-rate rise and the Ledger's unbacked brake divide by: min(`circulating()`,
    /// the lowest supply standing at the START of any transaction that minted or burned in the current or the previous
    /// FEE_BASE_WINDOW bucket, and the supply standing at the current bucket's start).
    /// Properties:
    /// - (audit wave 3, medium; wave-6 J3; a review before wave 7) supply minted inside the current bucket never counts here before it
    ///   has stood across a bucket boundary (1-2 h), in any order: a mint before a fall, or one that REFILLS a fall inside the
    ///   bucket (a stable-module mint after a crash's exits and liquidation burns), is held at the lowest transaction-start
    ///   supply the bucket saw. So borrow / redeem / repay in three transactions of one block cannot dilute a redemption's fee,
    ///   and a mint cannot lift the core brake by refilling a fall.
    /// - A fall counts from the next transaction: `circulating()` is the supply at this transaction's start, so inside the
    ///   transaction that burns the base is still its start supply.
    /// - (a review before wave 7) a burn and re-mint INSIDE ONE transaction (a refinance, a stable-module redeem then mint)
    ///   leaves no trace: only the supply at the transaction's start is recorded.
    /// Residual (claim, the fee-base rule): a round trip split over TWO transactions (burn in tx1, re-mint in tx2, bundleable in one
    /// block) is a fall that stood at tx2's start, so it lowers this figure (brakes sooner, raises redemption fees) for the
    /// rest of that bucket and the next (1-2 h). It costs the griefer one upfront fee (a repay is free) or the stable module's
    /// exit and mint fees, and the capital; through the three FEE-FREE routes (wave-7 panel 1 judge L3, L4; goal audit BFB-1)
    /// it costs gas only: the Migrator (`toV1` then `toV2`, up to `Migrator.outstanding`), the bridge (`send` then a claim or
    /// an inbound delivery, up to a path's limits, while the path's `feeBps` is 0) and the Morpho lender's allocator
    /// (`MorphoLender.withdraw` burns, `supply` mints: up to the lender's principal and each market's idle liquidity, at most
    /// its hub row cap; the allocator is our keeper key, which never cycles it: the operator runbook, not public). Each lowers this figure (brakes
    /// sooner, redemption fees higher) for 1-2 h and never raises it. Safety over liveness: no rule built only from supply history tells "one holder
    /// burns and re-mints" from "the market burns and a stranger mints".
    /// Bound, not a guarantee: debt held through the window is indistinguishable from any other debt, so the cost of a
    /// dilution is its upfront fee (7 days at the type's average rate) plus holding it 1-2 h across blocks with its price
    /// risk.
    /// LAUNCH (a review before wave 7, kept): the chain's first mint or burn ever (no genesis mint) stores NO record,
    /// so until two buckets after it (the first 1-2 h of a chain's launch) this is `circulating()` and a fresh mint counts at
    /// once: the redemption fee is not pinned at its cap while the chain opens.
    /// A LATER ZERO IS A RECORD (goal audit BFB-2): every other low is stored as supply + 1, so a supply of 0 standing at a
    /// transaction's start after launch (every unit has left a spoke chain) is kept like any other low: a mint after it
    /// counts here only once it has stood across a bucket boundary, and until then this reads 0 (the brake allows no unbacked
    /// supply, a redemption pays the capped fee). It used to read as no record, so the launch window reopened every time.
    function feeBase() external view returns (uint256) {
        uint256 c = circulating();
        uint256 rec = _lows;
        uint256 b = block.timestamp / FEE_BASE_WINDOW;
        uint256 rb = rec >> 224;
        uint256 m; // 1 + the lowest supply; 0 = no record
        if (rb == b) m = Math.min((rec >> 112) & LOW_MASK, rec & LOW_MASK);
        else if (rb + 1 == b) m = Math.min((rec >> 112) & LOW_MASK, totalSupply() + 1);
        else m = totalSupply() + 1;
        return m == 0 || m - 1 > c ? c : m - 1;
    }

    uint256 private constant LOW_MASK = (1 << 112) - 1;

    /// @dev Record the supply before the transaction's first mint or burn (`circulating`), and the bucket starts (`feeBase`).
    /// Flash mints are mints.
    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) {
            uint256 pre = totalSupply();
            uint256 start;
            assembly ("memory-safe") {
                start := tload(TX_SUPPLY_SLOT)
            }
            if (start == 0) {
                uint256 mark = pre + 1;
                assembly ("memory-safe") {
                    tstore(TX_SUPPLY_SLOT, mark)
                }
                _noteStart(pre);
            }
        }
        super._update(from, to, value);
    }

    /// @dev Called once per transaction, at its first mint or burn, with the supply standing at the transaction's start. Keeps
    /// the bucket's MINIMUM of those (the fee-base rule): a fall is seen by the next transaction that mints or burns, a supply added
    /// later in the bucket never raises the record. Between mints and burns the supply is constant, so the first record of a
    /// bucket is the supply that stood at its start. The bucket before is the old record when adjacent, else `pre` too (the
    /// supply was constant through it).
    function _noteStart(uint256 pre) private {
        uint256 rec = _lows;
        uint256 b = block.timestamp / FEE_BASE_WINDOW;
        uint256 rb = rec >> 224;
        // supply + 1 (BFB-2); 0 = no record, written only while nothing was ever recorded and the start supply is 0 (the
        // chain's first mint ever: the launch window, R1c)
        uint256 at = rec == 0 && pre == 0 ? 0 : Math.min(pre, LOW_MASK - 1) + 1;
        if (rb == b && rec != 0) {
            if (at < ((rec >> 112) & LOW_MASK)) _lows = (rec & ~(LOW_MASK << 112)) | (at << 112);
            return;
        }
        uint256 prev = rb + 1 == b && rec != 0 ? (rec >> 112) & LOW_MASK : at;
        _lows = (b << 224) | (at << 112) | prev;
    }

    /// @dev OpenZeppelin's `flashLoan` with the in-flight counter around the callback. `maxFlashLoan` already subtracts
    /// the loans in flight, so the cap bounds the transaction, not one call; the counter is restored (not zeroed) on the
    /// way out so nested loans unwind correctly, and the transaction's end clears the transient slot regardless.
    function flashLoan(IERC3156FlashBorrower receiver, address token, uint256 value, bytes calldata data)
        public
        override
        returns (bool)
    {
        uint256 maxLoan = maxFlashLoan(token);
        if (value > maxLoan) revert ERC3156ExceededMaxLoan(maxLoan);
        uint256 before = flashOutstanding();
        _setFlashOutstanding(before + value);
        uint256 fee = flashFee(token, value);
        _mint(address(receiver), value);
        if (receiver.onFlashLoan(_msgSender(), token, value, fee, data) != keccak256("ERC3156FlashBorrower.onFlashLoan")) {
            revert ERC3156InvalidReceiver(address(receiver));
        }
        _spendAllowance(address(receiver), address(this), value + fee);
        _burn(address(receiver), value + fee); // fee is 0 and there is no fee receiver
        _setFlashOutstanding(before);
        return true;
    }

    function _setFlashOutstanding(uint256 out) private {
        assembly ("memory-safe") {
            tstore(FLASH_SLOT, out)
        }
    }

    function _flashFee(address, uint256) internal pure override returns (uint256) {
        return 0;
    }

    // ---------------------------------------------------------------- EIP-3009

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        transferWithAuthorization(from, to, value, validAfter, validBefore, nonce, abi.encodePacked(r, s, v));
    }

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes memory signature
    ) public {
        _useAuthorization(
            TRANSFER_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce, signature
        );
        _transfer(from, to, value);
    }

    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        receiveWithAuthorization(from, to, value, validAfter, validBefore, nonce, abi.encodePacked(r, s, v));
    }

    /// @notice Like transferWithAuthorization, but only the payee may submit it, so a watcher of the
    /// mempool cannot front-run the payee's own call with the same authorization.
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes memory signature
    ) public {
        if (msg.sender != to) revert Unauthorized();
        _useAuthorization(
            RECEIVE_WITH_AUTHORIZATION_TYPEHASH, from, to, value, validAfter, validBefore, nonce, signature
        );
        _transfer(from, to, value);
    }

    function cancelAuthorization(address authorizer, bytes32 nonce, uint8 v, bytes32 r, bytes32 s) external {
        cancelAuthorization(authorizer, nonce, abi.encodePacked(r, s, v));
    }

    function cancelAuthorization(address authorizer, bytes32 nonce, bytes memory signature) public {
        if (authorizationState[authorizer][nonce]) revert AuthorizationAlreadyUsed();
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(CANCEL_AUTHORIZATION_TYPEHASH, authorizer, nonce)));
        if (!SignatureChecker.isValidSignatureNow(authorizer, digest, signature)) revert InvalidSignature();
        authorizationState[authorizer][nonce] = true;
        emit AuthorizationCanceled(authorizer, nonce);
    }

    function _useAuthorization(
        bytes32 typehash,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes memory signature
    ) private {
        if (block.timestamp <= validAfter) revert AuthorizationNotYetValid();
        if (block.timestamp >= validBefore) revert AuthorizationExpired();
        if (authorizationState[from][nonce]) revert AuthorizationAlreadyUsed();
        bytes32 digest =
            _hashTypedDataV4(keccak256(abi.encode(typehash, from, to, value, validAfter, validBefore, nonce)));
        if (!SignatureChecker.isValidSignatureNow(from, digest, signature)) revert InvalidSignature();
        authorizationState[from][nonce] = true;
        emit AuthorizationUsed(from, nonce);
    }
}
