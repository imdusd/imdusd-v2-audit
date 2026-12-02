import os, subprocess, sys, re
# The checkout this script sits in. Run it in a worktree no other build uses.
R=os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..') + '/'
M=[
 ("B1/B2 interest minted through the hub", 'src/house/LedgerBase.sol', "        bookedTreasury += amount - toEdge;\n    }", "        bookedTreasury += amount - toEdge;\n        _hub().mint(treasury, amount - toEdge);\n    }"),
 ("B2 the upfront fee minted with the borrow", 'src/house/Ledger.sol', "_hub().mint(to, amount); //", "_hub().mint(to, amount + 1); //"),
 ("B3 an exit path calls hub.mint(…, 0)", 'src/house/LedgerBase.sol', "        if (amount == 0) return;\n        IERC20(address(token)).safeTransferFrom(from, address(this), amount);", "        if (amount == 0) return;\n        _hub().mint(address(this), 0);\n        IERC20(address(token)).safeTransferFrom(from, address(this), amount);"),
 ("B3/B6 repay burns in full (no interest first)", 'src/house/LedgerBase.sol', "        uint256 e = Math.min(amount, bookedEdge);\n        uint256 t = Math.min(amount - e, bookedTreasury);", "        uint256 e = 0;\n        uint256 t = 0;"),
 ("B3/B7 cover burns past the hub's outstanding", 'src/house/Ledger.sol', "        uint256 b = Math.min(amount, out);", "        uint256 b = amount;"),
 ("B7 report skips the sleeve and the Treasury", 'src/house/Ledger.sol', "        IHouseTreasury(treasury).coverBadDebt(ilk);\n        _report(ilk);", "        _report(ilk);"),
 ("B7 the Liquidator does not report", 'src/house/Liquidator.sol', "        try ledger.reportLoss(ilk) {} catch {}", "        ilk;"),
 ("B8 no house brake", 'src/house/LedgerBase.sol', "        if (bad != 0 || mark != 0) revert Braked", "        if (false) revert Braked"),
 ("B8 the brake ignores the Safe's mark", 'src/house/LedgerBase.sol', "        if (bad != 0 || mark != 0) revert Braked", "        if (bad != 0) revert Braked"),
 ("B10 lift lowers a rate above the floor", 'src/house/LedgerSettlement.sol', "        if (oldRate >= floor || p.debt == 0) return;", "        if (p.debt == 0) return;"),
 ("B10 lift drops the accrued interest", 'src/house/LedgerSettlement.sol', "        _record(s, p, p.debt, oldRate, _debtOf(p), floor);", "        _record(s, p, p.debt, oldRate, p.debt, floor);"),
 ("wire: the flag that never sets", 'src/house/Ledger.sol', "        if (liquidator != address(0) || liquidator_ == address(0)) revert AlreadyWired();", "        if (liquidator_ == address(0)) revert AlreadyWired();"),
 ("B4 a redeemable type is listed", 'src/house/ParametersBase.sol', "        if (c.redeemable) revert BadConfig(); // HOUSE (B4): never a redeemable type\n", ""),
 ("B4 addFor moves collateral out", 'src/house/Ledger.sol', "        a.dCollateral = amount.toInt256();\n        a.viaAsset = viaAsset;", "        a.dCollateral = -amount.toInt256();\n        a.viaAsset = viaAsset;"),
 ("B6 a report cancels nothing above outstanding", 'src/house/Ledger.sol', "        _cancel(gone);\n        emit LossReported", "        emit LossReported"),
]
only=sys.argv[1:] 
for name,f,a,b in M:
    if only and not any(o in name for o in only): continue
    p=R+f; s=open(p).read()
    assert s.count(a)==1,(name,s.count(a))
    open(p,'w').write(s.replace(a,b))
    try:
        out=subprocess.run(['forge','test','--use','solar','--no-dynamic-test-linking','--match-path','test/house/{unit/HouseProperties,invariant/HouseInvariants,unit/Seats}.t.sol','--out','/tmp/solar-d1house-mut','--cache-path','/tmp/solar-d1house-mut-cache','--fuzz-runs','256'],cwd=R,capture_output=True,text=True,timeout=900).stdout
    finally:
        open(p,'w').write(s)
    fails=sorted(set(re.findall(r'^\[FAIL.*\] ((?:test|invariant)\w*)', out, re.M)))
    if 'Compiler run failed' in out: fails=['COMPILE ERROR']
    print(f"{name} | {len(fails)} | {', '.join(fails)}",flush=True)
