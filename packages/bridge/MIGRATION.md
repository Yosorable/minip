# Migrating to Minip Bridge 2

This SDK build requires an app that provides `window.__minipRuntime` with runtime
contract version `1` and a read-only `apiVersion` property. It reports
`BRIDGE_UNAVAILABLE` when that runtime or property is missing, including on
earlier app builds with runtime version `1` that do not yet support API version
selection. Update the Minip app when updating this SDK. Importing the SDK itself
does not require the runtime; the check happens before a native API is called.

The public SDK 2 function signatures, result types, and error codes remain unchanged. Rebuild a
mini app to use the updated SDK. Previously published SDKs that bundle their own
MessagePack codec still work in the updated app through the existing V2 handler
and synchronous prompt transport. This migration does not replace those entry
points, and a new SDK does not silently bundle a fallback codec for older apps.

<!-- LEGACY_BRIDGE_COMPAT: Remove this paragraph when retiring SDK 1.x. -->
The app temporarily also accepts SDK 1.x requests through a separate JSON adapter.
Existing mini apps can keep using their bundled SDK while they migrate. SDK 2
continues to use MessagePack exclusively. See the
[compatibility removal guide](LEGACY_COMPATIBILITY.md) for the adapter's scope and
the marked code to remove after the transition period.

For browser modules, use:

```js
import * as minip from "https://cdn.jsdelivr.net/npm/minip-bridge@2/dist/index.mjs";
```

The SDK's browser bundles no longer include a MessagePack codec. The app injects
the runtime before page scripts execute, including in child frames, without a
network request. The SDK retains API wrappers, parameter handling, local error
classes, and types.

## app.json API versions and filesystem paths

`app.json` selects the host API behavior for the whole mini app:

```json
{
  "appId": "your-stable-app-id",
  "name": "my-app",
  "homepage": "index.html",
  "apiVersion": 2
}
```

The host currently supports API versions `1` and `2`. An omitted declaration
(or `null`) selects version `1`; it never means the newest version. Unsupported
versions are rejected during installation, development connection, and launch.
Invalid nonpositive declarations are rejected too. New project templates use
version `2`, while builds and updates preserve an existing project's declaration.

This number is independent of the mini app's own `version`, the npm SDK version,
the Minip app's release version, and the bridge calling/MessagePack versions.
Only breaking API behavior changes require a new API level. An SDK update does
not opt a project into new behavior; update the declaration after adapting its
code and saved paths.

The API level stays fixed for a running session. Close a running mini app before
installing an update that changes its level; an in-app update attempting this
fails with `INVALID_STATE` before replacing any package files. Updates that keep
the same API level retain their existing behavior.

For API version 2, paths belong to the current mini app's virtual filesystem:

| Path | Contents and permissions |
| --- | --- |
| `/` | Read-only virtual root; `readdir("/")` returns `app`, `data`, and `tmp` |
| `/app` | Read-only installed package, including `app.json` |
| `/data` | Persistent files in the existing `appdata/<appId>` directory |
| `/tmp` | Writable files belonging to the current running mini-app session |

The root supports `access`, `stat`, `readdir`, and read-only directory
descriptors. Mount points cannot be removed or renamed. Write operations on
`/app`, including write-capable `open` flags, descriptor writes, renames, and
SQLite opens, fail with `PERMISSION_DENIED`. Package files can be copied into a
writable mount before editing them. Symlinks cannot grant access outside their
mounted directory.

Relative paths use `/data` as the fixed working directory. For example,
`settings.json` and `/data/settings.json` identify the same file. Paths use POSIX
separators and ordinary `.`/`..` normalization. They are filesystem paths, not
URLs: percent sequences, `#`, and `?` in a filename are literal characters.
The virtual filesystem does not add URL routes to `fetch` or HTML elements.

