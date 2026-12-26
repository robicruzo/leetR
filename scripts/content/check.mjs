#!/usr/bin/env node
// Check every track's content inside webR and write it as JSON for the app.
//
//   npm run content            (runs after `npm run assets`, before dev/build)
//   npm run content -- --force (rebuild even if nothing changed)
//
// For each content/<track>/ with a track.yml:
//   1. scripts/content/build.R runs every animation step, solution, fix-it
//      starter and `verify` line, and writes src/lib/generated/track-<dir>.json
//   2. scripts/content/selftest.R grades every challenge with the app's own
//      grader (src/lib/r/grader.R), so grading gaps fail the build too.
//
// Tracks don't depend on each other, so up to four are checked at the same time,
// each in its own R session. A track's log is printed when it is finished.
//
// R's packages come from static/webr-lib/, the very image the app ships, so the
// content is checked against exactly the package builds learners will run. The
// check's own extras (buildPackages) are installed from the mirror they came
// from, vendor/webr-repo/, served on a throwaway local port. Versions go to
// content/packages.lock.json.

import { WebR } from 'webr';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const force = process.argv.includes('--force');
const config = JSON.parse(readFileSync(join(root, 'r-packages.json'), 'utf8'));
const webrVersion = JSON.parse(readFileSync(join(root, 'node_modules/webr/package.json'), 'utf8')).version;
const repoDir = join(root, 'vendor/webr-repo');
const outDir = join(root, 'src/lib/generated');
const hashFile = join(outDir, '.content-hash');

const tracks = readdirSync(join(root, 'content'))
	.filter((d) => existsSync(join(root, 'content', d, 'track.yml')))
	.sort();

const runtimeFile = join(outDir, 'runtime.json');
if (!existsSync(join(repoDir, 'bin')) || !existsSync(runtimeFile)) {
	console.error('The R packages are missing: run `npm run assets` first.');
	process.exit(2);
}
const { library } = JSON.parse(readFileSync(runtimeFile, 'utf8'));

// ---- skip when nothing that affects the output has changed -----------------
function filesUnder(p) {
	if (!existsSync(p)) return [];
	if (statSync(p).isFile()) return [p];
	return readdirSync(p).sort().flatMap((f) => filesUnder(join(p, f)));
}
const inputs = [
	join(root, 'content'),
	join(root, 'scripts/content'),
	join(root, 'src/lib/r/grader.R'),
	join(root, 'r-packages.json'),
	join(repoDir, 'bin/emscripten/contrib', config.rVersion, 'PACKAGES')
].flatMap(filesUnder).filter((f) => !f.endsWith('packages.lock.json'));
const hash = createHash('sha256');
hash.update(webrVersion).update(library);
for (const f of inputs) hash.update(relative(root, f)).update(readFileSync(f));
const digest = hash.digest('hex');
const outputs = tracks.map((t) => join(outDir, `track-${t}.json`));
if (!force && existsSync(hashFile) && readFileSync(hashFile, 'utf8') === digest && outputs.every(existsSync)) {
	console.log(`Content unchanged (${tracks.join(', ')}); skipping the webR check.`);
	process.exit(0);
}
mkdirSync(outDir, { recursive: true });

