#!/usr/bin/env node
/**
 * Recy Network — Admin Batch Deployment Script for Recy Reports on Ethereum Mainnet (Chain ID 1)
 *
 * Reads Cloudflare R2 public evidence URLs (from .txt / .json / .csv or generated from a local folder + R2 base URL),
 * parses waste category and net weight (converting kg / g / t / lb -> milligrams uint128 required by RecyReport.sol),
 * resolves each receipt's weighing date (falling back to latest Ethereum Mainnet block timestamp - 5s),
 * verifies live on-chain RecyReportAttributes & roles, runs eth_call + eth_estimateGas pre-flight simulation, and supports:
 *
 *   --mode safe              Generate chunked Gnosis Safe Transaction Builder JSON batches for PROTOCOL_SAFE
 *                            (plus Foundry plan JSON & tokenId-to-R2 manifest JSON)
 *   --mode plan              Generate Foundry plan JSON + tokenId-to-R2 manifest (for forge script broadcast)
 *   --mode broadcast         Direct EOA broadcast via ethers v6 using ADMIN_PRIVATE_KEY (dry-run unless --confirm-mainnet)
 *   --mode upload-r2-private Upload local evidences + manifest.json directly to private R2 bucket recy-report-evidences
 *                            under reports/1/<proxy>/<tokenId>/ (behind wallet-signed /api/evidence access control)
 *   --mode sync-evidence     Optional post-mint HTTP upload via POST /api/evidence using an EOA with RECYCLER_ROLE
 *
 * Enforced Protocol Rules:
 *   - 1 evidence -> 1 RecyReport NFT (mintRecyReportResult)
 *   - Recycler (msg.sender) == Waste Generator (_generator) == Admin
 *   - RecycleShape   = "Scraps" (verified live on-chain, ID 4)
 *   - RecycleType    = "Mechanical Recycling" (verified live on-chain, ID 3)
 *   - DisposalMethod = "Recycling" (verified live on-chain, ID 3)
 *   - Material map   = Plastic->1, Glass->2, Metal->3, Paper->4, Cardboard->4 (verified live on-chain)
 *   - Waste volume   = Parsed from evidence filename, converted to milligrams (1 kg = 1,000,000 mg)
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '../..');

const ETH_MAINNET_CHAIN_ID = 1;
const EIP_7825_TX_GAS_CAP = 16_777_216n;
const DEFAULT_RPC_URL = process.env.ETH_MAINNET_RPC_URL || 'https://ethereum-rpc.publicnode.com';
const DEFAULT_V2_MANIFEST = path.join(REPO_ROOT, 'mainnet/deployments/recy-eth-mainnet-v2-hardened.json');
const DEFAULT_DATES_FILE = path.join(REPO_ROOT, 'mainnet/data/cooperguary-solos-receipt-dates.json');
const DEFAULT_OUT_DIR = path.join(REPO_ROOT, 'mainnet/deployments');
const DEFAULT_PROTOCOL_SAFE = '0xC33B034E3847CEeFa5989a13af5bd611daFF6D1b';
const DEFAULT_GENESIS_PROXY = '0x597886502Ed0E544CA56926f35F5EC2BAa6e87Ae';
const DEFAULT_R2_BUCKET = 'recy-report-evidences';
const DEFAULT_EVIDENCE_API = 'https://app.recy.life/api/evidence';

// Fixed rules requested by Admin
const TARGET_RECYCLE_TYPE_NAME = 'Mechanical Recycling';
const TARGET_RECYCLE_SHAPE_NAME = 'Scraps';
const TARGET_DISPOSAL_METHOD_NAME = 'Recycling';

// Broad category -> canonical on-chain RecyReportAttributes.material ID (verified live on-chain)
const CANONICAL_MATERIAL_MAP = new Map([
  ['plastic', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['plastico', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['pet', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['pvc', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['hdpe', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['pead', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['ldpe', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['pp', { category: 'Plastic', materialId: 1, expectedOnChain: 'Plastic' }],
  ['glass', { category: 'Glass', materialId: 2, expectedOnChain: 'Glass' }],
  ['vidro', { category: 'Glass', materialId: 2, expectedOnChain: 'Glass' }],
  ['metal', { category: 'Metal', materialId: 3, expectedOnChain: 'Metal' }],
  ['scrap', { category: 'Metal', materialId: 3, expectedOnChain: 'Metal' }],
  ['iron', { category: 'Metal', materialId: 3, expectedOnChain: 'Metal' }],
  ['ferro', { category: 'Metal', materialId: 3, expectedOnChain: 'Metal' }],
  ['aluminum', { category: 'Metal', materialId: 3, expectedOnChain: 'Metal' }],
  ['paper', { category: 'Paper', materialId: 4, expectedOnChain: 'Paper' }],
  ['papel', { category: 'Paper', materialId: 4, expectedOnChain: 'Paper' }],
  ['cardboard', { category: 'Cardboard', materialId: 4, expectedOnChain: 'Paper' }],
  ['papelao', { category: 'Cardboard', materialId: 4, expectedOnChain: 'Paper' }],
  ['e-waste', { category: 'E-Waste', materialId: 6, expectedOnChain: 'E-Waste' }],
  ['ewaste', { category: 'E-Waste', materialId: 6, expectedOnChain: 'E-Waste' }],
  ['organic', { category: 'Organic', materialId: 7, expectedOnChain: 'Organic' }],
  ['textile', { category: 'Textile', materialId: 8, expectedOnChain: 'Textile' }],
  ['hazardous', { category: 'Hazardous', materialId: 9, expectedOnChain: 'Hazardous' }],
  ['chemical', { category: 'Chemical', materialId: 10, expectedOnChain: 'Chemical' }],
]);

// ============================================================================
// Pure-JS Keccak-256 (Ethereum / Solidity standard, padding byte 0x01)
// ============================================================================

const KECCAK_MASK64 = (1n << 64n) - 1n;
const KECCAK_RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
const KECCAK_ROTC = [
  1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14,
  27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44,
];
const KECCAK_PILN = [
  10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4,
  15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1,
];

function rotl64(x, n) {
  const s = BigInt(n);
  return ((x << s) | (x >> (64n - s))) & KECCAK_MASK64;
}

function keccakF1600(st) {
  const bc = new Array(5);
  for (let round = 0; round < 24; round++) {
    // Theta
    for (let i = 0; i < 5; i++) {
      bc[i] = st[i] ^ st[i + 5] ^ st[i + 10] ^ st[i + 15] ^ st[i + 20];
    }
    for (let i = 0; i < 5; i++) {
      const t = bc[(i + 4) % 5] ^ rotl64(bc[(i + 1) % 5], 1);
      for (let j = 0; j < 25; j += 5) st[j + i] ^= t;
    }
    // Rho and Pi
    let t = st[1];
    for (let i = 0; i < 24; i++) {
      const j = KECCAK_PILN[i];
      bc[0] = st[j];
      st[j] = rotl64(t, KECCAK_ROTC[i]);
      t = bc[0];
    }
    // Chi
    for (let j = 0; j < 25; j += 5) {
      for (let i = 0; i < 5; i++) bc[i] = st[j + i];
      for (let i = 0; i < 5; i++) {
        st[j + i] ^= (~bc[(i + 1) % 5] & KECCAK_MASK64) & bc[(i + 2) % 5];
      }
    }
    // Iota
    st[0] ^= KECCAK_RC[round];
  }
}

export function keccak256Hex(input) {
  const bytes = typeof input === 'string' ? Buffer.from(input, 'utf8') : Buffer.from(input);
  const rate = 136; // 1088 bits for Keccak-256
  const st = new Array(25).fill(0n);

  const paddedLen = Math.ceil((bytes.length + 1) / rate) * rate;
  const padded = Buffer.alloc(paddedLen);
  bytes.copy(padded);
  padded[bytes.length] ^= 0x01; // Ethereum Keccak-256 domain separator
  padded[paddedLen - 1] ^= 0x80;

  for (let off = 0; off < paddedLen; off += rate) {
    for (let i = 0; i < rate / 8; i++) {
      let lane = 0n;
      for (let b = 0; b < 8; b++) {
        lane |= BigInt(padded[off + i * 8 + b]) << BigInt(b * 8);
      }
      st[i] ^= lane;
    }
    keccakF1600(st);
  }

  const out = Buffer.alloc(32);
  for (let i = 0; i < 4; i++) {
    let lane = st[i];
    for (let b = 0; b < 8; b++) {
      out[i * 8 + b] = Number((lane >> BigInt(b * 8)) & 0xffn);
    }
  }
  return '0x' + out.toString('hex');
}

function selectorOf(signature) {
  return keccak256Hex(signature).slice(0, 10);
}

// ============================================================================
// ABI Encoding / Decoding Helpers (Zero Dependencies)
// ============================================================================

const SEL = {
  version: selectorOf('version()'),
  nftNextId: selectorOf('nftNextId()'),
  paused: selectorOf('paused()'),
  dataContract: selectorOf('dataContract()'),
  RECYCLER_ROLE: selectorOf('RECYCLER_ROLE()'),
  DEFAULT_ADMIN_ROLE: selectorOf('DEFAULT_ADMIN_ROLE()'),
  hasRole: selectorOf('hasRole(bytes32,address)'),
  ownerOf: selectorOf('ownerOf(uint256)'),
  info: selectorOf('info(uint256)'),
  attributes: selectorOf('attributes()'),
  getMaterials: selectorOf('getMaterials()'),
  getRecycleTypes: selectorOf('getRecycleTypes()'),
  getRecycleShapes: selectorOf('getRecycleShapes()'),
  getDisposalMethods: selectorOf('getDisposalMethods()'),
  mintRecyReportResult: selectorOf(
    'mintRecyReportResult(address,uint64,uint128,uint32[],uint128[],uint32[],uint32[],uint32)'
  ),
};

function isValidAddress(addr) {
  return /^0x[a-fA-F0-9]{40}$/.test(String(addr || '').trim());
}

function padUint(value) {
  const n = BigInt(value);
  if (n < 0n) throw new Error(`Negative uint not allowed: ${value}`);
  return n.toString(16).padStart(64, '0');
}

function padAddr(addr) {
  if (!isValidAddress(addr)) throw new Error(`Invalid Ethereum address: ${addr}`);
  return addr.toLowerCase().slice(2).padStart(64, '0');
}

function padBytes32(hex32) {
  const clean = String(hex32).replace(/^0x/, '');
  if (clean.length !== 64) throw new Error(`Invalid bytes32: ${hex32}`);
  return clean.toLowerCase();
}

function encodeUintArray(values) {
  return padUint(values.length) + values.map((v) => padUint(v)).join('');
}

export function encodeMintRecyReportResult({
  generator,
  recycleDate,
  wasteAmountMg,
  materials,
  materialAmountsMg,
  recycleTypes,
  recycleShapes,
  disposalMethod,
}) {
  const len = materials.length;
  if (
    len === 0 ||
    len !== materialAmountsMg.length ||
    len !== recycleTypes.length ||
    len !== recycleShapes.length
  ) {
    throw new Error('Material array length mismatch when encoding mintRecyReportResult');
  }
  const sum = materialAmountsMg.reduce((acc, v) => acc + BigInt(v), 0n);
  if (sum !== BigInt(wasteAmountMg)) {
    throw new Error(`WasteAmountMismatch: sum(${sum}) != wasteAmountMg(${wasteAmountMg})`);
  }

  const tailMaterials = encodeUintArray(materials);
  const tailAmounts = encodeUintArray(materialAmountsMg);
  const tailTypes = encodeUintArray(recycleTypes);
  const tailShapes = encodeUintArray(recycleShapes);

  const headBytes = 8 * 32; // 256 bytes
  const offMaterials = headBytes;
  const offAmounts = offMaterials + tailMaterials.length / 2;
  const offTypes = offAmounts + tailAmounts.length / 2;
  const offShapes = offTypes + tailTypes.length / 2;

  const head = [
    padAddr(generator),
    padUint(recycleDate),
    padUint(wasteAmountMg),
    padUint(offMaterials),
    padUint(offAmounts),
    padUint(offTypes),
    padUint(offShapes),
    padUint(disposalMethod),
  ].join('');

  return SEL.mintRecyReportResult + head + tailMaterials + tailAmounts + tailTypes + tailShapes;
}

function decAddr(hex) {
  return '0x' + hex.slice(-40);
}

function decUint(hex) {
  return BigInt(hex);
}

function decBool(hex) {
  return BigInt(hex) !== 0n;
}

function decString(hex) {
  const b = Buffer.from(hex.slice(2), 'hex');
  const off = parseInt(b.subarray(0, 32).toString('hex'), 16);
  const len = parseInt(b.subarray(off, off + 32).toString('hex'), 16);
  return b.subarray(off + 32, off + 32 + len).toString('utf8');
}

function decStringArray(hex) {
  const b = Buffer.from(hex.slice(2), 'hex');
  const arrOff = parseInt(b.subarray(0, 32).toString('hex'), 16);
  const count = parseInt(b.subarray(arrOff, arrOff + 32).toString('hex'), 16);
  const out = [];
  for (let i = 0; i < count; i++) {
    const rel = parseInt(b.subarray(arrOff + 32 + i * 32, arrOff + 32 + (i + 1) * 32).toString('hex'), 16);
    const pos = arrOff + 32 + rel;
    const len = parseInt(b.subarray(pos, pos + 32).toString('hex'), 16);
    out.push(b.subarray(pos + 32, pos + 32 + len).toString('utf8'));
  }
  return out;
}

// ============================================================================
// JSON-RPC Client
// ============================================================================

async function rpcRequest(rpcUrl, method, params) {
  const res = await fetch(rpcUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
  });
  if (!res.ok) throw new Error(`RPC HTTP ${res.status} on ${method}`);
  const json = await res.json();
  if (json.error) {
    const err = new Error(json.error.message || `RPC ${method} error`);
    err.rpcError = json.error;
    throw err;
  }
  return json.result;
}

async function ethCall(rpcUrl, to, data, from = undefined) {
  const tx = from ? { from, to, data } : { to, data };
  return rpcRequest(rpcUrl, 'eth_call', [tx, 'latest']);
}

async function ethEstimateGas(rpcUrl, to, data, from) {
  const hex = await rpcRequest(rpcUrl, 'eth_estimateGas', [{ from, to, data }]);
  return BigInt(hex);
}

// ============================================================================
// Safe Transaction Builder Serialization & Checksum
// ============================================================================

function serializeSafeJson(obj) {
  if (Array.isArray(obj)) {
    return '[' + obj.map((el) => serializeSafeJson(el)).join(',') + ']';
  }
  if (obj !== null && typeof obj === 'object') {
    const keys = Object.keys(obj).sort();
    let acc = '{' + JSON.stringify(keys);
    for (const k of keys) {
      acc += serializeSafeJson(obj[k]) + ',';
    }
    return acc + '}';
  }
  return JSON.stringify(obj);
}

export function computeSafeBatchChecksum(batch) {
  const forHash = { ...batch, meta: { ...batch.meta, name: null } };
  delete forHash.meta.checksum;
  return keccak256Hex(serializeSafeJson(forHash));
}

function makeSafeBatch({ safeAddress, name, description, transactions }) {
  const batch = {
    version: '1.0',
    chainId: String(ETH_MAINNET_CHAIN_ID),
    createdAt: Date.now(),
    meta: {
      name,
      description,
      txBuilderVersion: '1.16.3',
      createdFromSafeAddress: safeAddress,
      createdFromOwnerAddress: '',
    },
    transactions,
  };
  batch.meta.checksum = computeSafeBatchChecksum(batch);
  return batch;
}

// ============================================================================
// Evidence Filename & Unit Parsing (Converts kg / g / t / lb / mg -> mg uint128)
// ============================================================================

function normalizeAscii(str) {
  return String(str || '')
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase();
}

function normalizeLookupKey(fileName) {
  return normalizeAscii(fileName)
    .replace(/[\s_-]+/g, ' ')
    .trim();
}

/**
 * Parses a decimal string into a scaled BigInt (precision 1e9) without IEEE-754 rounding issues,
 * then converts the measurement unit to exact integer milligrams (uint128).
 */
