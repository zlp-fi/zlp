import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Uploader } from "@irys/upload";
import { BaseEth } from "@irys/upload-ethereum";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..");
const distDir = path.join(repoRoot, "web", "dist");

function getFolderSizeBytes(dir) {
  let total = 0;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    total += entry.isDirectory() ? getFolderSizeBytes(full) : fs.statSync(full).size;
  }
  return total;
}

async function main() {
  const dryRun = process.argv.includes("--dry-run");
  if (!fs.existsSync(distDir)) {
    throw new Error(`Missing static build folder at ${distDir}. Run 'npm run build' in ./web first.`);
  }

  const pk = (process.env.DEPLOYER_PRIVATE_KEY || "").trim();
  if (!pk) {
    throw new Error("Set DEPLOYER_PRIVATE_KEY in your environment to fund & publish via Irys/Arweave.");
  }
  const rpcUrl = process.env.BASE_RPC_URL || "https://base-rpc.publicnode.com";
  const irys = await Uploader(BaseEth).withWallet(pk).withRpc(rpcUrl);

  const rawBytes = getFolderSizeBytes(distDir);
  const paddedBytes = Math.ceil(rawBytes * 1.25) + 16_384;
  const requiredAtomic = await irys.getPrice(paddedBytes);
  const loadedAtomic = await irys.getLoadedBalance();

  console.log("=================================================================");
  console.log(" ZLP Zero-Account Permaweb Publisher (Arweave via Irys)");
  console.log(` Signer Address : ${irys.address}`);
  console.log(` Bundle Path    : ${distDir} (${(rawBytes / 1024).toFixed(1)} KiB)`);
  console.log(` Required Cost  : ${irys.utils.fromAtomic(requiredAtomic)} Base ETH`);
  console.log(` Irys Balance   : ${irys.utils.fromAtomic(loadedAtomic)} Base ETH`);
  console.log("=================================================================");

  if (dryRun) {
    console.log("[DRY-RUN] Price quote & wallet auth verified! Ready to publish.");
    return;
  }

  const targetAtomic = requiredAtomic.multipliedBy(2);
  if (loadedAtomic.lt(targetAtomic)) {
    const deficit = targetAtomic.minus(loadedAtomic);
    console.log(`Funding Irys bundler with ${irys.utils.fromAtomic(deficit)} Base ETH...`);
    const fundTx = await irys.fund(deficit);
    console.log(`Funded! (${irys.utils.fromAtomic(fundTx.quantity)} Base ETH)`);
  }

  for (const stale of ["dist-id.txt", "dist-manifest.csv", "dist-manifest.json"]) {
    const p = path.join(repoRoot, "web", stale);
    if (fs.existsSync(p)) fs.unlinkSync(p);
  }
  const receipt = await irys.uploadFolder(distDir, {
    indexFile: "index.html",
    batchSize: 20,
    keepDeleted: false
  });
  for (const stale of ["dist-id.txt", "dist-manifest.csv", "dist-manifest.json"]) {
    const p = path.join(repoRoot, "web", stale);
    if (fs.existsSync(p)) fs.unlinkSync(p);
  }

  const manifestId = receipt.id;
  const outRecord = {
    manifestId,
    primaryUrl: `https://gateway.irys.xyz/${manifestId}/`,
    arweaveUrl: `https://arweave.net/${manifestId}/`,
    ensContentHash: `ar://${manifestId}`,
    deployedAt: new Date().toISOString()
  };
  fs.writeFileSync(
    path.join(repoRoot, "deployments", "permaweb-site.json"),
    JSON.stringify(outRecord, null, 2)
  );
  console.log(`Published Arweave manifest: ar://${manifestId}`);
}

main().catch((err) => {
  console.error("Permaweb deploy error:", err?.message || err);
  process.exit(1);
});
