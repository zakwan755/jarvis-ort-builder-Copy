import { createHash } from 'node:crypto';
import { createReadStream, createWriteStream } from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
const MODEL = JSON.parse(await fs.readFile('.github/parakeet-model.json', 'utf8'));

const dir = process.argv[2];
if (!dir) throw new Error('Usage: node fetch-parakeet-model.mjs <model-directory>');
await fs.mkdir(dir, { recursive: true });

async function digest(file) {
  const hash = createHash('sha256');
  await pipeline(createReadStream(file), hash);
  return hash.digest('hex');
}

for (const file of MODEL.files) {
  const target = path.join(dir, file.name);
  try {
    const info = await fs.stat(target);
    if (info.size === file.size && await digest(target) === file.sha256) {
      console.log(`verified cached model file: ${file.name}`);
      continue;
    }
  } catch {}

  const partial = `${target}.part`;
  let lastError;
  for (let attempt = 0; attempt < 4; attempt++) {
    try {
      const response = await fetch(MODEL.base + encodeURIComponent(file.name), { signal: AbortSignal.timeout(15 * 60 * 1000) });
      if (!response.ok || !response.body) throw new Error(`HTTP ${response.status} for ${file.name}`);
      await pipeline(Readable.fromWeb(response.body), createWriteStream(partial));
      const info = await fs.stat(partial);
      const actual = await digest(partial);
      if (info.size !== file.size || actual !== file.sha256) {
        throw new Error(`${file.name} failed its pinned size/SHA-256 check`);
      }
      await fs.rename(partial, target);
      console.log(`downloaded and verified model file: ${file.name}`);
      lastError = undefined;
      break;
    } catch (error) {
      lastError = error;
      await fs.rm(partial, { force: true });
      if (attempt < 3) await new Promise((resolve) => setTimeout(resolve, (attempt + 1) * 3000));
    }
  }
  if (lastError) throw lastError;
}

const onnxFiles = MODEL.files.filter((file) => file.name.endsWith('.onnx'));
if (onnxFiles.length < 2) throw new Error('Expected Parakeet encoder and decoder ONNX models');
console.log(`verified ${onnxFiles.length} shipped Parakeet ONNX models`);