```ts
import * as fs from "minip-bridge/fs";
import * as path from "minip-bridge/path";

const manifest = JSON.parse(await fs.readFile("/app/app.json", "utf-8"));
await fs.writeFile("settings.json", JSON.stringify({ theme: "dark" }));
await fs.writeFile("/tmp/export.csv", "name,value\nexample,1\n");
await fs.copyFile("/app/seed.db", "/data/main.db");
console.log(path.resolve("main.db")); // /data/main.db
```

SQLite opens databases for writing; copy a packaged seed database to `/data`
or `/tmp` before opening it. File descriptors belong to the running mini app and
are closed when that session closes.

Temporary files survive page navigation, page reloads, and development package
refreshes. Closing the mini app removes its temporary directory; abandoned
filesystem sessions are cleaned up when Minip next starts. Temporary files are
not shared with another running session or a later launch. Persistent files
remain where they are, including when an author changes `apiVersion`. Installed
and development projects with the same `appId` still share persistent data.

API version 1 keeps the previous path rules. Every path, including a leading
slash, refers to the app's data directory. This is also true for previously
published SDKs and direct native calls running in a version 1 project.

| API version 1 path | API version 2 path for the same existing file |
| --- | --- |
| `notes/a.txt` | `notes/a.txt` or `/data/notes/a.txt` |
| `/notes/a.txt` | `/data/notes/a.txt` |
| `/app/a.txt` | `/data/app/a.txt` |
| `/data/a.txt` | `/data/data/a.txt` |

Before opting an existing project into version 2, update both code and paths
stored in its databases or configuration. There is no filename-based guessing
or automatic data migration. Relative data paths generally need no changes.
`path.resolve()` uses `/` in version 1 and `/data` in version 2. Version 2's
`path.relative()` resolves relative inputs from `/data` and returns `""` for
identical paths; version 1 retains the old results. Without a native runtime,
path utilities default to version 2, while filesystem calls still require Minip.

### Development package files

For version 2 projects, `vite-plugin-minip` prepares a complete build in a
private temporary output directory. Minip downloads and verifies that package
before loading the first page, then mounts its files at `/app` and runs its pages
from the same local package. This supports
the same synchronous operations and file descriptors as an installed package.
The source tree and `node_modules` are not mounted. For example,
`public/seed.db` becomes `/app/seed.db`; transformed assets use their built names.

While a phone is connected, changes trigger package rebuilds when Minip checks
for updates. A complete new package replaces `/app` before the pages reload.
Persistent and temporary data keep their session. A failed build or download
leaves the last complete package available and is retried; details appear in
the Vite terminal or Minip development logs. Snapshot builds use the current
Vite mode and configured plugins, use relative asset URLs for local loading, and
relocate all Rollup outputs under the temporary package root. Outputs outside
the configured `build.outDir` are rejected before writing. The first connection
and updates include build and transfer time. Browser previews retain Vite HMR;
native API 2 pages only reload after their complete package is available, including
when live sources change again during a build or download.

Rescan after changing native app settings. Changing `appId` or `apiVersion`
requires a new development session; once detected, further native calls fail
with `INVALID_STATE` until reconnecting. Version 1 development sessions keep
the original metadata-only behavior.

## Built-in runtime and direct calls

The page-visible runtime has this contract:

```ts
interface BridgeRequest {
  api: string;
  data?: unknown; // A plain parameter object, when needed.
}

interface MinipRuntime {
  readonly version: number; // Currently 1; independent of SDK and wire versions.
  readonly apiVersion: number; // Effective app.json API level for this document.
  invoke<T = void>(request: BridgeRequest): Promise<T>;
  invokeSync<T = void>(request: BridgeRequest): T;
}
```

Both types are exported by `minip-bridge`. Runtime version `1` describes the
JavaScript calling contract; native packets continue to use the existing
MessagePack V2 protocol. The runtime is available as `window.__minipRuntime` in
the page's JavaScript world. Its methods and version are read-only. Each document
has its own instance. The `apiVersion` getter reads the selected version lazily
and caches it for that document, so preloaded WebViews do not access an app early.
Native callers can also use the synchronous `getAPIVersion` API.

