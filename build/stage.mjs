#!/usr/bin/env node
/**
 * Assembles a release package of the agent for one system, from any computer (the agent and gpmf2json are
 * cross-compiled with Zig; Node and ffmpeg are downloaded builds for that system):
 *
 *   direct360-helper-agent(.exe) the agent (built before this runs, passed as --agent)
 *   direct360-agent(.cmd)      the old name: a .cmd (Windows) or symlink (Linux) that runs direct360-helper-agent
 *   worker/ src/ lib/          the job pipeline from kneoio/direct360-pipeline (worker/render.js and what it imports),
 *   manifest.json              the pipeline commit it is built from, {"pipeline": "<commit>"}
 *   package.json               its fonts and watermark; the pipeline's package.json makes Node read them as ES modules
 *   worker/gpmf/gpmf2json      GoPro telemetry reader, built here from the pipeline's worker/gpmf
 *   node/                      Node.js, which still runs the pipeline
 *   ffmpeg/                    static ffmpeg/ffprobe with libass (GPL; LICENSE.txt and SOURCE.txt beside them)
 *   aria2/                     Windows only: aria2c, which downloads sources over several connections (GPL-2.0;
 *                              COPYING and SOURCE.txt beside it). The Ubuntu package depends on apt's aria2 instead.
 *
 *   gpu-stitch/                Windows only: the NVIDIA .360 converter (build/windows/gpu-stitch.ps1 builds it)
 *
 *   node build/stage.mjs --target windows-x64|linux-x64 --agent <agent binary> --pipeline <direct360-pipeline checkout>
 *     [--gpu-stitch <folder gpu-stitch.ps1 wrote>]   required for windows-x64
 *
 * Writes dist/<target>/ and dist/direct360-agent-<version>-<target>.zip (Windows) or .tar.gz (Linux).
 */
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const arg = (name) => {
  const at = process.argv.indexOf(`--${name}`);
  if (at < 0 || !process.argv[at + 1]) throw new Error(`--${name} is required`);
  return process.argv[at + 1];
};
const TARGET = arg('target');
// The job pipeline: a checkout of the public kneoio/direct360-pipeline (one copy, shared with the server and the cloud worker).
const PIPELINE = path.resolve(arg('pipeline'));
const AGENT = path.resolve(arg('agent'));
const GPU_STITCH = TARGET === 'windows-x64' ? path.resolve(arg('gpu-stitch')) : null;
const VERSION = fs.readFileSync(path.join(ROOT, 'build.zig.zon'), 'utf8').match(/\.version = "([^"]+)"/)[1];

/** Per target: the Zig target for gpmf2json, the executable suffix, the Node build (and where node is in it), the
 * ffmpeg build, the aria2 build (null: the system's) and the package's archive type. */
const TARGETS = {
  'windows-x64': {
    zig: 'x86_64-windows-gnu',
    exe: '.exe',
    node: 'win-x64.zip',
    nodeBin: 'node.exe',
    ffmpeg: 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n9.1-latest-win64-gpl-9.1.zip',
    ffmpegSource: 'FFmpeg source: https://github.com/FFmpeg/FFmpeg (release/9.1). Build scripts: https://github.com/BtbN/FFmpeg-Builds',
    aria2: 'https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0-win-64bit-build1.zip',
    archive: 'zip',
  },
  'linux-x64': {
    zig: 'x86_64-linux-musl',
    exe: '',
    node: 'linux-x64.tar.xz',
    nodeBin: 'bin/node',
    ffmpeg: 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n9.1-latest-linux64-gpl-9.1.tar.xz',
    ffmpegSource: 'FFmpeg source: https://github.com/FFmpeg/FFmpeg (release/9.1). Build scripts: https://github.com/BtbN/FFmpeg-Builds',
    aria2: null,
    archive: 'tar.gz',
  },
};
const T = TARGETS[TARGET];
if (!T) throw new Error(`no package is set for ${TARGET}; known: ${Object.keys(TARGETS).join(', ')}`);

const OUT = path.join(ROOT, 'dist', TARGET);
const NODE_LINE = 'latest-v22.x';

function run(cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, { stdio: 'inherit', ...opts });
  if (r.error || r.status !== 0) throw new Error(`${cmd} ${args.join(' ')} failed${r.error ? `: ${r.error.message}` : ` (exit ${r.status})`}`);
}

/** Downloads with curl: it retries and waits out a slow or busy line, where Node's fetch gives up connecting after ~10 s. */
function download(url, dest) {
  run('curl', ['-fsSL', '--retry', '5', '--retry-all-errors', '--connect-timeout', '60', '-o', dest, url]);
  return dest;
}