export function convertToMilligrams(rawNumber, rawUnit) {
  let numStr = String(rawNumber).trim();
  // Handle thousand separators like "1,650.5" vs European decimal comma like "1,5"
  if (/^\d{1,3}(?:,\d{3})+(?:\.\d+)?$/.test(numStr)) {
    numStr = numStr.replace(/,/g, '');
  } else if (/^\d+,\d+$/.test(numStr)) {
    numStr = numStr.replace(',', '.');
  } else if (/^\d{1,3}(?:\.\d{3})+$/.test(numStr)) {
    // e.g. Brazilian thousands separator "1.650" -> 1650
    numStr = numStr.replace(/\./g, '');
  }

  if (!/^\d+(?:\.\d+)?$/.test(numStr)) {
    throw new Error(`Invalid numeric weight value: "${rawNumber}"`);
  }

  const [wholePart, fracPart = ''] = numStr.split('.');
  const SCALE = 1_000_000_000n; // 10^9 fractional precision
  const fracPadded = (fracPart + '000000000').slice(0, 9);
  const scaled = BigInt(wholePart) * SCALE + BigInt(fracPadded);

  const unit = String(rawUnit).trim().toLowerCase();
  let numFactor;
  let denFactor = 1n;

  switch (unit) {
    case 't':
    case 'ton':
    case 'tons':
    case 'tonne':
    case 'tonnes':
      numFactor = 1_000_000_000n; // 1 metric ton = 1,000 kg = 1,000,000,000 mg
      break;
    case 'kg':
    case 'kgs':
      numFactor = 1_000_000n; // 1 kg = 1,000 g = 1,000,000 mg
      break;
    case 'g':
      numFactor = 1_000n; // 1 g = 1,000 mg
      break;
    case 'mg':
      numFactor = 1n;
      break;
    case 'lb':
    case 'lbs':
      // 1 lb = 453,592.37 mg
      numFactor = 45_359_237n;
      denFactor = 100n;
      break;
    default:
      throw new Error(`Unsupported weight unit "${rawUnit}". Supported: t/ton, kg, g, mg, lb.`);
  }

  const denom = SCALE * denFactor;
  // Half-up rounding to nearest milligram
  const mg = (scaled * numFactor + denom / 2n) / denom;
  if (mg <= 0n) {
    throw new Error(`Weight converts to 0 mg: "${rawNumber}${rawUnit}"`);
  }
  const MAX_UINT128 = (1n << 128n) - 1n;
  if (mg > MAX_UINT128) {
    throw new Error(`Weight exceeds uint128 max mg: ${mg}`);
  }
  return mg;
}

