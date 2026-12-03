#!/usr/bin/env python3
import json
import os
import subprocess
import time

RPC = os.environ.get("ETH_MAINNET_RPC_URL", "https://ethereum-rpc.publicnode.com")
MANIFEST = "./mainnet/deployments/recy-eth-mainnet-v2-hardened.json"

PROTOCOL_SAFE = "0xC33B034E3847CEeFa5989a13af5bd611daFF6D1b"
TREASURY_SAFE = "0x1EF3a7ba64f313a9b32A2B1519250E6C1D476356"
MAINNET_DEPLOYER = "0x656CaB5127F4067Af0E0b60b070604cDCC0B307c"

CRECY = "0x48568467c9eD0898B006B7d24f628b78106B94A5"
USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
ZERO_ADDR = "0x0000000000000000000000000000000000000000"
DEFAULT_ADMIN_ROLE = "0x" + "00" * 32

OLD_DISTRIBUTION = "0x6626ee0125f8912fccef31d12378694349751717"
OLD_OTC = "0x43d29daa7ac44bcd762dbc7c683c57bfdbbcfc6b"
OLD_FACTORY = "0x4423f3A81432F9bF43178AB60336F82DbB3171DA"
GENESIS_REPORT_PROXY = "0x597886502Ed0E544CA56926f35F5EC2BAa6e87Ae"
CERT_PROXY = "0xB7A182edFA8cAA2463D5abCAD1DFF4CC752645B6"

# Full Epoch 1 cap (2,138,428 cRECY) for Genesis Hub; override with GENESIS_HUB_CAP env var if desired
GENESIS_HUB_CAP = os.environ.get("GENESIS_HUB_CAP", "2138428000000000000000000")
# Confirmed live Mainnet OTC USDC config: 10 USDC min, $0.88/cRECY floor
OTC_MIN_USDC = "10000000"
OTC_MIN_PRICE_PER_CRECY = "880000"
# Confirmed live Mainnet Uniswap V4 cRECY/USDC pool
V4_FEE = "3000"
V4_TICK_SPACING = "60"


def run_cast(*args):
    out = subprocess.check_output(["cast", *args], text=True).strip()
    return out


def calldata(sig, *args):
    return run_cast("calldata", sig, *[str(a) for a in args])


def call_uint(target, sig, *args):
    raw = run_cast("call", target, sig, *[str(a) for a in args], "--rpc-url", RPC)
    return raw.split()[0]


def call_bool(target, sig, *args):
    raw = run_cast("call", target, sig, *[str(a) for a in args], "--rpc-url", RPC)
    return raw.strip().lower() == "true"


def tx_entry(to, data):
    return {
        "to": to,
        "value": "0",
        "data": data,
        "contractMethod": None,
        "contractInputsValues": None,
    }


def serialize_safe_json(obj):
    if isinstance(obj, list):
        return "[" + ",".join(serialize_safe_json(el) for el in obj) + "]"
    if isinstance(obj, dict):
        keys = sorted(obj.keys())
        acc = "{" + json.dumps(keys, separators=(",", ":"), ensure_ascii=False)
        for k in keys:
            acc += serialize_safe_json(obj[k]) + ","
        return acc + "}"
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


def make_safe_batch(safe_addr, name, description, txs):
    batch = {
        "version": "1.0",
        "chainId": "1",
        "createdAt": int(time.time() * 1000),
        "meta": {
            "name": name,
            "description": description,
            "txBuilderVersion": "1.16.3",
            "createdFromSafeAddress": safe_addr,
            "createdFromOwnerAddress": "",
        },
        "transactions": txs,
    }
    for_hash = {**batch, "meta": {**batch["meta"], "name": None}}
    serialized = serialize_safe_json(for_hash)
    batch["meta"]["checksum"] = run_cast("keccak", serialized)
    return batch


