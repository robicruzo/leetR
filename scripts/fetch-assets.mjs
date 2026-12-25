#!/usr/bin/env node
// Build-time asset fetcher. Makes the app fully offline-capable by:
//   1. copying the webR runtime out of node_modules into static/webr/
//   2. mirroring the R packages we need (plus their recursive deps) from
//      repo.r-wasm.org into vendor/webr-repo/, laid out like a CRAN repo
//      (not shipped; the content check installs its extra packages from it)
//   3. combining the app's packages into one filesystem image in
//      static/webr-lib/. R mounts it in one step (~0.5 s); installing the
//      packages one by one took ~4.5 s on every visit, even from the cache.
//   4. writing src/lib/generated/runtime.json: the webR version and the image's
//      name, which the app, the service worker and the content check read.
//
// Run with: npm run assets   (also runs automatically before dev/build)

import { createHash } from 'node:crypto';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { gunzipSync, gzipSync } from 'node:zlib';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const config = JSON.parse(await readFile(path.join(root, 'r-packages.json'), 'utf8'));

const R_MINOR = config.rVersion; // e.g. "4.6" - must match the webR build's R version
const REMOTE = `https://repo.r-wasm.org/bin/emscripten/contrib/${R_MINOR}`;
const LOCAL_REPO = path.join(root, 'vendor', 'webr-repo');
const LOCAL_CONTRIB = path.join(LOCAL_REPO, 'bin', 'emscripten', 'contrib', R_MINOR);

// Packages that ship with R itself (never fetched).
const BASE = new Set([
	'R', 'base', 'compiler', 'datasets', 'grDevices', 'graphics', 'grid', 'methods',
	'parallel', 'splines', 'stats', 'stats4', 'tcltk', 'tools', 'utils', 'webr'
]);

async function copyWebR() {
	const src = path.join(root, 'node_modules', 'webr', 'dist');
	const dest = path.join(root, 'static', 'webr');
	const pkg = JSON.parse(await readFile(path.join(root, 'node_modules', 'webr', 'package.json'), 'utf8'));
	const marker = path.join(dest, '.version');
	if (existsSync(marker) && (await readFile(marker, 'utf8')) === pkg.version) {
		console.log(`webR ${pkg.version} runtime already in static/webr`);
		return pkg.version;
	}
	await rm(dest, { recursive: true, force: true });
	await cp(src, dest, {
		recursive: true,
		// Drop things the browser never needs.
		filter: (p) => !/\.(map|d\.ts|cjs)$/.test(p) && !/[/\\](tests|repl)([/\\]|$)/.test(p)
	});
	await writeFile(marker, pkg.version);
	console.log(`Copied webR ${pkg.version} runtime to static/webr`);
	return pkg.version;
}

function parseDCF(text) {
	const records = [];
	for (const block of text.split(/\n\s*\n/)) {
		const rec = {};
		let key = null;
		for (const line of block.split('\n')) {
			if (/^\s/.test(line) && key) rec[key] += ' ' + line.trim();
			else {
				const m = line.match(/^([^:]+):\s*(.*)$/);
				if (m) rec[(key = m[1])] = m[2];
			}
		}
		if (rec.Package) records.push(rec);
	}
	return records;
}

const depNames = (field) =>
	(field ?? '')
		.split(',')
		.map((s) => s.trim().replace(/\s*\(.*\)$/, ''))
		.filter(Boolean);

async function mirrorPackages() {
	console.log(`Fetching package index for R ${R_MINOR}...`);
	const res = await fetch(`${REMOTE}/PACKAGES`);
	if (!res.ok) throw new Error(`PACKAGES: HTTP ${res.status}`);
	const index = new Map(parseDCF(await res.text()).map((r) => [r.Package, r]));

	// Resolve hard dependencies recursively.
	const needed = new Map();
	// The app installs `packages`; the content check (scripts/content/check.mjs)
	// also needs `buildPackages`, and installs them from this same mirror.
	const queue = [...config.packages, ...(config.buildPackages ?? [])];
	while (queue.length) {
		const name = queue.shift();
		if (BASE.has(name) || needed.has(name)) continue;
		const rec = index.get(name);
		if (!rec) throw new Error(`Package "${name}" is not available for webR (R ${R_MINOR})`);
		needed.set(name, rec);
		queue.push(...depNames(rec.Depends), ...depNames(rec.Imports), ...depNames(rec.LinkingTo));
	}

	await mkdir(LOCAL_CONTRIB, { recursive: true });
	let bytes = 0;
	for (const rec of needed.values()) {
		const file = path.join(LOCAL_CONTRIB, rec.File);
		let buf;
		if (existsSync(file)) buf = await readFile(file);
		else {
			const r = await fetch(`${REMOTE}/${rec.File}`);
			if (!r.ok) throw new Error(`${rec.File}: HTTP ${r.status}`);
			buf = Buffer.from(await r.arrayBuffer());
			const md5 = createHash('md5').update(buf).digest('hex');
			if (rec.MD5sum && md5 !== rec.MD5sum) throw new Error(`${rec.File}: MD5 mismatch`);
			await writeFile(file, buf);
			console.log(`  ↓ ${rec.File}`);
		}
		bytes += buf.length;
	}

	// Write a trimmed index containing only what we ship.
	const fields = ['Package', 'Version', 'Depends', 'Imports', 'LinkingTo', 'License', 'MD5sum', 'File'];
	const dcf =
		[...needed.values()]
			.map((r) => fields.filter((f) => r[f]).map((f) => `${f}: ${r[f]}`).join('\n'))
			.join('\n\n') + '\n';
	await writeFile(path.join(LOCAL_CONTRIB, 'PACKAGES'), dcf);
	await writeFile(path.join(LOCAL_CONTRIB, 'PACKAGES.gz'), gzipSync(dcf));
	// R looks for PACKAGES.rds first. It falls back fine without it but logs a
	// 404, so write one when a native R is around to do it.
	const rds = spawnSync(
		'Rscript',
		['-e', `saveRDS(read.dcf(file.path(commandArgs(TRUE)[1], "PACKAGES")), file.path(commandArgs(TRUE)[1], "PACKAGES.rds"))`, LOCAL_CONTRIB],
		{ stdio: 'ignore' }
	);
	if (rds.status !== 0) console.log('  (Rscript not found: skipping PACKAGES.rds; webR falls back to PACKAGES)');
	console.log(
		`Mirrored ${needed.size} packages (${(bytes / 1e6).toFixed(1)} MB) for: ${[...config.packages, ...(config.buildPackages ?? [])].join(', ')}`
	);
	return needed;
}