export function extractFileNameFromR2Url(rawUrl) {
  const trimmed = String(rawUrl || '').trim();
  if (!trimmed) throw new Error('Empty evidence URL');
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`Invalid Cloudflare R2 public URL: "${trimmed}"`);
  }
  if (!['http:', 'https:'].includes(parsed.protocol)) {
    throw new Error(`Evidence URL must use http/https: "${trimmed}"`);
  }
  const segments = parsed.pathname.split('/').filter(Boolean);
  if (segments.length === 0) {
    throw new Error(`Evidence URL has no filename path segment: "${trimmed}"`);
  }
  const lastSeg = segments[segments.length - 1];
  return decodeURIComponent(lastSeg);
}

export function parseEvidenceFileName(fileName, onChainMaterials = []) {
  const cleanName = String(fileName || '').trim();
  const stem = cleanName.replace(/\.[^.]+$/, '');
  const isInvalidEvidence = /\binvalid\b/i.test(stem);

  // 1. Parse waste category from leading token (e.g. "Cardboard - 1650kg - ...")
  const firstSegment = stem.split(/\s*[-–—_]\s*/)[0].trim();
  const normFirst = normalizeAscii(firstSegment);

  let matched = CANONICAL_MATERIAL_MAP.get(normFirst);
  if (!matched) {
    // Try matching first word of filename or any live on-chain material name
    const firstWord = normFirst.split(/\s+/)[0];
    matched = CANONICAL_MATERIAL_MAP.get(firstWord);
  }
  if (!matched && Array.isArray(onChainMaterials)) {
    for (let i = 1; i < onChainMaterials.length; i++) {
      const mName = onChainMaterials[i];
      if (normalizeAscii(mName) === normFirst) {
        matched = { category: mName, materialId: i, expectedOnChain: mName };
        break;
      }
    }
  }
  if (!matched) {
    throw new Error(
      `Could not determine waste category from filename "${cleanName}" (leading token: "${firstSegment}").`
    );
  }

  // 2. Parse all weight terms (handles single weights like "1650kg" and multi-ticket sums like "1880kg + 590kg")
  const weightRegex =
    /(?<![a-zA-Z0-9])(\d+(?:[.,]\d+)?)\s*(tonnes?|tons?|kgs?|kg|mg|lbs?|lb|t|g)\b/gi;
  const weightMatches = [];
  let m;
  while ((m = weightRegex.exec(stem)) !== null) {
    const mg = convertToMilligrams(m[1], m[2]);
    weightMatches.push({ raw: m[0], number: m[1], unit: m[2].toLowerCase(), mg });
  }

  if (weightMatches.length === 0) {
    throw new Error(
      `Could not find a weight + unit (e.g. 1650kg, 500g, 1.5t) in filename "${cleanName}".`
    );
  }

  const totalWasteMg = weightMatches.reduce((acc, item) => acc + item.mg, 0n);
  const totalWeightKg = Number(totalWasteMg) / 1_000_000;

  return {
    fileName: cleanName,
    wasteCategory: matched.category,
    materialId: matched.materialId,
    expectedOnChainMaterial: matched.expectedOnChain,
    weightMatches,
    totalWasteMg,
    totalWeightKg,
    isInvalidEvidence,
  };
}

// ============================================================================
// Input Loading (TXT / JSON / CSV or Local Folder + R2 Base URL)
// ============================================================================

function parseCsvLine(line) {
  const cols = [];
  let cur = '';
  let inQuotes = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (ch === '"') {
      if (inQuotes && line[i + 1] === '"') {
        cur += '"';
        i++;
      } else {
        inQuotes = !inQuotes;
      }
    } else if (ch === ',' && !inQuotes) {
      cols.push(cur.trim());
      cur = '';
    } else {
      cur += ch;
    }
  }
  cols.push(cur.trim());
  return cols;
}

function sanitizeEvidenceFileName(name) {
  const base = String(name || 'evidence.pdf').split(/[\\/]/).pop() || 'evidence.pdf';
  return base.replace(/[^a-zA-Z0-9._-]/g, '_').slice(0, 120);
}

function mimeTypeFromFileName(name) {
  const ext = path.extname(String(name || '')).toLowerCase();
  if (ext === '.pdf') return 'application/pdf';
  if (ext === '.png') return 'image/png';
  if (ext === '.webp') return 'image/webp';
  return 'image/jpeg';
}

function sha256BufferHex(buf) {
  return '0x' + crypto.createHash('sha256').update(buf).digest('hex');
}

function decodeRecyInfo(hex) {
  const clean = String(hex || '').replace(/^0x/, '');
  if (clean.length < 320) throw new Error(`Unexpected info(uint256) response: ${hex}`);
  const word = (idx) => clean.slice(idx * 64, (idx + 1) * 64);
  return {
    validator: '0x' + word(0).slice(-40),
    recycler: '0x' + word(1).slice(-40),
    recycleDate: BigInt('0x' + word(2)),
    validationDate: BigInt('0x' + word(3)),
    wasteAmount: BigInt('0x' + word(4)),
  };
}

function resolveCrossPlatformLocalPath(rawPath) {
  if (!rawPath) return null;
  if (fs.existsSync(rawPath)) return rawPath;
  // Convert WSL /mnt/c/... <-> Windows C:\...
  const wslMatch = String(rawPath).match(/^\/mnt\/([a-zA-Z])\/(.*)$/);
  if (wslMatch) {
    const winPath = `${wslMatch[1].toUpperCase()}:\\${wslMatch[2].replace(/\//g, '\\')}`;
    if (fs.existsSync(winPath)) return winPath;
  }
  const winMatch = String(rawPath).match(/^([a-zA-Z]):[\\/](.*)$/);
  if (winMatch) {
    const wslPath = `/mnt/${winMatch[1].toLowerCase()}/${winMatch[2].replace(/\\/g, '/')}`;
    if (fs.existsSync(wslPath)) return wslPath;
  }
  return rawPath;
}

function loadEvidenceInputs(opts) {
  if (opts.localDir) {
    const baseClean = opts.r2BaseUrl ? opts.r2BaseUrl.replace(/\/+$/, '') : null;
    const entries = [];
    function walk(dir, relPrefix = '') {
      const items = fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
      for (const item of items) {
        const full = path.join(dir, item.name);
        const rel = relPrefix ? `${relPrefix}/${item.name}` : item.name;
        if (item.isDirectory()) {
          walk(full, rel);
        } else if (/\.(pdf|jpe?g|png|webp)$/i.test(item.name)) {
          const encodedRel = rel
            .split('/')
            .map((seg) => encodeURIComponent(seg))
            .join('/');
          entries.push({
            url: baseClean ? `${baseClean}/${encodedRel}` : null,
            fileName: item.name,
            localPath: full,
          });
        }
      }
    }
    walk(opts.localDir);
    if (entries.length === 0) {
      throw new Error(`No evidence files (.pdf/.jpg/.jpeg/.png/.webp) found in ${opts.localDir}`);
    }
    if (opts.writeUrls && baseClean) {
      fs.mkdirSync(path.dirname(path.resolve(opts.writeUrls)), { recursive: true });
      fs.writeFileSync(opts.writeUrls, entries.map((e) => e.url).join('\n') + '\n', 'utf8');
      console.log(`Wrote ${entries.length} R2 URLs -> ${opts.writeUrls}`);
    }
    return entries;
  }

  if (!opts.input) {
    throw new Error('Provide either --input <r2-urls.txt|json|csv> or --local-dir <dir> (private recy-report-evidences or with --r2-base-url).');
  }

  const absInput = path.resolve(opts.input);
  if (!fs.existsSync(absInput)) {
    throw new Error(`Input file not found: ${absInput}`);
  }
  const ext = path.extname(absInput).toLowerCase();
  const raw = fs.readFileSync(absInput, 'utf8');

  if (ext === '.json') {
    const parsed = JSON.parse(raw);
    const list = Array.isArray(parsed) ? parsed : parsed.urls || parsed.evidences || parsed.reports;
    if (!Array.isArray(list)) {
      throw new Error(`JSON input ${absInput} must be an array or object containing urls/evidences/reports.`);
    }
    return list.map((item) => {
      if (typeof item === 'string') return { url: item.trim() };
      return {
        url: String(item.url || item.evidenceUrl || item.r2Url || '').trim(),
        fileName: item.fileName ? String(item.fileName).trim() : undefined,
        recycleDate: item.recycleDate ?? item.recycleDateUnix ?? item.recycleDateIso ?? item.date ?? undefined,
      };
    });
  }

  if (ext === '.csv') {
    const lines = raw
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter((l) => l && !l.startsWith('#'));
    if (lines.length < 2) throw new Error(`CSV input ${absInput} has no data rows.`);
    const header = parseCsvLine(lines[0]).map((h) => h.toLowerCase());
    const urlCol = header.findIndex((h) => ['url', 'r2_url', 'evidence_url', 'evidenceurl', 'r2url'].includes(h));
    if (urlCol === -1) throw new Error(`CSV input ${absInput} needs a "url" (or "r2_url" / "evidence_url") column.`);
    const dateCol = header.findIndex((h) => ['recycledate', 'recycle_date', 'date', 'timestamp'].includes(h));
    const nameCol = header.findIndex((h) => ['filename', 'file_name', 'name'].includes(h));

    return lines.slice(1).map((line) => {
      const cols = parseCsvLine(line);
      return {
        url: cols[urlCol],
        fileName: nameCol >= 0 && cols[nameCol] ? cols[nameCol] : undefined,
        recycleDate: dateCol >= 0 && cols[dateCol] ? cols[dateCol] : undefined,
      };
    });
  }

  // Default: newline-delimited .txt list of R2 public URLs
  return raw
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith('#'))
    .map((url) => ({ url }));
}