def main():
    with open(MANIFEST, "r") as f:
        d = json.load(f)

    # Read live Mainnet state so batch matches active config and avoids reverts
    old_otc_max_crecy = call_uint(OLD_OTC, "maxCrecyPerProposal()(uint256)")
    old_otc_paused = call_bool(OLD_OTC, "paused()(bool)")
    safe_is_genesis_admin = call_bool(GENESIS_REPORT_PROXY, "hasRole(bytes32,address)(bool)", DEFAULT_ADMIN_ROLE, PROTOCOL_SAFE)
    old_otc_allowance = call_uint(CRECY, "allowance(address,address)(uint256)", TREASURY_SAFE, OLD_OTC)
    new_otc_allowance = os.environ.get("NEW_OTC_ALLOWANCE", old_otc_allowance)

    auditor_role = run_cast("keccak", "AUDITOR_ROLE")
    recycler_role = run_cast("keccak", "RECYCLER_ROLE")
    emergency_role = run_cast("keccak", "EMERGENCY_ROLE")
    pauser_role = run_cast("keccak", "PAUSER_ROLE")
    minter_role = run_cast("keccak", "MINTER_ROLE")

    protocol_txs = []

    # 1-2. Swap RecyDistribution minter on CRecy
    protocol_txs.append(tx_entry(CRECY, calldata("setMinter(address,bool)", OLD_DISTRIBUTION, "false")))
    protocol_txs.append(tx_entry(CRECY, calldata("setMinter(address,bool)", d["recyDistribution"], "true")))

    # Strip any residual deployer roles on CRecy (safe no-op if already revoked)
    for role in (minter_role, pauser_role, DEFAULT_ADMIN_ROLE):
        if call_bool(CRECY, "hasRole(bytes32,address)(bool)", role, MAINNET_DEPLOYER):
            protocol_txs.append(tx_entry(CRECY, calldata("revokeRole(bytes32,address)", role, MAINNET_DEPLOYER)))

    # 3. Wire RecyCertificate V2 -> TimeLock V2
    protocol_txs.append(tx_entry(d["recyCertificate"], calldata("setLockingContract(address)", d["timeLock"])))

    # 4. Register live cRECY/USDC Uniswap V4 pool on RecyV4SwapAdapter V2
    protocol_txs.append(
        tx_entry(
            d["recyV4SwapAdapter"],
            calldata("registerV4Pool(address,address,uint24,int24,address)", CRECY, USDC, V4_FEE, V4_TICK_SPACING, ZERO_ADDR),
        )
    )

    # 5. Whitelist Genesis RecyReport Proxy on RecyDistribution V2 with explicit cap
    protocol_txs.append(
        tx_entry(
            d["recyDistribution"],
            calldata("whitelistReportContract(address,uint256)", GENESIS_REPORT_PROXY, GENESIS_HUB_CAP),
        )
    )

    # 6. Ensure PROTOCOL_SAFE holds DEFAULT_ADMIN_ROLE directly on Genesis Proxy
    if not safe_is_genesis_admin:
        protocol_txs.append(
            tx_entry(OLD_FACTORY, calldata("grantAdminRole(address,address)", GENESIS_REPORT_PROXY, PROTOCOL_SAFE))
        )

    # 7. Atomic UUPS upgrade of Genesis RecyReport Proxy -> V1.2.0 + initializeV2(newDistribution)
    init_v2_data = calldata("initializeV2(address)", d["recyDistribution"])
    protocol_txs.append(
        tx_entry(GENESIS_REPORT_PROXY, calldata("upgradeToAndCall(address,bytes)", d["recyReportImplV120"], init_v2_data))
    )

    # 8. Point Genesis RecyReport Proxy to JSON-escaped RecyReportData V2
    protocol_txs.append(
        tx_entry(GENESIS_REPORT_PROXY, calldata("setDataContract(address)", d["recyReportData"]))
    )

    # 9. Strip lingering deployer EOA roles on Genesis RecyReport Proxy (M-07)
    for role in (auditor_role, recycler_role, emergency_role, DEFAULT_ADMIN_ROLE):
        if call_bool(GENESIS_REPORT_PROXY, "hasRole(bytes32,address)(bool)", role, MAINNET_DEPLOYER):
            protocol_txs.append(
                tx_entry(GENESIS_REPORT_PROXY, calldata("revokeRole(bytes32,address)", role, MAINNET_DEPLOYER))
            )

    # 10. UUPS upgrade of RecyTraceabilityCertificate Proxy -> V4
    protocol_txs.append(
        tx_entry(CERT_PROXY, calldata("upgradeToAndCall(address,bytes)", d["traceabilityCertImplV4"], "0x"))
    )

    # 11. Repoint Traceability Certificate Proxy -> RecyReportFactory V2
    protocol_txs.append(tx_entry(CERT_PROXY, calldata("setReportFactory(address)", d["recyReportFactory"])))

    # 12. Explicitly whitelist Genesis Hub on Traceability Certificate Proxy
    protocol_txs.append(
        tx_entry(CERT_PROXY, calldata("setWhitelistedReportProxy(address,bool)", GENESIS_REPORT_PROXY, "true"))
    )

    # 13. Wire Traceability Certificate Proxy -> Treasury Safe, cRECYStaking V2, RecyV4SwapAdapter V2
    protocol_txs.append(
        tx_entry(
            CERT_PROXY,
            calldata(
                "setWalletsAndDex(address,address,address,uint24)",
                TREASURY_SAFE,
                d["cRECYStaking"],
                d["recyV4SwapAdapter"],
                V4_FEE,
            ),
        )
    )

    # 14. Configure USDC payment token on DetrashDirectOTC V2 (10 USDC min, $0.88/cRECY floor)
    protocol_txs.append(
        tx_entry(
            d["detrashDirectOTC"],
            calldata(
                "configurePaymentToken(address,bool,uint256,uint256)",
                USDC,
                "true",
                OTC_MIN_USDC,
                OTC_MIN_PRICE_PER_CRECY,
            ),
        )
    )

    # 15. Mirror active maxCrecyPerProposal onto DetrashDirectOTC V2 if non-zero
    if int(old_otc_max_crecy) > 0:
        protocol_txs.append(
            tx_entry(d["detrashDirectOTC"], calldata("setMaxCrecyPerProposal(uint256)", old_otc_max_crecy))
        )

    # 16. Pause retired DetrashDirectOTC V1 if not already paused
    if not old_otc_paused:
        protocol_txs.append(tx_entry(OLD_OTC, calldata("pause()")))

    protocol_batch = make_safe_batch(
        PROTOCOL_SAFE,
        "Recy Network V2 Security Hardening — Protocol Safe",
        "Wires V2 Staking/Distribution/OTC/Certificate/TimeLock/Adapter/Factory and upgrades Genesis Report (V1.2.0) & Traceability Certificate (V4) proxies.",
        protocol_txs,
    )

    out_protocol = "./mainnet/deployments/safe-batch-protocol.json"
    with open(out_protocol, "w") as f:
        json.dump(protocol_batch, f, indent=2, ensure_ascii=False)

    # --- Batch B: TREASURY_SAFE ---
    treasury_txs = []
    if int(old_otc_allowance) > 0:
        treasury_txs.append(tx_entry(CRECY, calldata("approve(address,uint256)", OLD_OTC, "0")))
    if int(new_otc_allowance) > 0:
        treasury_txs.append(tx_entry(CRECY, calldata("approve(address,uint256)", d["detrashDirectOTC"], new_otc_allowance)))

    treasury_batch = make_safe_batch(
        TREASURY_SAFE,
        "Recy Network V2 Security Hardening — Treasury Safe",
        "Revokes retired OTC V1 cRECY allowance and approves DetrashDirectOTC V2.",
        treasury_txs,
    )

    out_treasury = "./mainnet/deployments/safe-batch-treasury.json"
    with open(out_treasury, "w") as f:
        json.dump(treasury_batch, f, indent=2, ensure_ascii=False)

    print(f"Wrote {out_protocol} ({len(protocol_txs)} transactions)")
    print(f"Wrote {out_treasury} ({len(treasury_txs)} transactions; old OTC allowance={old_otc_allowance}, new={new_otc_allowance})")


if __name__ == "__main__":
    main()