// One image with every package the app attaches, in the format webr::mount()
// reads: the files' bytes end to end (<name>.data.gz) and an index of where
// each one starts and ends (<name>.js.metadata). Each .tgz from repo.r-wasm.org
// already carries such an index (.vfs-index.json) for its own tar.
const LIB_DIR = path.join(root, 'static', 'webr-lib');
const LEAVE_OUT = /^\/(doc|include)\//; // vignettes and C headers: 19 MB the app never opens

async function buildLibrary(needed) {
	// What R itself needs to load the packages: Depends and Imports, not LinkingTo.
	const names = new Set();
	const queue = [...config.packages];
	while (queue.length) {
		const name = queue.shift();
		if (BASE.has(name) || names.has(name)) continue;
		names.add(name);
		const rec = needed.get(name);
		queue.push(...depNames(rec.Depends), ...depNames(rec.Imports));
	}

	const hash = createHash('sha256').update(`v1 ${LEAVE_OUT}`);
	const archives = [];
	for (const name of [...names].sort()) {
		const buf = await readFile(path.join(LOCAL_CONTRIB, needed.get(name).File));
		hash.update(name).update(buf);
		archives.push([name, buf]);
	}
	// Named by its contents, so browsers can keep it until the packages change.
	const library = `library-${hash.digest('hex').slice(0, 12)}`;
	const data = path.join(LIB_DIR, `${library}.data.gz`);
	const index = path.join(LIB_DIR, `${library}.js.metadata`);
	if (existsSync(data) && existsSync(index)) {
		console.log(`Package image already in static/webr-lib (${library})`);
		return library;
	}

	const files = [];
	const chunks = [];
	let at = 0;
	for (const [name, buf] of archives) {
		const tar = gunzipSync(buf);
		for (const f of vfsIndex(tar, name)) {
			if (LEAVE_OUT.test(f.filename)) continue;
			chunks.push(tar.subarray(f.start, f.end));
			files.push({ filename: `/${name}${f.filename}`, start: at, end: (at += f.end - f.start) });
		}
	}
	const gz = gzipSync(Buffer.concat(chunks), { level: 9 });
	await rm(LIB_DIR, { recursive: true, force: true }); // drop images of older package sets
	await mkdir(LIB_DIR, { recursive: true });
	await writeFile(data, gz);
	await writeFile(index, JSON.stringify({ files, remote_package_size: gz.length, gzip: true }));
	console.log(`Built static/webr-lib/${library} (${names.size} packages, ${(gz.length / 1e6).toFixed(1)} MB)`);
	return library;
}

// Find .vfs-index.json in an unzipped package archive (512-byte tar blocks).
function vfsIndex(tar, name) {
	const text = (from, to) => tar.toString('latin1', from, to).replace(/\0.*$/s, '');
	for (let p = 0; p + 512 <= tar.length && tar[p] !== 0; ) {
		const size = parseInt(text(p + 124, p + 136), 8) || 0;
		if (text(p, p + 100) === '.vfs-index.json') return JSON.parse(tar.toString('utf8', p + 512, p + 512 + size)).files;
		p += 512 + 512 * Math.ceil(size / 512);
	}
	throw new Error(`${name}: no .vfs-index.json in its archive`);
}

const webr = await copyWebR();
const library = await buildLibrary(await mirrorPackages());
const GENERATED = path.join(root, 'src', 'lib', 'generated');
await mkdir(GENERATED, { recursive: true });
await writeFile(path.join(GENERATED, 'runtime.json'), JSON.stringify({ webr, library }) + '\n');