function loadReceiptDatesMap(datesFile) {
  const exactMap = new Map();
  const normMap = new Map();
  if (!datesFile || !fs.existsSync(datesFile)) {
    return { exactMap, normMap };
  }
  const raw = JSON.parse(fs.readFileSync(datesFile, 'utf8'));
  const receipts = raw.receipts || raw;
  for (const [fname, meta] of Object.entries(receipts)) {
    if (!meta || typeof meta !== 'object') continue;
    const unix = meta.recycleDateUnix
      ? BigInt(meta.recycleDateUnix)
      : meta.recycleDateIso
      ? BigInt(Math.floor(Date.parse(meta.recycleDateIso) / 1000))
      : null;
    if (!unix || unix <= 0n) continue;
    const rec = {
      unix,
      iso: meta.recycleDateIso || new Date(Number(unix) * 1000).toISOString(),
      source: meta.source || fname,
    };
    exactMap.set(fname.toLowerCase(), rec);
    normMap.set(normalizeLookupKey(fname), rec);
  }
  return { exactMap, normMap };
}

function resolveRecycleDate(entry, fileName, datesMap, chainFallbackSec, latestBlockTs) {
  // 1. Explicit date on JSON/CSV row
  if (entry.recycleDate !== undefined && entry.recycleDate !== null && String(entry.recycleDate).trim() !== '') {
    const val = String(entry.recycleDate).trim();
    const unix = /^\d+$/.test(val) ? BigInt(val) : BigInt(Math.floor(Date.parse(val) / 1000));
    if (unix <= 0n || unix > latestBlockTs) {
      throw new Error(`Explicit recycleDate "${val}" for "${fileName}" is invalid or in the future.`);
    }
    return { unix, iso: new Date(Number(unix) * 1000).toISOString(), source: 'input-row' };
  }

  // 2. Receipt dates JSON lookup
  const exact = datesMap.exactMap.get(fileName.toLowerCase());
  if (exact && exact.unix <= latestBlockTs) {
    return { unix: exact.unix, iso: exact.iso, source: `receipt-date (${exact.source})` };
  }
  const norm = datesMap.normMap.get(normalizeLookupKey(fileName));
  if (norm && norm.unix <= latestBlockTs) {
    return { unix: norm.unix, iso: norm.iso, source: `receipt-date (${norm.source})` };
  }

  // 3. Fallback to current Ethereum Mainnet chain timestamp - 5s
  return {
    unix: chainFallbackSec,
    iso: new Date(Number(chainFallbackSec) * 1000).toISOString(),
    source: 'chain-timestamp-fallback',
  };
}

// ============================================================================
// Live Mainnet Inspection & Attribute Verification
// ============================================================================

async function fetchLiveMainnetContext(rpcUrl, proxyAddress, adminAddress) {
  const [chainIdHex, latestBlock] = await Promise.all([
    rpcRequest(rpcUrl, 'eth_chainId', []),
    rpcRequest(rpcUrl, 'eth_getBlockByNumber', ['latest', false]),
  ]);

  const chainId = Number(BigInt(chainIdHex));
  if (chainId !== ETH_MAINNET_CHAIN_ID) {
    throw new Error(`Refusing to run on chainId ${chainId}; Ethereum Mainnet (chainId 1) is required.`);
  }

  const latestBlockTs = BigInt(latestBlock.timestamp);
  const baseFeeWei = latestBlock.baseFeePerGas ? BigInt(latestBlock.baseFeePerGas) : 1_000_000_000n;

  const [versionHex, nextIdHex, pausedHex, dataAddrHex, recyclerRoleHex] = await Promise.all([
    ethCall(rpcUrl, proxyAddress, SEL.version),
    ethCall(rpcUrl, proxyAddress, SEL.nftNextId),
    ethCall(rpcUrl, proxyAddress, SEL.paused),
    ethCall(rpcUrl, proxyAddress, SEL.dataContract),
    ethCall(rpcUrl, proxyAddress, SEL.RECYCLER_ROLE),
  ]);

  const version = decString(versionHex);
  const nftNextId = decUint(nextIdHex);
  const paused = decBool(pausedHex);
  const dataContract = decAddr(dataAddrHex);
  const recyclerRole = recyclerRoleHex;

  if (paused) {
    throw new Error(`Target RecyReport proxy ${proxyAddress} is currently PAUSED on Ethereum Mainnet.`);
  }

  const hasRecyclerRole = decBool(
    await ethCall(rpcUrl, proxyAddress, SEL.hasRole + padBytes32(recyclerRole) + padAddr(adminAddress))
  );

  const attrAddr = decAddr(await ethCall(rpcUrl, dataContract, SEL.attributes));
  const [materialsHex, typesHex, shapesHex, disposalsHex] = await Promise.all([
    ethCall(rpcUrl, attrAddr, SEL.getMaterials),
    ethCall(rpcUrl, attrAddr, SEL.getRecycleTypes),
    ethCall(rpcUrl, attrAddr, SEL.getRecycleShapes),
    ethCall(rpcUrl, attrAddr, SEL.getDisposalMethods),
  ]);

  const materials = decStringArray(materialsHex);
  const recycleTypes = decStringArray(typesHex);
  const recycleShapes = decStringArray(shapesHex);
  const disposalMethods = decStringArray(disposalsHex);

  const findIndexCI = (arr, target, label) => {
    const normTarget = normalizeAscii(target);
    const idx = arr.findIndex((v, i) => i > 0 && normalizeAscii(v) === normTarget);
    if (idx === -1) {
      throw new Error(
        `Required ${label} "${target}" not found on-chain in RecyReportAttributes (${attrAddr}). Live values: ${arr.join(', ')}`
      );
    }
    return idx;
  };

  const recycleTypeId = findIndexCI(recycleTypes, TARGET_RECYCLE_TYPE_NAME, 'recycleType');
  const recycleShapeId = findIndexCI(recycleShapes, TARGET_RECYCLE_SHAPE_NAME, 'recycleShape');
  const disposalMethodId = findIndexCI(disposalMethods, TARGET_DISPOSAL_METHOD_NAME, 'disposalMethod');

  return {
    chainId,
    latestBlockNumber: Number(BigInt(latestBlock.number)),
    latestBlockTs,
    baseFeeWei,
    proxyAddress,
    version,
    nftNextId,
    dataContract,
    attributesAddress: attrAddr,
    hasRecyclerRole,
    materials,
    recycleTypes,
    recycleShapes,
    disposalMethods,
    recycleTypeId,
    recycleShapeId,
    disposalMethodId,
  };
}

// ============================================================================
// Optional ethers v6 Dynamic Loader (for --mode broadcast / --mode sync-evidence)
// ============================================================================

async function loadEthers() {
  const candidates = [];
  if (process.env.ETHERS_MODULE_PATH) {
    candidates.push(pathToFileURL(path.resolve(process.env.ETHERS_MODULE_PATH)).href);
  }
  candidates.push('ethers');

  for (const spec of candidates) {
    try {
      const mod = await import(spec);
      if (mod?.ethers || mod?.Wallet) return mod.ethers || mod;
    } catch {}
  }
  return null;
}

// ============================================================================
// CLI Argument Parser
// ============================================================================

function parseArgs(argv) {
  const opts = {
    mode: 'safe',
    input: null,
    localDir: null,
    r2BaseUrl: null,
    r2Bucket: DEFAULT_R2_BUCKET,
    writeUrls: null,
    datesFile: fs.existsSync(DEFAULT_DATES_FILE) ? DEFAULT_DATES_FILE : null,
    proxy: null,
    admin: null,
    rpcUrl: DEFAULT_RPC_URL,
    outDir: DEFAULT_OUT_DIR,
    prefix: 'cooperguary-solos-reports',
    chunkSize: 20,
    skipInvalid: false,
    skipSimulation: false,
    confirmMainnet: false,
    confirmR2Upload: false,
    skipOnchainCheck: false,
    tokenIdOffset: 0,
    resumeManifest: null,
    manifest: null,
    apiUrl: DEFAULT_EVIDENCE_API,
    usePredictedIds: false,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`Missing value for flag ${a}`);
      return argv[++i];
    };
    switch (a) {
      case '--help':
      case '-h':
        opts.help = true;
        break;
      case '--mode':
        opts.mode = next().toLowerCase();
        break;
      case '--input':
      case '-i':
        opts.input = next();
        break;
      case '--local-dir':
        opts.localDir = next();
        break;
      case '--r2-base-url':
        opts.r2BaseUrl = next();
        break;
      case '--r2-bucket':
        opts.r2Bucket = next();
        break;
      case '--write-urls':
        opts.writeUrls = next();
        break;
      case '--dates-file':
        opts.datesFile = next();
        break;
      case '--no-dates-file':
        opts.datesFile = null;
        break;
      case '--proxy':
        opts.proxy = next();
        break;
      case '--admin':
        opts.admin = next();
        break;
      case '--rpc-url':
        opts.rpcUrl = next();
        break;
      case '--out-dir':
        opts.outDir = next();
        break;
      case '--prefix':
        opts.prefix = next();
        break;
      case '--chunk-size':
        opts.chunkSize = Number(next());
        break;
      case '--skip-invalid':
        opts.skipInvalid = true;
        break;
      case '--skip-simulation':
        opts.skipSimulation = true;
        break;
      case '--confirm-mainnet':
        opts.confirmMainnet = true;
        break;
      case '--confirm-r2-upload':
        opts.confirmR2Upload = true;
        break;
      case '--skip-onchain-check':
        opts.skipOnchainCheck = true;
        break;
      case '--token-id-offset':
        opts.tokenIdOffset = Number(next());
        break;
      case '--resume':
        opts.resumeManifest = next();
        break;
      case '--manifest':
        opts.manifest = next();
        break;
      case '--api-url':
        opts.apiUrl = next();
        break;
      case '--use-predicted-ids':
        opts.usePredictedIds = true;
        break;
      default:
        throw new Error(`Unknown CLI option: ${a}`);
    }
  }
  return opts;
}