/** Unpacks a .zip or .tar.xz download into a new folder `dest`. */
function unpack(archive, dest) {
  fs.mkdirSync(dest);
  if (archive.endsWith('.zip')) run('unzip', ['-q', archive, '-d', dest]);
  else run('tar', ['-xJf', archive, '-C', dest]);
}

function findFile(dir, name) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      const found = findFile(full, name);
      if (found) return found;
    } else if (entry.name === name) return full;
  }
  return null;
}

/** worker/render.js, worker/receive.js (the local receiver) and every file they import, relative to the pipeline folder (its own collector). */
async function pipelineFiles() {
  const { importedFiles } = await import(path.join(PIPELINE, 'src', 'version.js'));
  const files = ['render.js', 'receive.js', 'cardcheck.js'].flatMap((name) => importedFiles(path.join(PIPELINE, 'worker', name)));
  return [...new Set(files)].map((f) => path.relative(PIPELINE, f));
}

function copyFromPipeline(rel) {
  const dest = path.join(OUT, rel);
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  fs.cpSync(path.join(PIPELINE, rel), dest, { recursive: true });
}

function buildGpmf() {
  const src = path.join(PIPELINE, 'worker', 'gpmf');
  const parser = path.join(src, 'third_party', 'gpmf-parser');
  const out = path.join(OUT, 'worker', 'gpmf', `gpmf2json${T.exe}`);
  fs.mkdirSync(path.dirname(out), { recursive: true });
  run('zig', [
    'cc', '-target', T.zig, '-O2', '-D_FILE_OFFSET_BITS=64', `-I${parser}`, `-I${path.join(parser, 'demo')}`, '-o', out,
    path.join(src, 'gpmf2json.c'), path.join(parser, 'GPMF_parser.c'), path.join(parser, 'demo', 'GPMF_mp4reader.c'), '-lm',
  ]);
  if (T.exe) fs.rmSync(out.replace(/\.exe$/, '.pdb'), { force: true });
  for (const name of ['LICENSE.txt', 'LICENSE-APACHE', 'LICENSE-MIT']) copyFromPipeline(path.join('worker', 'gpmf', 'third_party', 'gpmf-parser', name));
}

/** The newest Node 22 build for the target, checked against nodejs.org's SHASUMS256.txt. */
async function fetchNode(work) {
  const base = `https://nodejs.org/dist/${NODE_LINE}`;
  const sums = fs.readFileSync(download(`${base}/SHASUMS256.txt`, path.join(work, 'SHASUMS256.txt')), 'utf8');
  const line = sums.split('\n').find((l) => l.trim().endsWith(`-${T.node}`));
  if (!line) throw new Error(`no ${T.node} in ${base}/SHASUMS256.txt`);
  const [sha, name] = line.trim().split(/\s+/);
  const archive = download(`${base}/${name}`, path.join(work, name));
  const got = crypto.createHash('sha256').update(fs.readFileSync(archive)).digest('hex');
  if (got !== sha) throw new Error(`${name}: checksum ${got} is not ${sha}`);
  const unpacked = path.join(work, 'node');
  unpack(archive, unpacked);
  const top = path.join(unpacked, name.replace(/\.(zip|tar\.xz)$/, ''));
  const dir = path.join(OUT, 'node');
  fs.mkdirSync(dir, { recursive: true });
  fs.copyFileSync(path.join(top, T.nodeBin), path.join(dir, `node${T.exe}`));
  fs.copyFileSync(path.join(top, 'LICENSE'), path.join(dir, 'LICENSE'));
  console.log(`node: ${name}`);
}

async function fetchFfmpeg(work) {
  const archive = download(T.ffmpeg, path.join(work, path.basename(T.ffmpeg)));
  const unpacked = path.join(work, 'ffmpeg');
  unpack(archive, unpacked);
  const dir = path.join(OUT, 'ffmpeg');
  fs.mkdirSync(dir, { recursive: true });
  for (const name of [`ffmpeg${T.exe}`, `ffprobe${T.exe}`]) {
    const found = findFile(unpacked, name);
    if (!found) throw new Error(`${name} is not in the ffmpeg download`);
    fs.copyFileSync(found, path.join(dir, name));
  }
  const licence = findFile(unpacked, 'LICENSE.txt');
  if (licence) fs.copyFileSync(licence, path.join(dir, 'LICENSE.txt'));
  else fs.copyFileSync(path.join(PIPELINE, 'build', 'GPL-3.0.txt'), path.join(dir, 'LICENSE.txt'));
  fs.writeFileSync(path.join(dir, 'SOURCE.txt'), `This ffmpeg/ffprobe build is GPL software, licensed as in LICENSE.txt.\n${T.ffmpegSource}\n`);
  console.log(`ffmpeg: ${T.ffmpeg}`);
}