When using raw calls without this SDK, check `runtime.apiVersion` before relying
on version 2 paths. Older Minip builds do not understand the new manifest field;
this SDK's runtime check prevents them from interpreting new paths as old ones.

No SDK import, module loader, or build tool is needed for a direct call:

```js
const runtime = window.__minipRuntime;

runtime.invoke({
  api: "setKVStorage",
  data: { key: "theme", value: "dark" },
}).then(() => {
  const theme = runtime.invokeSync({
    api: "getKVStorage",
    data: { key: "theme" },
  });
  console.log(theme);
}).catch(error => {
  console.error(error.code, error.message, error.api);
});
```

Requests are ordinary JavaScript objects. The runtime validates their transferable
values, encodes requests, calls the native transport, and decodes replies. Results
are returned directly; failures reject the promise or throw synchronously. Raw
errors are `Error` objects named `MinipError`, with `code`, `message`, `api`, and
optional `details` and `cause`. Branch on `code` when calling the runtime directly.
SDK calls reconstruct errors using the SDK's own `MinipError` constructor, so
existing `instanceof MinipError` checks keep working across the two bundles.

Use native API names without a `Sync` suffix for either entry point. The existing
native synchronous allowlist still applies; unsupported synchronous operations
throw `NOT_SUPPORTED`. Direct callers must provide the native parameter shape;
SDK-specific defaults, argument conversion, event helpers, and resource wrappers
are not applied. Standard native validation and resource checks remain in effect.

## Results and errors

Every SDK 2 native API returns its value directly. Mutations without a result return
`void`; asynchronous APIs return `Promise<T>`. There is no public response envelope,
success code, `MResponse`, `MRequest`, `isSuccess()`, or `hasData()`.

Both synchronous and asynchronous failures are `MinipError` instances. Use `code`
for program logic and `message` for diagnostics. `api` identifies the requested API;
optional `details` contains native context, such as the invalid parameter or SQLite
error code. Transport failures can also expose the original `cause`.

```ts
import { MinipError, MinipErrorCode } from "minip-bridge";
import { readFile, readFileSync } from "minip-bridge/fs";

try {
  const bytes = await readFile("notes.txt"); // Uint8Array
  const text = readFileSync("notes.txt", "utf-8"); // string
  console.log(bytes.length, text);
} catch (error) {
  if (error instanceof MinipError && error.code === MinipErrorCode.NOT_FOUND) {
    console.log("The file does not exist yet.");
  } else {
    throw error;
  }
}
```

| Code | Meaning |
| --- | --- |
| `INVALID_ARGUMENT` | Missing, unsupported, or invalid API input |
| `API_NOT_FOUND` | Unknown native API name |
| `NOT_SUPPORTED` | Operation unavailable on the requested transport |
| `NOT_FOUND` | Requested resource does not exist |
| `ALREADY_EXISTS` | Creation conflicts with an existing resource |
| `PERMISSION_DENIED` | App or system permission denied |
| `INVALID_STATE` | Closed database, invalid file descriptor, or unavailable page |
| `IO_ERROR` | Filesystem or other I/O operation failed |
| `DATABASE_ERROR` | SQLite preparation or execution failed |
| `BRIDGE_UNAVAILABLE` | Required native handler is missing |
| `BRIDGE_ERROR` | WebKit transport failed or prompt returned no response |
| `INVALID_RESPONSE` | Native reply could not be decoded or validated |
| `INTERNAL_ERROR` | Unexpected native failure |

`MinipError.code` is a string so callers can handle future native error codes.
Do not branch on message text or native numeric error codes.

## Missing values and cancellation

| API or situation | Result |
| --- | --- |
| Missing KV or memory-storage key | `null` |
| Clipboard has no text | `null` |
| Picker or QR scanner canceled | `null` |
| Alert dismissed without choosing an action | `null` |
| Alert action, including a configured cancel action | `{ action, inputs }` |
| SQLite query with no rows | `[]` |
| SQLite iterator exhausted | `null` |
| Mutation succeeded without a result | `undefined` / `void` |
| Reading a missing file | Throws `MinipError` with `NOT_FOUND` |