function printHelp() {
  console.log(`
Recy Network — Admin Batch Deployer for Recy Reports (Ethereum Mainnet)

Usage:
  node mainnet/scripts/deploy-recy-reports-from-r2.mjs [options]

Modes (--mode):
  safe              (default) Generate chunked Gnosis Safe Transaction Builder JSON batches
                    for PROTOCOL_SAFE + Foundry plan JSON + tokenId-to-R2 manifest JSON.
  plan              Generate Foundry plan JSON + manifest JSON for forge script EOA broadcast.
  broadcast         Direct EOA broadcast via ethers v6 using ADMIN_PRIVATE_KEY env var
                    (dry-run by default; pass --confirm-mainnet to send real Mainnet txs).
  upload-r2-private Upload local evidence files + manifest.json directly into private R2 bucket
                    recy-report-evidences under reports/1/<proxy>/<tokenId>/ via Wrangler CLI
                    (dry-run by default; pass --confirm-r2-upload to write to Cloudflare R2).
  sync-evidence     Upload evidences via POST /api/evidence using an EOA holding RECYCLER_ROLE
                    (reads from localPath if present, otherwise fetches evidenceUrl).

Input options:
  --input <path>        File with Cloudflare R2 public URLs (.txt, .json, or .csv)
  --local-dir <dir>     Local evidence directory to scan recursively. Omit --r2-base-url to target
                        private bucket recy-report-evidences (/api/evidence?key=reports/1/...).
  --r2-bucket <name>    Private R2 bucket name (default: recy-report-evidences)
  --r2-base-url <url>   Optional public Cloudflare R2 prefix used with --local-dir
  --write-urls <path>   Optional: save generated URL / key list when using --local-dir
  --dates-file <path>   Weighing dates JSON (default: mainnet/data/cooperguary-solos-receipt-dates.json)
  --no-dates-file       Disable receipt dates lookup (use current chain timestamp for all reports)

Network & Contract options:
  --proxy <addr>        Target RecyReport proxy (default: Genesis Proxy from v2-hardened manifest)
  --admin <addr>        Admin address for Recycler & Generator (default: PROTOCOL_SAFE 0xC33B...6D1b)
  --rpc-url <url>       Ethereum Mainnet RPC (default: ETH_MAINNET_RPC_URL or publicnode)
  --chunk-size <n>      Transactions per Safe batch (default: 20)
  --out-dir <dir>       Output directory (default: mainnet/deployments)
  --prefix <name>       Output file prefix (default: cooperguary-solos-reports)
  --skip-invalid        Skip evidence filenames containing "invalid"
  --skip-simulation     Skip per-tx eth_call / eth_estimateGas pre-flight simulation

Broadcast / R2 Upload options:
  --confirm-mainnet     Required to send live Ethereum Mainnet transactions in --mode broadcast
  --confirm-r2-upload   Required to write objects to Cloudflare R2 in --mode upload-r2-private
  --skip-onchain-check  Skip verifying minted on-chain tokenId/wasteAmount before private R2 upload
  --token-id-offset <n> Shift predicted tokenIds by +n in --mode upload-r2-private (default: 0)
  --resume <manifest>   Resume an interrupted broadcast using an existing manifest JSON
  --manifest <path>     Manifest JSON path for --mode upload-r2-private or --mode sync-evidence
  --api-url <url>       Evidence API endpoint for --mode sync-evidence (default: https://app.recy.life/api/evidence)
  --use-predicted-ids   In --mode sync-evidence, use predictedTokenId (e.g. after Safe execution)
`);
}

// ============================================================================
// Mode: upload-r2-private (Direct Private Upload to recy-report-evidences via Wrangler)
// ============================================================================

async function runUploadR2Private(opts) {
  const manifestPath = path.resolve(
    opts.manifest || path.join(opts.outDir, `${opts.prefix}-manifest.json`)
  );
  if (!fs.existsSync(manifestPath)) {
    throw new Error(`Manifest not found: ${manifestPath}`);
  }
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  const bucket = opts.r2Bucket || manifest.r2Bucket || DEFAULT_R2_BUCKET;
  const proxyLower = manifest.proxyAddress.toLowerCase();
  const uploaderLower = (opts.admin || manifest.adminAddress || DEFAULT_PROTOCOL_SAFE).toLowerCase();
  const offset = Number.isFinite(opts.tokenIdOffset) ? Math.trunc(opts.tokenIdOffset) : 0;

  console.log(`\n=== Private Cloudflare R2 Upload (${bucket}) ===`);
  console.log(`  Manifest        : ${manifestPath}`);
  console.log(`  Proxy           : ${proxyLower}`);
  console.log(`  Uploader field  : ${uploaderLower}`);
  console.log(`  Reports         : ${manifest.reports.length}`);
  console.log(`  On-chain verify : ${opts.skipOnchainCheck ? 'SKIPPED (--skip-onchain-check)' : 'ENABLED (ownerOf + info match)'}`);
  console.log(`  Execution mode  : ${opts.confirmR2Upload ? 'LIVE UPLOAD (--confirm-r2-upload)' : 'DRY-RUN (add --confirm-r2-upload to write to R2)'}`);

  const uploadPlan = [];
  for (const rep of manifest.reports) {
    if (rep.r2PrivateUpload?.ok) {
      console.log(`  [skip] #${rep.r2PrivateUpload.tokenId} already uploaded (${rep.r2PrivateUpload.key})`);
      continue;
    }

    const baseId = rep.mintedTokenId !== null && rep.mintedTokenId !== undefined
      ? BigInt(rep.mintedTokenId)
      : BigInt(rep.predictedTokenId) + BigInt(offset);
    const tokenId = baseId.toString();

    const localFile = resolveCrossPlatformLocalPath(rep.localPath);
    if (!localFile || !fs.existsSync(localFile)) {
      throw new Error(
        `Local evidence file missing for report #${rep.index} (${rep.fileName}): ${rep.localPath || '(no localPath in manifest)'}. ` +
          'Re-generate manifest with --local-dir first.'
      );
    }

    if (!opts.skipOnchainCheck) {
      let infoHex;
      try {
        await ethCall(opts.rpcUrl, proxyLower, SEL.ownerOf + padUint(tokenId));
        infoHex = await ethCall(opts.rpcUrl, proxyLower, SEL.info + padUint(tokenId));
      } catch (err) {
        throw new Error(
          `On-chain verification failed for tokenId #${tokenId} (${rep.fileName}). ` +
            'Execute the Safe batches on Ethereum Mainnet first, or pass --skip-onchain-check to pre-stage. ' +
            `(${err?.message || err})`
        );
      }
      const onChain = decodeRecyInfo(infoHex);
      if (onChain.wasteAmount !== BigInt(rep.wasteAmountMg)) {
        throw new Error(
          `On-chain mismatch at tokenId #${tokenId} for "${rep.fileName}": ` +
            `on-chain wasteAmount=${onChain.wasteAmount} mg != manifest ${rep.wasteAmountMg} mg. ` +
            'Check whether tokenId shifted (use --token-id-offset) before uploading!'
        );
      }
      if (onChain.recycleDate !== BigInt(rep.recycleDate)) {
        throw new Error(
          `On-chain mismatch at tokenId #${tokenId} for "${rep.fileName}": ` +
            `on-chain recycleDate=${onChain.recycleDate} != manifest ${rep.recycleDate}.`
        );
      }
    }

    const bytes = fs.readFileSync(localFile);
    const sha256 = sha256BufferHex(bytes);
    const mimeType = mimeTypeFromFileName(rep.fileName);
    const safeName = sanitizeEvidenceFileName(rep.fileName);
    const tsSec = Math.floor(Date.now() / 1000);
    const objectKey = `reports/${ETH_MAINNET_CHAIN_ID}/${proxyLower}/${tokenId}/primary-${tsSec}-${safeName}`;
    const manifestKey = `reports/${ETH_MAINNET_CHAIN_ID}/${proxyLower}/${tokenId}/manifest.json`;
    const apiUrl = `/api/evidence?key=${encodeURIComponent(objectKey)}`;

    const reportManifestPayload = {
      primary: {
        key: objectKey,
        url: apiUrl,
        fileName: safeName,
        mimeType,
        sha256,
        size: bytes.length,
        timestamp: tsSec,
        uploader: uploaderLower,
      },
      additional: [],
    };

    uploadPlan.push({
      rep,
      tokenId,
      localFile,
      mimeType,
      sha256,
      size: bytes.length,
      objectKey,
      manifestKey,
      apiUrl,
      reportManifestPayload,
    });
  }

  console.log(`\nPrepared ${uploadPlan.length} private R2 uploads (${uploadPlan.length * 2} objects including manifest.json).`);
  if (uploadPlan.length === 0) return;

  if (!opts.confirmR2Upload) {
    console.log('\nSample upload targets (first 5):');
    for (const item of uploadPlan.slice(0, 5)) {
      console.log(`  tokenId #${item.tokenId} -> ${bucket}/${item.objectKey}`);
      console.log(`           manifest -> ${bucket}/${item.manifestKey}`);
    }
    console.log('\n[DRY-RUN] No objects written. Authenticate with `npx wrangler login` and re-run with --confirm-r2-upload.');
    return;
  }

  const npxCmd = process.platform === 'win32' ? 'npx.cmd' : 'npx';
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'recy-r2-manifests-'));
  let uploaded = 0;

  try {
    for (const item of uploadPlan) {
      // 1. Upload primary evidence binary
      execFileSync(
        npxCmd,
        [
          'wrangler',
          'r2',
          'object',
          'put',
          `${bucket}/${item.objectKey}`,
          '--file',
          item.localFile,
          '--content-type',
          item.mimeType,
          '--remote',
        ],
        { stdio: 'inherit' }
      );

      // 2. Upload per-token manifest.json read by functions/api/evidence.js
      const tmpManifestFile = path.join(tmpDir, `manifest-${item.tokenId}.json`);
      fs.writeFileSync(tmpManifestFile, JSON.stringify(item.reportManifestPayload), 'utf8');
      execFileSync(
        npxCmd,
        [
          'wrangler',
          'r2',
          'object',
          'put',
          `${bucket}/${item.manifestKey}`,
          '--file',
          tmpManifestFile,
          '--content-type',
          'application/json',
          '--remote',
        ],
        { stdio: 'inherit' }
      );

      item.rep.mintedTokenId = item.rep.mintedTokenId ?? item.tokenId;
      item.rep.evidenceUrl = item.apiUrl;
      item.rep.r2Bucket = bucket;
      item.rep.r2ObjectKey = item.objectKey;
      item.rep.r2ManifestKey = item.manifestKey;
      item.rep.r2PrivateUpload = {
        ok: true,
        bucket,
        tokenId: item.tokenId,
        key: item.objectKey,
        manifestKey: item.manifestKey,
        apiUrl: item.apiUrl,
        sha256: item.sha256,
        size: item.size,
        uploadedAt: new Date().toISOString(),
      };
      fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + '\n', 'utf8');
      uploaded++;
      console.log(`  [uploaded ${uploaded}/${uploadPlan.length}] tokenId #${item.tokenId} -> ${bucket}/${item.objectKey}`);
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  console.log(`\nPrivate R2 upload complete: ${uploaded} reports linked in ${bucket}. Updated ${manifestPath}`);
}