/** aria2c for a system that has no package manager to install it (Windows): the official release build. */
function fetchAria2(work) {
  if (!T.aria2) return;
  const archive = download(T.aria2, path.join(work, path.basename(T.aria2)));
  const unpacked = path.join(work, 'aria2');
  unpack(archive, unpacked);
  const dir = path.join(OUT, 'aria2');
  fs.mkdirSync(dir, { recursive: true });
  for (const name of [`aria2c${T.exe}`, 'COPYING']) {
    const found = findFile(unpacked, name);
    if (!found) throw new Error(`${name} is not in the aria2 download`);
    fs.copyFileSync(found, path.join(dir, name));
  }
  fs.writeFileSync(path.join(dir, 'SOURCE.txt'), `This aria2c build is GPL-2.0 software, licensed as in COPYING.\naria2 source: https://github.com/aria2/aria2 (release-1.37.0). Build: ${T.aria2}\n`);
  console.log(`aria2: ${T.aria2}`);
}

function notices() {
  fs.copyFileSync(path.join(ROOT, 'LICENSE'), path.join(OUT, 'LICENSE'));
  fs.writeFileSync(path.join(OUT, 'THIRD-PARTY.txt'), [
    'Direct360 agent (MIT, LICENSE) bundles:',
    '- The Direct360 job pipeline (MIT): worker/, src/, lib/.',
    '- GoPro gpmf-parser (MIT or Apache-2.0): worker/gpmf/third_party/gpmf-parser/.',
    '- Fonts in lib/fonts/, each with its licence beside it: DejaVu Sans Mono (Bitstream Vera licence) and Orbitron (SIL OFL 1.1).',
    '- Node.js (MIT and others): node/LICENSE.',
    '- ffmpeg/ffprobe (GPL): ffmpeg/LICENSE.txt and ffmpeg/SOURCE.txt.',
    ...(GPU_STITCH ? ['- gpu-stitch (MIT) with FFmpeg libraries (LGPL) and the CUDA runtime (NVIDIA EULA): gpu-stitch/SOURCE.txt.'] : []),
    ...(T.aria2 ? ['- aria2c (GPL-2.0): aria2/COPYING and aria2/SOURCE.txt.'] : []),
    '',
  ].join('\n'));
}

fs.rmSync(OUT, { recursive: true, force: true });
fs.mkdirSync(OUT, { recursive: true });
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'd360-agent-stage-'));
try {
  fs.copyFileSync(AGENT, path.join(OUT, `direct360-helper-agent${T.exe}`));
  // The old name, direct360-agent, still runs it with the same arguments (and old autostart entries still find it):
  // on Windows a .cmd beside the exe, on Linux a symlink.
  if (T.exe) fs.writeFileSync(path.join(OUT, 'direct360-agent.cmd'), '@"%~dp0direct360-helper-agent.exe" %*\r\n');
  else fs.symlinkSync('direct360-helper-agent', path.join(OUT, 'direct360-agent'));
  for (const rel of ['package.json', 'lib/fonts', 'lib/watermark.png', ...(await pipelineFiles())]) copyFromPipeline(rel);
  // manifest.json: the pipeline commit it is built from (direct360-pipeline src/version.js pipelineCommit), logged by
  // every job. The same file the cloud worker's image carries.
  const commit = spawnSync('git', ['-C', PIPELINE, 'rev-parse', '--short=7', 'HEAD'], { encoding: 'utf8' });
  if (commit.status !== 0 || !/^[0-9a-f]{7}$/.test(commit.stdout.trim())) throw new Error(`no pipeline commit at ${PIPELINE}: ${commit.stderr}`);
  fs.writeFileSync(path.join(OUT, 'manifest.json'), `${JSON.stringify({ pipeline: commit.stdout.trim() })}\n`);
  fs.copyFileSync(path.join(PIPELINE, 'LICENSE'), path.join(OUT, 'worker', 'LICENSE'));
  buildGpmf();
  if (GPU_STITCH) {
    if (!fs.existsSync(path.join(GPU_STITCH, 'gpu-stitch.exe'))) throw new Error(`no gpu-stitch.exe in ${GPU_STITCH}`);
    fs.cpSync(GPU_STITCH, path.join(OUT, 'gpu-stitch'), { recursive: true });
  }
  await fetchNode(work);
  await fetchFfmpeg(work);
  fetchAria2(work);
  notices();
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
const packed = path.join(ROOT, 'dist', `direct360-agent-${VERSION}-${TARGET}.${T.archive}`);
fs.rmSync(packed, { force: true });
if (T.archive === 'zip') run('zip', ['-qr', packed, '.'], { cwd: OUT });
else run('tar', ['-czf', packed, '--owner=0', '--group=0', '--numeric-owner', '-C', OUT, '.']);
console.log(`staged ${OUT}\n${packed}`);