Empty strings and empty binary values remain distinct from `null`. `existsSync`
returns `false` only for `NOT_FOUND`; other errors still throw.

## Binary data and integers

File APIs accept and return `Uint8Array`, transmitted using MessagePack's `bin`
type. Remove manual Base64 conversions. Buffer views retain their byte offset and
length; zero-length reads and writes are supported. Pass an encoding to `readFile`
or `readFileSync` to receive decoded text.

SQLite accepts `Uint8Array` parameters as BLOBs and returns BLOB columns as
`Uint8Array`. Empty BLOBs remain binary values; SQL NULL remains `null`. Strings
containing NUL and Unicode round-trip without truncation.

Signed and unsigned 64-bit integers are supported by the bridge. Decoded integers
within JavaScript's safe range become `number`; larger values become `bigint`.
Use a `bigint` input for exact integers beyond `Number.MAX_SAFE_INTEGER`. SQLite
parameters must fit its signed 64-bit integer range. SQLite row IDs and integer
columns may therefore be `number | bigint`.

API inputs support finite numbers, 64-bit bigints, strings, booleans, `null`, plain
objects, arrays, and `Uint8Array`. Object properties set to `undefined` are omitted;
`undefined` array elements become `null`. Date instances, functions, arbitrary
class instances, cyclic values, and MessagePack extensions are unsupported.

`sqliteOpenDB(path)` now returns the numeric database handle directly. Prepared
statements are consumed by `sqliteStatementAll` or `sqliteStatementRun`, or released
when an iterator finishes. Always close databases when finished. The bundled
Kysely adapter handles iterator completion and early release.

## SDK 2 native protocol

The runtime's asynchronous handler is `MinipNativeInteractionV2`. Synchronous calls
use `window.prompt` with the same codec and API names. SDK methods retain their
`Sync` suffix; native request names do not have one. Published SDKs that perform
their own encoding continue to use these same transports.

Each packet is one MessagePack value, transported as a string with each byte mapped
to the code unit U+0000 through U+00FF. The complete request and reply use this format,
including binary fields; no JSON or Base64 wrapper remains.

```ts
// Request
{ api: "fsReadFile", data: { path: "notes.txt" } }

// Success; omit data for void, include data: null for a nullable result
{ ok: true, data: new Uint8Array([0, 128, 255]) }

// Failure
{ ok: false, error: { code: "NOT_FOUND", message: "...", details: { /* optional */ } } }
```

Swift API implementations use return values and `throws` / `async throws`.
The dispatcher encodes business failures into the error envelope. WebKit's separate
error-message channel is reserved for failures that prevent encoding a reply.
Incoming frames are validated before reaching the MessagePack decoder.

## Validation

The workspace's pnpm patch for `@msgpack/msgpack` preserves `__proto__` map keys
as ordinary own properties without changing object prototypes. Keep this patch
when rebuilding the app's runtime; `pnpm install` applies it automatically.

From the repository root:

```sh
pnpm install
pnpm bridge:build
pnpm demo:build
pnpm lsp:build
```

`pnpm bridge:build` builds both the npm SDK and the self-contained injected script
at `ios/minip/Resources/BridgeRuntime/minip-runtime.js`. The script is committed
as an app resource, so Xcode does not need Node.js to build the app. Rebuild it
after changing the runtime, its shared error definitions, or its codec dependency.

Build the Minip app with `ios/minip.xcodeproj`. Check compatibility API by API
using existing Demo mini apps with SDK 1.x and the previously bundled SDK 2. Check
the current SDK using a rebuilt Demo in `packages/demo`, and exercise direct
`invoke` and `invokeSync` calls in a page that does not load the SDK. Install the
updated app before testing a mini app rebuilt with the hosted-runtime SDK.