// ============================================================================
// Mode: sync-evidence (Optional Post-Mint Upload to Recy App /api/evidence)
// ============================================================================

async function runSyncEvidence(opts) {
  const manifestPath = path.resolve(
    opts.manifest || path.join(opts.outDir, `${opts.prefix}-manifest.json`)
  );
  if (!fs.existsSync(manifestPath)) {
    throw new Error(`Manifest not found: ${manifestPath}`);
  }
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  const pk = (process.env.UPLOADER_PRIVATE_KEY || process.env.ADMIN_PRIVATE_KEY || '').trim();
  if (!pk) {
    throw new Error('Set UPLOADER_PRIVATE_KEY (or ADMIN_PRIVATE_KEY) in environment to sign /api/evidence auth.');
  }

  const ethers = await loadEthers();
  if (!ethers) {
    throw new Error(
      'ethers v6 is required for --mode sync-evidence (to sign EIP-191 evidence auth). Install ethers or set ETHERS_MODULE_PATH.'
    );
  }

  const wallet = new ethers.Wallet(pk);
  const walletLower = wallet.address.toLowerCase();
  const proxyLower = manifest.proxyAddress.toLowerCase();

  // Reuse one 2-hour EIP-191 direct scope auth signature matching functions/api/evidence.js
  const ts = Math.floor(Date.now() / 1000);
  const challenge = [
    'Recy Network Evidence Access Authorization',
    `Chain ID: ${ETH_MAINNET_CHAIN_ID}`,
    'Scope: direct',
    `Wallet: ${walletLower}`,
    `Timestamp: ${ts}`,
  ].join('\n');
  const sig = await wallet.signMessage(challenge);

  console.log(`Syncing ${manifest.reports.length} evidence files to ${opts.apiUrl} as ${wallet.address}...`);

  let synced = 0;
  for (const rep of manifest.reports) {
    if (rep.evidenceApiSync?.ok) {
      console.log(`  [skip] #${rep.mintedTokenId ?? rep.predictedTokenId} already synced`);
      continue;
    }
    const tokenId = rep.mintedTokenId ?? (opts.usePredictedIds ? rep.predictedTokenId : null);
    if (tokenId === null || tokenId === undefined) {
      throw new Error(
        `Report index ${rep.index} (${rep.fileName}) has no mintedTokenId. Broadcast first or pass --use-predicted-ids after verifying Safe execution.`
      );
    }

    // Verify token exists on-chain before uploading evidence
    await ethCall(opts.rpcUrl, proxyLower, SEL.ownerOf + padUint(tokenId));

    let fileBytes;
    const localFile = resolveCrossPlatformLocalPath(rep.localPath);
    if (localFile && fs.existsSync(localFile)) {
      fileBytes = fs.readFileSync(localFile);
    } else if (/^https?:\/\//i.test(String(rep.evidenceUrl || ''))) {
      const fetchRes = await fetch(rep.evidenceUrl);
      if (!fetchRes.ok) {
        throw new Error(`Failed to fetch R2 URL (${fetchRes.status}): ${rep.evidenceUrl}`);
      }
      fileBytes = Buffer.from(await fetchRes.arrayBuffer());
    } else {
      throw new Error(
        `Neither localPath (${rep.localPath || 'none'}) nor HTTP evidenceUrl (${rep.evidenceUrl || 'none'}) is readable for ${rep.fileName}.`
      );
    }
    const mimeType = mimeTypeFromFileName(rep.fileName);

    const fd = new FormData();
    fd.append('file', new Blob([fileBytes], { type: mimeType }), rep.fileName);
    fd.append('proxy', proxyLower);
    fd.append('tokenId', String(tokenId));
    fd.append('kind', 'primary');
    fd.append('uploader', walletLower);
    fd.append('wallet', walletLower);
    fd.append('ts', String(ts));
    fd.append('sig', sig);

    const upRes = await fetch(opts.apiUrl, { method: 'POST', body: fd });
    const upJson = await upRes.json().catch(() => null);
    if (!upRes.ok || !upJson?.ok) {
      throw new Error(`Upload failed for tokenId ${tokenId} (${rep.fileName}): HTTP ${upRes.status} ${JSON.stringify(upJson)}`);
    }

    rep.evidenceApiSync = {
      ok: true,
      tokenId: String(tokenId),
      key: upJson.entry?.key,
      apiUrl: upJson.entry?.url,
      sha256: upJson.entry?.sha256,
      syncedAt: new Date().toISOString(),
    };
    fs.writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + '\n', 'utf8');
    synced++;
    console.log(`  [ok] tokenId #${tokenId} <- ${rep.fileName} (${upJson.entry?.key})`);
  }

  console.log(`Evidence sync complete: ${synced} uploaded. Updated ${manifestPath}`);
}