// ---- serve the package mirror locally ---------------------------------------
const server = createServer((req, res) => {
	const file = join(repoDir, decodeURIComponent(new URL(req.url, 'http://x').pathname));
	if (!file.startsWith(repoDir) || !existsSync(file) || !statSync(file).isFile()) {
		res.writeHead(404).end();
		return;
	}
	res.writeHead(200).end(readFileSync(file));
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const repoUrl = `http://127.0.0.1:${server.address().port}`;

// ---- one R session with the packages ----------------------------------------
const rnames = (names) => `c(${names.map((p) => `"${p}"`).join(', ')})`;
const pkgs = [...config.packages, ...(config.buildPackages ?? [])];

// webr::install() in Node downloads through one temporary file per process, so
// two sessions must not install at the same time.
let installing = Promise.resolve();

async function startR() {
	const webR = new WebR({ interactive: false });
	await webR.init();
	await webR.FS.mkdir('/work');
	await webR.FS.mount('NODEFS', { root }, '/work');
	const shelter = await new webR.Shelter();

	/** Run R code and return what it printed. */
	async function run(code) {
		const res = await shelter.captureR(code, { withAutoprint: false, captureConditions: false });
		return res.output.filter((l) => l.type === 'stdout' || l.type === 'stderr').map((l) => l.data);
	}
	const rstr = async (code) => (await webR.evalRString(code)).trim();
	const absent = (names) => rstr(`paste(setdiff(${rnames(names)}, rownames(installed.packages())), collapse = ", ")`);

	await webR.evalRVoid(`
		webr::mount("/usr/lib/R/site-library", ${JSON.stringify(join(root, 'static/webr-lib', `${library}.js.metadata`))})
		.libPaths(c("/usr/lib/R/site-library", .libPaths()))
	`);
	const notShipped = await absent(config.packages);
	if (notShipped) throw new Error(`Missing from the app's package image: ${notShipped}`);
	await webR.evalRVoid('dir.create("/tmp/build-library"); .libPaths(c(.libPaths(), "/tmp/build-library"))');
	installing = installing.then(() =>
		webR.evalRVoid(
			`webr::install(${rnames(config.buildPackages ?? [])}, repos = "${repoUrl}", lib = "/tmp/build-library", quiet = TRUE)`
		)
	);
	await installing;
	const missing = await absent(pkgs);
	if (missing) throw new Error(`Could not install from vendor/webr-repo: ${missing}`);
	return { webR, run, rstr };
}

/** Build and self-test one track. Returns whether it passed. */
async function checkTrack({ run, rstr }, t) {
	const out = `/work/src/lib/generated/track-${t}.json`;
	const log = [`\n── ${t} ──`];
	let ok = true;
	try {
		log.push(...(await run(`.build_args <- c("/work/content/${t}", "${out}"); .build_status <- 0L
		           source("/work/scripts/content/build.R", local = new.env())`)));
		ok = Number(await rstr('as.character(.build_status)')) === 0;
		if (ok) {
			log.push(...(await run(`.selftest_args <- c("${out}", "/work/src/lib/r/grader.R"); .selftest_status <- 0L
			           source("/work/scripts/content/selftest.R", local = new.env())`)));
			ok = Number(await rstr('as.character(.selftest_status)')) === 0;
		}
	} catch (err) {
		log.push(String(err?.message ?? err));
		ok = false;
	}
	console.log(log.join('\n'));
	return ok;
}

// The biggest tracks go first, so that no session is left with a long one at the end.
const sizeOf = (t) => filesUnder(join(root, 'content', t)).reduce((sum, f) => sum + statSync(f).size, 0);
const queue = [...tracks].sort((a, b) => sizeOf(b) - sizeOf(a));

let status = 0;
async function worker(first) {
	const r = await startR();
	try {
		if (first) {
			console.log(`${await r.rstr('R.version.string')} (webR ${webrVersion})`);
			// Record exactly what the content was checked against.
			await r.run(`local({
				ip <- installed.packages()
				ip <- ip[is.na(ip[, "Priority"]) | ip[, "Priority"] != "base", , drop = FALSE]
				ip <- ip[order(ip[, "Package"]), , drop = FALSE]
				ip <- ip[!duplicated(ip[, "Package"]), , drop = FALSE]
				lock <- list(webr = "${webrVersion}", r = R.version.string,
				             packages = as.list(setNames(ip[, "Version"], ip[, "Package"])))
				writeLines(jsonlite::toJSON(lock, auto_unbox = TRUE, pretty = TRUE), "/work/content/packages.lock.json")
			})`);
		}
		for (let t = queue.shift(); t; t = queue.shift()) if (!(await checkTrack(r, t))) status = 1;
	} finally {
		r.webR.close();
	}
}

try {
	const sessions = Math.max(1, Math.min(4, tracks.length, availableParallelism() - 1));
	await Promise.all(Array.from({ length: sessions }, (_, i) => worker(i === 0)));
} catch (err) {
	console.error(String(err?.message ?? err));
	status = 2;
} finally {
	server.close();
}

if (status === 0) {
	writeFileSync(hashFile, digest);
	console.log(`\nWrote ${outputs.map((o) => relative(root, o)).join(', ')}. Package versions: content/packages.lock.json.`);
} else {
	console.log('\nContent check failed: fix the problems listed above.');
}
process.exit(status);
