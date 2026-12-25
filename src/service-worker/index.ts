
// One service worker, two jobs:
//   1. Offline: precache the app shell, every prerendered page, the webR
//      runtime and the R package image, then serve cache-first. R and its
//      packages (~90 MB) live in a cache of their own that outlives deploys.
//   2. Cross-origin isolation: add COOP/COEP headers to every response so the
//      page gets SharedArrayBuffer (webR's fast channel + interrupts) even on
//      static hosts that can't set headers, like GitHub Pages.

import { self as sw } from '$app/service-worker';
import { immutable, assets, prerendered } from '$app/manifest';
import { version } from '$app/env';
import { resolve } from '$app/paths';
import runtime from '#lib/generated/runtime.json';

// Manifest paths are relative to the base path.
const base = resolve('/').replace(/\/$/, '');
const CACHE = `leetr-${version}`;
// Named by what is in it, not by the site version: a deploy that leaves R and
// the packages alone keeps this cache, so nobody downloads them again.
const RUNTIME = `leetr-runtime-${runtime.webr}-${runtime.library}`;
const isRuntime = (path: string) => path.startsWith(`${base}/webr/`) || path.startsWith(`${base}/webr-lib/`);
const ASSETS = [...new Set([...immutable, ...assets, ...prerendered].map((f) => base + '/' + f.path.replace(/^\//, '')))].filter(
	(p) => !p.endsWith('/.version')
);

sw.addEventListener('install', (event) => {
	event.waitUntil(
		(async () => {
			// Add in small batches: ~90 MB in one addAll() is fragile.
			const add = async (cache: Cache, paths: string[]) => {
				for (let i = 0; i < paths.length; i += 20) await cache.addAll(paths.slice(i, i + 20));
			};
			await add(await caches.open(CACHE), ASSETS.filter((p) => !isRuntime(p)));
			// Only what is missing: after a deploy usually nothing, and an
			// interrupted first download picks up where it stopped.
			const cache = await caches.open(RUNTIME);
			const have = new Set((await cache.keys()).map((r) => new URL(r.url).pathname));
			await add(cache, ASSETS.filter((p) => isRuntime(p) && !have.has(p)));
			await sw.skipWaiting();
		})()
	);
});

sw.addEventListener('activate', (event) => {
	event.waitUntil(
		(async () => {
			for (const key of await caches.keys()) if (key !== CACHE && key !== RUNTIME) await caches.delete(key);
			await sw.clients.claim();
		})()
	);
});

function isolate(res: Response): Response {
	if (res.status === 0 || res.type === 'opaque') return res;
	const headers = new Headers(res.headers);
	headers.set('Cross-Origin-Opener-Policy', 'same-origin');
	headers.set('Cross-Origin-Embedder-Policy', 'require-corp');
	headers.set('Cross-Origin-Resource-Policy', 'same-origin');
	return new Response(res.body, { status: res.status, statusText: res.statusText, headers });
}

// webR's lazy filesystem (Emscripten lazy files) probes each file with a
// synchronous HEAD request, then may fetch it in byte ranges. Both must be
// answerable from the cache or R can't start offline.
async function fromCache(cached: Response, req: Request): Promise<Response> {
	if (req.method === 'HEAD') {
		return new Response(null, { status: cached.status, statusText: cached.statusText, headers: cached.headers });
	}
	const range = req.headers.get('Range')?.match(/^bytes=(\d+)-(\d*)$/);
	if (!range) return cached;
	const buf = await cached.arrayBuffer();
	const start = Number(range[1]);
	const end = range[2] ? Math.min(Number(range[2]), buf.byteLength - 1) : buf.byteLength - 1;
	const headers = new Headers(cached.headers);
	headers.set('Content-Range', `bytes ${start}-${end}/${buf.byteLength}`);
	headers.set('Content-Length', String(end - start + 1));
	return new Response(buf.slice(start, end + 1), { status: 206, statusText: 'Partial Content', headers });
}

sw.addEventListener('fetch', (event) => {
	const req = event.request;
	if (req.method !== 'GET' && req.method !== 'HEAD') return;
	const url = new URL(req.url);
	if (url.origin !== sw.location.origin) return;

	event.respondWith(
		(async () => {
			const cache = await caches.open(isRuntime(url.pathname) ? RUNTIME : CACHE);
			// Cache keys are GET requests; match HEAD/Range requests against them by URL.
			const key = req.method === 'GET' && !req.headers.has('Range') ? req : req.url;
			// ignoreVary: hosts often send `Vary: Origin`, and module imports carry an
			// Origin header that the precache requests did not, so they would never match.
			const cached = await cache.match(key, { ignoreSearch: req.mode === 'navigate', ignoreVary: true });
			if (cached) return isolate(await fromCache(cached, req));
			try {
				const res = await fetch(req);
				if (res.ok && res.status === 200 && res.type === 'basic' && req.method === 'GET') {
					cache.put(req, res.clone());
				}
				return isolate(res);
			} catch (err) {
				if (req.mode === 'navigate') {
					const fallback = (await cache.match(`${base}/`)) ?? (await cache.match(`${base}/404.html`));
					if (fallback) return isolate(fallback);
				}
				throw err;
			}
		})()
	);
});
