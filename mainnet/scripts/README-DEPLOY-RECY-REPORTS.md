# Admin Guide — Deploying Recy Reports on Ethereum Mainnet from Cloudflare R2 Evidences

This guide covers batch deployment of `RecyReport` NFTs on **Ethereum Mainnet (Chain ID 1)** from Cloudflare R2 public evidence URLs using:

- Orchestrator (zero dependencies, Node 18+): `mainnet/scripts/deploy-recy-reports-from-r2.mjs`
- Foundry EOA companion script (Solc 0.8.39): `mainnet/scripts/DeployRecyReportsBatch.s.sol`
- Cooperguary-Solos receipt weighing dates map: `mainnet/data/cooperguary-solos-receipt-dates.json`
- Example R2 URLs list: `mainnet/data/cooperguary-solos-r2-urls.example.txt`

## Verified Live Ethereum Mainnet Parameters

| Parameter | Value |
| --- | --- |
| **Genesis `RecyReport` Proxy** | `0x597886502Ed0E544CA56926f35F5EC2BAa6e87Ae` (`v1.2.0`) |
| **Protocol Safe (`DEFAULT_ADMIN_ROLE` + `RECYCLER_ROLE`)** | `0xC33B034E3847CEeFa5989a13af5bd611daFF6D1b` |
| **Active `RecyReportAttributes`** | `0x527c5Ad6CDFdB32a4D631f6b5561B0047d0353C5` |
| **On-Chain Material IDs** | `Plastic = 1`, `Glass = 2`, `Metal = 3`, `Paper = 4`, `Cardboard -> 4 (Paper)` |
| **Fixed `recycleType`** | `3` (`Mechanical Recycling`) |
| **Fixed `recycleShape`** | `4` (`Scraps`) |
| **Fixed `disposalMethod`** | `3` (`Recycling`) |
| **On-Chain Mass Unit** | **Milligrams (`mg`)** — `1 kg = 1,000,000 mg` (`1880kg + 590kg -> 2,470,000,000 mg`) |
| **Recycler & Waste Generator** | Admin (`msg.sender` and `_generator`) |

---

## Step 1: Generate Safe Batches & Manifest (Private `recy-report-evidences` — Recommended)

Because `recy-report-evidences` stays **private behind wallet-signed `/api/evidence` access control**, omit `--r2-base-url` and point `--local-dir` directly at your local evidence folder:

```bash
node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --local-dir "/mnt/c/Users/phili/Downloads/Migrated Evidences" \
  --r2-bucket recy-report-evidences \
  --mode safe \
  --chunk-size 20
```

*(Alternatively, if using public R2 URLs instead, pass `--input mainnet/data/cooperguary-solos-r2-urls.txt` or `--r2-base-url "https://..."`.)*

---

## Step 2 (Option A — Recommended): Execute Safe Batches (`PROTOCOL_SAFE`)

Because `PROTOCOL_SAFE` (`0xC33B034E3847CEeFa5989a13af5bd611daFF6D1b`) already holds `RECYCLER_ROLE` and `DEFAULT_ADMIN_ROLE` on `GenesisRecyReportProxy` and supports `ERC721Receiver` (`_safeMint`), Admin can deploy all 52 reports atomically via **Safe Transaction Builder** without exposing any private key.

What Step 1 generated in `mainnet/deployments/`:
1. Verified live Mainnet `chainId == 1`, proxy `version`, `nftNextId`, `RECYCLER_ROLE`, and live `RecyReportAttributes` strings.
2. Parsed waste type and weight from each filename and converted weights into **milligrams** (`uint128`).
3. Resolved each receipt's actual weighing date from `mainnet/data/cooperguary-solos-receipt-dates.json` (falling back to current chain timestamp `- 5s` for any unknown file).
4. Ran live `eth_call` + `eth_estimateGas` simulation for every single transaction on Ethereum Mainnet.
5. Wrote chunked Safe Transaction Builder JSON files (`mainnet/deployments/cooperguary-solos-reports-safe-batch-1-of-3.json`, etc., ~5.6M gas per batch — well under the 16.77M EIP-7825 gas cap) with verified Safe checksums.
6. Wrote the private `recy-report-evidences` tracking manifest (`mainnet/deployments/cooperguary-solos-reports-manifest.json`).