// ============================================================================
// Main Orchestrator
// ============================================================================

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    printHelp();
    return;
  }

  if (!['safe', 'plan', 'broadcast', 'upload-r2-private', 'sync-evidence'].includes(opts.mode)) {
    throw new Error(`Unsupported --mode "${opts.mode}". Expected: safe | plan | broadcast | upload-r2-private | sync-evidence.`);
  }

  if (opts.mode === 'upload-r2-private') {
    await runUploadR2Private(opts);
    return;
  }

  if (opts.mode === 'sync-evidence') {
    await runSyncEvidence(opts);
    return;
  }

  // Load default Genesis Proxy from mainnet v2 manifest
  let defaultProxy = DEFAULT_GENESIS_PROXY;
  if (fs.existsSync(DEFAULT_V2_MANIFEST)) {
    const v2 = JSON.parse(fs.readFileSync(DEFAULT_V2_MANIFEST, 'utf8'));
    if (v2.genesisReportProxy) defaultProxy = v2.genesisReportProxy;
  }
  const proxyAddress = opts.proxy || defaultProxy;
  if (!isValidAddress(proxyAddress)) throw new Error(`Invalid --proxy address: ${proxyAddress}`);

  // Determine admin address (Recycler & Waste Generator)
  let adminAddress = opts.admin || DEFAULT_PROTOCOL_SAFE;
  let broadcastWallet = null;
  let ethersLib = null;

  if (opts.mode === 'broadcast') {
    ethersLib = await loadEthers();
    const pk = (process.env.ADMIN_PRIVATE_KEY || '').trim();
    if (ethersLib && pk) {
      const provider = new ethersLib.JsonRpcProvider(opts.rpcUrl, ETH_MAINNET_CHAIN_ID, { staticNetwork: true });
      broadcastWallet = new ethersLib.Wallet(pk, provider);
      if (opts.admin && opts.admin.toLowerCase() !== broadcastWallet.address.toLowerCase()) {
        throw new Error(
          `--admin (${opts.admin}) does not match ADMIN_PRIVATE_KEY signer (${broadcastWallet.address}). ` +
            'Because Recycler == Waste Generator == Admin (msg.sender == _generator), they must match.'
        );
      }
      adminAddress = broadcastWallet.address;
    } else if (!opts.admin) {
      throw new Error(
        'In --mode broadcast without ethers/ADMIN_PRIVATE_KEY loaded, specify --admin <EOA_ADDRESS> (or use --mode plan + forge script).'
      );
    }
  }
  if (!isValidAddress(adminAddress)) throw new Error(`Invalid --admin address: ${adminAddress}`);

  // 1. Live Ethereum Mainnet pre-flight check
  console.log(`\nConnecting to Ethereum Mainnet (${opts.rpcUrl})...`);
  const live = await fetchLiveMainnetContext(opts.rpcUrl, proxyAddress, adminAddress);
  const chainFallbackSec = live.latestBlockTs > 5n ? live.latestBlockTs - 5n : 1n;

  console.log('=== Live Ethereum Mainnet State ===');
  console.log(`  Block Number       : ${live.latestBlockNumber} (baseFee ${(Number(live.baseFeeWei) / 1e9).toFixed(4)} gwei)`);
  console.log(`  RecyReport Proxy   : ${live.proxyAddress} (v${live.version}, nftNextId=${live.nftNextId})`);
  console.log(`  Attributes Registry: ${live.attributesAddress}`);
  console.log(`  Admin (Rec & Gen)  : ${adminAddress} (has RECYCLER_ROLE: ${live.hasRecyclerRole})`);
  console.log(
    `  Fixed Rules        : recycleType=${live.recycleTypeId} (${live.recycleTypes[live.recycleTypeId]}), ` +
      `recycleShape=${live.recycleShapeId} (${live.recycleShapes[live.recycleShapeId]}), ` +
      `disposalMethod=${live.disposalMethodId} (${live.disposalMethods[live.disposalMethodId]})`
  );

  // Verify canonical material IDs match live on-chain strings
  for (const [, cfg] of CANONICAL_MATERIAL_MAP.entries()) {
    const liveName = live.materials[cfg.materialId];
    if (!liveName || normalizeAscii(liveName) !== normalizeAscii(cfg.expectedOnChain)) {
      throw new Error(
        `On-chain material[${cfg.materialId}] is "${liveName}", expected "${cfg.expectedOnChain}". Aborting for safety.`
      );
    }
  }

  // 2. Load R2 evidence URLs and receipt weighing dates
  const rawEntries = loadEvidenceInputs(opts);
  const datesMap = loadReceiptDatesMap(opts.datesFile);

  const reports = [];
  let totalWeightMg = 0n;
  let skippedInvalidCount = 0;

  for (let i = 0; i < rawEntries.length; i++) {
    const entry = rawEntries[i];
    const fileName = entry.fileName || extractFileNameFromR2Url(entry.url);
    const parsed = parseEvidenceFileName(fileName, live.materials);

    if (opts.skipInvalid && parsed.isInvalidEvidence) {
      skippedInvalidCount++;
      continue;
    }

    const rDate = resolveRecycleDate(entry, fileName, datesMap, chainFallbackSec, live.latestBlockTs);
    const calldata = encodeMintRecyReportResult({
      generator: adminAddress,
      recycleDate: rDate.unix,
      wasteAmountMg: parsed.totalWasteMg,
      materials: [parsed.materialId],
      materialAmountsMg: [parsed.totalWasteMg],
      recycleTypes: [live.recycleTypeId],
      recycleShapes: [live.recycleShapeId],
      disposalMethod: live.disposalMethodId,
    });

    const idx = reports.length;
    const predictedTokenId = (live.nftNextId + BigInt(idx)).toString();
    const proxyLower = live.proxyAddress.toLowerCase();
    const isPrivateR2 = Boolean(entry.localPath && !entry.url);
    let evidenceUrl = entry.url;
    let r2Bucket = null;
    let r2ObjectKey = null;
    let r2ManifestKey = null;
    let safeFileName = sanitizeEvidenceFileName(parsed.fileName);
    let mimeType = mimeTypeFromFileName(parsed.fileName);
    let fileSize = null;
    let fileSha256 = null;

    if (entry.localPath && fs.existsSync(entry.localPath)) {
      const buf = fs.readFileSync(entry.localPath);
      fileSize = buf.length;
      fileSha256 = sha256BufferHex(buf);
    }

    if (isPrivateR2) {
      r2Bucket = opts.r2Bucket || DEFAULT_R2_BUCKET;
      const keyTs = Math.floor(Date.now() / 1000);
      r2ObjectKey = `reports/${ETH_MAINNET_CHAIN_ID}/${proxyLower}/${predictedTokenId}/primary-${keyTs}-${safeFileName}`;
      r2ManifestKey = `reports/${ETH_MAINNET_CHAIN_ID}/${proxyLower}/${predictedTokenId}/manifest.json`;
      evidenceUrl = `/api/evidence?key=${encodeURIComponent(r2ObjectKey)}`;
    }

    totalWeightMg += parsed.totalWasteMg;
    reports.push({
      index: idx + 1,
      predictedTokenId,
      mintedTokenId: null,
      txHash: null,
      blockNumber: null,
      evidenceUrl,
      localPath: entry.localPath || null,
      r2Bucket,
      r2ObjectKey,
      r2ManifestKey,
      safeFileName,
      mimeType,
      size: fileSize,
      sha256: fileSha256,
      fileName: parsed.fileName,
      wasteCategory: parsed.wasteCategory,
      materialId: parsed.materialId,
      onChainMaterialName: live.materials[parsed.materialId],
      weightKg: parsed.totalWeightKg,
      wasteAmountMg: parsed.totalWasteMg.toString(),
      parsedWeightTerms: parsed.weightMatches.map((w) => w.raw),
      recycleTypeId: live.recycleTypeId,
      recycleTypeName: live.recycleTypes[live.recycleTypeId],
      recycleShapeId: live.recycleShapeId,
      recycleShapeName: live.recycleShapes[live.recycleShapeId],
      disposalMethodId: live.disposalMethodId,
      disposalMethodName: live.disposalMethods[live.disposalMethodId],
      recycler: adminAddress,
      generator: adminAddress,
      recycleDate: rDate.unix.toString(),
      recycleDateIso: rDate.iso,
      recycleDateSource: rDate.source,
      isInvalidEvidence: parsed.isInvalidEvidence,
      estimatedGas: null,
      safeBatchFile: null,
      calldata,
    });
  }

  if (reports.length === 0) {
    throw new Error('Zero reports left to deploy after filtering.');
  }

  if (opts.writeUrls && opts.localDir && !opts.r2BaseUrl) {
    fs.mkdirSync(path.dirname(path.resolve(opts.writeUrls)), { recursive: true });
    fs.writeFileSync(opts.writeUrls, reports.map((r) => r.evidenceUrl).join('\n') + '\n', 'utf8');
    console.log(`Wrote ${reports.length} private /api/evidence paths -> ${opts.writeUrls}`);
  }

  // Summary by category
  const byCat = {};
  for (const r of reports) {
    if (!byCat[r.wasteCategory]) byCat[r.wasteCategory] = { count: 0, kg: 0, materialId: r.materialId, onChain: r.onChainMaterialName };
    byCat[r.wasteCategory].count++;
    byCat[r.wasteCategory].kg += r.weightKg;
  }

  console.log(`\n=== Parsed ${reports.length} Evidence Reports (skipped invalid: ${skippedInvalidCount}) ===`);
  for (const [cat, stats] of Object.entries(byCat)) {
    console.log(
      `  ${cat.padEnd(10)} -> material[${stats.materialId}] (${stats.onChain.padEnd(7)}) : ` +
        `${String(stats.count).padStart(2)} reports | ${stats.kg.toLocaleString('en-US')} kg (${(BigInt(Math.round(stats.kg)) * 1_000_000n).toLocaleString('en-US')} mg)`
    );
  }
  console.log(`  TOTAL      : ${reports.length} reports | ${(Number(totalWeightMg) / 1_000_000).toLocaleString('en-US')} kg (${totalWeightMg.toLocaleString('en-US')} mg)`);

  // 3. Pre-flight live simulation (eth_call + eth_estimateGas)
  let totalEstimatedGas = 0n;
  if (!opts.skipSimulation) {
    if (!live.hasRecyclerRole) {
      console.warn(
        `\nWARNING: ${adminAddress} does NOT currently hold RECYCLER_ROLE on ${live.proxyAddress}. ` +
          'Skipping live eth_call simulation (grant RECYCLER_ROLE before broadcasting).'
      );
    } else {
      console.log(`\nSimulating all ${reports.length} mintRecyReportResult calls on live Ethereum Mainnet...`);
      const CONCURRENCY = 8;
      for (let i = 0; i < reports.length; i += CONCURRENCY) {
        const slice = reports.slice(i, i + CONCURRENCY);
        await Promise.all(
          slice.map(async (rep) => {
            await ethCall(opts.rpcUrl, live.proxyAddress, rep.calldata, adminAddress);
            const gas = await ethEstimateGas(opts.rpcUrl, live.proxyAddress, rep.calldata, adminAddress);
            rep.estimatedGas = gas.toString();
            totalEstimatedGas += gas;
          })
        );
      }
      const priorityWei = 100_000_000n; // 0.1 gwei tip
      const estCostEth = (Number(totalEstimatedGas) * Number(live.baseFeeWei + priorityWei)) / 1e18;
      console.log(
        `  All ${reports.length} eth_call simulations PASSED! Total est. gas: ${totalEstimatedGas.toLocaleString('en-US')} (~${estCostEth.toFixed(6)} ETH at live baseFee + 0.1 gwei)`
      );
    }
  }

  // 4. Write Foundry-compatible deployment plan JSON (used by DeployRecyReportsBatch.s.sol)
  fs.mkdirSync(opts.outDir, { recursive: true });
  const planPath = path.join(opts.outDir, `${opts.prefix}-plan.json`);
  const planJson = {
    chainId: ETH_MAINNET_CHAIN_ID,
    generatedAt: new Date().toISOString(),
    proxy: live.proxyAddress,
    admin: adminAddress,
    recycleTypeId: live.recycleTypeId,
    recycleShapeId: live.recycleShapeId,
    disposalMethodId: live.disposalMethodId,
    reportCount: reports.length,
    totalWasteAmountMg: totalWeightMg.toString(),
    evidenceUrls: reports.map((r) => r.evidenceUrl),
    fileNames: reports.map((r) => r.fileName),
    materialIds: reports.map((r) => r.materialId),
    wasteAmountsMg: reports.map((r) => r.wasteAmountMg),
    recycleDates: reports.map((r) => r.recycleDate),
  };
  fs.writeFileSync(planPath, JSON.stringify(planJson, null, 2) + '\n', 'utf8');
  console.log(`\nWrote Foundry deployment plan -> ${planPath}`);

  // 5. Mode-specific outputs / execution
  const safeBatchPaths = [];
  if (opts.mode === 'safe') {
    const chunkSize = Math.max(1, Math.trunc(opts.chunkSize));
    const totalChunks = Math.ceil(reports.length / chunkSize);

    for (let c = 0; c < totalChunks; c++) {
      const slice = reports.slice(c * chunkSize, (c + 1) * chunkSize);
      const batchGas = slice.reduce((acc, r) => acc + BigInt(r.estimatedGas || '280000'), 0n);
      if (batchGas > EIP_7825_TX_GAS_CAP) {
        console.warn(
          `WARNING: Safe batch ${c + 1}/${totalChunks} est. gas (${batchGas}) exceeds EIP-7825 16.77M cap. Reduce --chunk-size.`
        );
      }

      const fileName = `${opts.prefix}-safe-batch-${c + 1}-of-${totalChunks}.json`;
      const outPath = path.join(opts.outDir, fileName);

      const txs = slice.map((r) => {
        r.safeBatchFile = fileName;
        return {
          to: live.proxyAddress,
          value: '0',
          data: r.calldata,
          contractMethod: null,
          contractInputsValues: null,
        };
      });

      const firstId = slice[0].predictedTokenId;
      const lastId = slice[slice.length - 1].predictedTokenId;
      const batchObj = makeSafeBatch({
        safeAddress: adminAddress,
        name: `Recy Reports Batch ${c + 1}/${totalChunks} (${opts.prefix})`,
        description:
          `Mints ${slice.length} RecyReport NFTs (predicted IDs #${firstId}-#${lastId}) on Genesis Proxy ${live.proxyAddress}. ` +
          `Recycler & Generator = Admin (${adminAddress}); Shape = Scraps (${live.recycleShapeId}); ` +
          `Type = Mechanical Recycling (${live.recycleTypeId}); Disposal = Recycling (${live.disposalMethodId}).`,
        transactions: txs,
      });

      fs.writeFileSync(outPath, JSON.stringify(batchObj, null, 2) + '\n', 'utf8');
      safeBatchPaths.push(outPath);
      console.log(
        `Wrote Safe batch ${c + 1}/${totalChunks} (${slice.length} txs, est. gas ${batchGas.toLocaleString('en-US')}) -> ${outPath}`
      );
    }
  }

  // Write tokenId -> R2 URL manifest JSON
  const manifestPath = path.join(opts.outDir, `${opts.prefix}-manifest.json`);
  const manifestObj = {
    schemaVersion: '1.0',
    chainId: ETH_MAINNET_CHAIN_ID,
    generatedAt: new Date().toISOString(),
    mode: opts.mode,
    proxyAddress: live.proxyAddress,
    proxyVersion: live.version,
    attributesAddress: live.attributesAddress,
    adminAddress,
    r2Bucket: opts.localDir && !opts.r2BaseUrl ? opts.r2Bucket || DEFAULT_R2_BUCKET : null,
    evidenceAccessMode: opts.localDir && !opts.r2BaseUrl ? 'private-wallet-signed' : 'public-r2-url',
    nftNextIdAtGeneration: live.nftNextId.toString(),
    fixedParameters: {
      recycleTypeId: live.recycleTypeId,
      recycleTypeName: live.recycleTypes[live.recycleTypeId],
      recycleShapeId: live.recycleShapeId,
      recycleShapeName: live.recycleShapes[live.recycleShapeId],
      disposalMethodId: live.disposalMethodId,
      disposalMethodName: live.disposalMethods[live.disposalMethodId],
    },
    totalReports: reports.length,
    totalWeightKg: Number(totalWeightMg) / 1_000_000,
    totalWasteAmountMg: totalWeightMg.toString(),
    totalEstimatedGas: totalEstimatedGas.toString(),
    safeBatchFiles: safeBatchPaths.map((p) => path.basename(p)),
    reports,
  };
  fs.writeFileSync(manifestPath, JSON.stringify(manifestObj, null, 2) + '\n', 'utf8');
  console.log(`Wrote tokenId-to-R2-URL manifest -> ${manifestPath}`);

  // 6. Direct EOA Broadcast Mode
  if (opts.mode === 'broadcast') {
    if (!ethersLib || !broadcastWallet) {
      console.log('\nDirect JS broadcast requires ethers v6 + ADMIN_PRIVATE_KEY env var.');
      console.log('You can broadcast the exact generated Foundry plan directly with Foundry:');
      console.log(
        `  REPORTS_PLAN_PATH="${planPath}" forge script mainnet/scripts/DeployRecyReportsBatch.s.sol:DeployRecyReportsBatch ` +
          '--rpc-url "$ETH_MAINNET_RPC_URL" --private-key "$ADMIN_PRIVATE_KEY" --broadcast'
      );
      return;
    }

    if (!live.hasRecyclerRole) {
      throw new Error(
        `Broadcaster ${broadcastWallet.address} does NOT hold RECYCLER_ROLE on ${live.proxyAddress}. ` +
          'Grant RECYCLER_ROLE via PROTOCOL_SAFE first.'
      );
    }

    // Optional resume support
    const completedUrls = new Map();
    if (opts.resumeManifest && fs.existsSync(opts.resumeManifest)) {
      const prev = JSON.parse(fs.readFileSync(opts.resumeManifest, 'utf8'));
      for (const pr of prev.reports || []) {
        if (pr.txHash && pr.mintedTokenId !== null) {
          completedUrls.set(pr.evidenceUrl, pr);
        }
      }
      console.log(`Loaded ${completedUrls.size} already-minted reports from --resume ${opts.resumeManifest}`);
    }

    if (!opts.confirmMainnet) {
      console.log('\n[DRY-RUN] Pre-flight simulation passed. Re-run with --confirm-mainnet to send real Ethereum Mainnet txs.');
      return;
    }

    const reportIface = new ethersLib.Interface([
      'event ReportResult(uint256 indexed tokenId, address indexed recycler, uint64 recycleDate, uint128 wasteAmount)',
      'event Transfer(address indexed from, address indexed to, uint256 indexed tokenId)',
    ]);

    console.log(`\nBroadcasting ${reports.length} mintRecyReportResult transactions on Ethereum Mainnet as ${broadcastWallet.address}...`);

    for (const rep of reports) {
      const prev = completedUrls.get(rep.evidenceUrl);
      if (prev) {
        rep.mintedTokenId = prev.mintedTokenId;
        rep.txHash = prev.txHash;
        rep.blockNumber = prev.blockNumber;
        console.log(`  [resume-skip] #${rep.index}/${reports.length} already minted as tokenId #${rep.mintedTokenId} (${rep.txHash})`);
        continue;
      }

      const estGas = rep.estimatedGas ? BigInt(rep.estimatedGas) : 320_000n;
      const gasLimit = (estGas * 120n) / 100n; // +20% safety buffer

      const tx = await broadcastWallet.sendTransaction({
        to: live.proxyAddress,
        data: rep.calldata,
        gasLimit,
      });
      console.log(`  [sent] #${rep.index}/${reports.length} ${rep.fileName} (${rep.weightKg} kg) -> tx ${tx.hash}`);

      const receipt = await tx.wait(1);
      if (!receipt || receipt.status !== 1) {
        throw new Error(`Transaction reverted on-chain: ${tx.hash}`);
      }

      let mintedId = null;
      for (const log of receipt.logs) {
        try {
          const parsedLog = reportIface.parseLog(log);
          if (parsedLog && (parsedLog.name === 'ReportResult' || parsedLog.name === 'Transfer')) {
            mintedId = parsedLog.args.tokenId.toString();
            break;
          }
        } catch {}
      }

      rep.mintedTokenId = mintedId;
      rep.txHash = receipt.hash;
      rep.blockNumber = receipt.blockNumber;
      fs.writeFileSync(manifestPath, JSON.stringify(manifestObj, null, 2) + '\n', 'utf8');
      console.log(`  [confirmed] tokenId #${mintedId} in block ${receipt.blockNumber}`);
    }

    console.log(`\nAll ${reports.length} Recy Reports deployed on Ethereum Mainnet! Manifest saved at ${manifestPath}`);
  }
}

const isDirectRun = process.argv[1] && path.resolve(process.argv[1]) === __filename;
if (isDirectRun) {
  main().catch((err) => {
    console.error(`\nERROR: ${err?.message || err}`);
    process.exit(1);
  });
}