**Execute in Safe:** Open **Safe {Wallet}** -> **Transaction Builder** -> drag & drop batch `1-of-3`, sign & execute; then `2-of-3`; then `3-of-3` in order.

---

## Step 3: Upload Private Evidences into `recy-report-evidences` (Behind Wallet-Signed Access Control)

After the Safe batches confirm on Ethereum Mainnet, authenticate Wrangler once and upload all 52 evidence files + their per-token `manifest.json` files directly to private R2 bucket `recy-report-evidences` under `reports/1/<proxyLower>/<tokenId>/`:

```bash
# 1. Authenticate with Cloudflare once
npx wrangler login

# 2. Dry-run (verifies every minted tokenId's on-chain wasteAmount & recycleDate match the manifest!)
node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --mode upload-r2-private \
  --manifest mainnet/deployments/cooperguary-solos-reports-manifest.json

# 3. Live private R2 upload (uploads primary file + manifest.json per tokenId; resumable if interrupted)
node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --mode upload-r2-private \
  --manifest mainnet/deployments/cooperguary-solos-reports-manifest.json \
  --confirm-r2-upload
```

> **Note:** If another report was minted before your Safe batches executed and shifted `tokenId`s, pass `--token-id-offset <N>` — the on-chain verifier checks `wasteAmount` and `recycleDate` for every `tokenId` so an evidence file can never be uploaded to the wrong report.

---

## Option B: Direct EOA Broadcast (Foundry or Node.js)

> Prerequisite: The EOA signer must hold `RECYCLER_ROLE` on `GenesisRecyReportProxy` (grant via `PROTOCOL_SAFE` if needed).

### B1. Via Foundry (`forge script`)
```bash
# 1. Generate Foundry deployment plan JSON
node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --local-dir "/mnt/c/Users/phili/Downloads/Migrated Evidences" \
  --r2-bucket recy-report-evidences \
  --mode plan \
  --admin 0xYOUR_EOA

# 2. Simulate (dry-run)
forge script mainnet/scripts/DeployRecyReportsBatch.s.sol:DeployRecyReportsBatch \
  --rpc-url "$ETH_MAINNET_RPC_URL" \
  --private-key "$ADMIN_PRIVATE_KEY"

# 3. Broadcast live on Ethereum Mainnet
forge script mainnet/scripts/DeployRecyReportsBatch.s.sol:DeployRecyReportsBatch \
  --rpc-url "$ETH_MAINNET_RPC_URL" \
  --private-key "$ADMIN_PRIVATE_KEY" \
  --broadcast
```

### B2. Via Node.js (`--mode broadcast`, requires `ethers` v6)
```bash
# Dry-run first (simulates all calls without sending transactions)
ADMIN_PRIVATE_KEY=0x... node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --local-dir "/mnt/c/Users/phili/Downloads/Migrated Evidences" \
  --r2-bucket recy-report-evidences \
  --mode broadcast

# Live broadcast (updates manifest after each confirmed tx; supports --resume)
ADMIN_PRIVATE_KEY=0x... node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --local-dir "/mnt/c/Users/phili/Downloads/Migrated Evidences" \
  --r2-bucket recy-report-evidences \
  --mode broadcast \
  --confirm-mainnet
```

### Alternative Evidence Upload via HTTP `/api/evidence` (EOA with `RECYCLER_ROLE` only)
```bash
UPLOADER_PRIVATE_KEY=0x... node mainnet/scripts/deploy-recy-reports-from-r2.mjs \
  --mode sync-evidence \
  --manifest mainnet/deployments/cooperguary-solos-reports-manifest.json \
  --use-predicted-ids
```
*(Because `functions/api/evidence.js` verifies ECDSA EOA signatures, use `--mode upload-r2-private` when minting via `PROTOCOL_SAFE`, or `--mode sync-evidence` when using an EOA holding `RECYCLER_ROLE`.)*
