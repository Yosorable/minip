import { createHash } from "node:crypto";
import { constants, createReadStream } from "node:fs";
import { copyFile, mkdir, mkdtemp, realpath, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import type { Plugin, PluginOption, ResolvedConfig, Rollup, ViteDevServer } from "vite";
import type { Manifest } from "./index";

export const DEVELOPMENT_BUILD_PLUGIN = "minip:development-package";

interface DevelopmentManifest {
  version: 1;
  app: Manifest;
  snapshot?: { sha256: string };
}

interface SnapshotFile {
  path: string;
  size: number;
}

/** Complete, immutable packages for the native /app mount during Vite development. */
export class DevelopmentFiles {
  private generation = 0;
  private builtGeneration = -1;
  private current?: DevelopmentManifest;
  private pending?: Promise<DevelopmentManifest>;
  private directory?: Promise<string>;
  private closed = false;
  private snapshots = new Map<string, SnapshotFile>();
  private readonly changed = () => { this.generation += 1; };

  constructor(
    private readonly config: ResolvedConfig,
    private readonly server: ViteDevServer,
    private readonly readApp: () => Promise<Manifest>,
    private readonly packageApp: (config: ResolvedConfig) => Promise<{ archivePath: string; app: Manifest }>,
  ) {
    server.watcher.on("all", this.changed);
  }

  async manifest(): Promise<DevelopmentManifest> {
    if (this.closed) throw new Error("The development server is closing.");
    const app = await this.readApp();
    // LEGACY_API_V1_COMPAT: Older projects do not need a native package mirror.
    if ((app.apiVersion ?? 1) === 1) return { version: 1, app };
    if (this.current && this.builtGeneration === this.generation) return this.current;
    if (!this.pending) {
      this.pending = this.buildSnapshot().finally(() => { this.pending = undefined; });
    }
    return this.pending;
  }

  archive(sha256: string): SnapshotFile | undefined {
    return /^[a-f0-9]{64}$/.test(sha256) ? this.snapshots.get(sha256) : undefined;
  }

  async close(): Promise<void> {
    this.closed = true;
    this.server.watcher.off("all", this.changed);
    await this.pending?.catch(() => {});
    const directory = await this.directory?.catch(() => undefined);
    if (directory) await rm(directory, { recursive: true, force: true });
    this.snapshots.clear();
  }

  private async buildSnapshot(): Promise<DevelopmentManifest> {
    await this.validateBuildPlugins(this.config.inlineConfig.plugins ?? []);
    // Keep the CommonJS plugin entry usable with Vite's ESM-only Node API too.
    const { createBuilder } = await import("vite");
    const generation = this.generation;
    this.directory ??= mkdtemp(path.join(tmpdir(), "minip-dev-package-"));
    const directory = await this.directory;
    const outDir = path.join(directory, "build");
    const root = await realpath(this.config.root);
    const publicDir = this.config.publicDir
      ? await realpath(this.config.publicDir).catch((error: NodeJS.ErrnoException) => {
        if (error.code === "ENOENT") return this.config.publicDir;
        throw error;
      })
      : false;
    const marker: Plugin = {
      name: DEVELOPMENT_BUILD_PLUGIN,
      enforce: "post",
      outputOptions: {
        order: "post",
        handler(output) {
          const relative = output.dir && path.relative(outDir, path.resolve(output.dir));
          if (output.file || !output.dir || relative === undefined || relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) {
            throw new Error("[minip] A build plugin changed the native package output to a directory outside its temporary build.");
          }
        },
      },
    };

    this.config.logger.info("[minip] Building the native /app files…");
    // Reload the project's config to obtain fresh plugin instances. Sharing a
    // stateful plugin with the running dev server would change its resolved config.
    const builder = await createBuilder({
      ...this.config.inlineConfig,
      root,
      configFile: this.config.configFile ?? false,
      mode: this.config.mode,
      // Native pages execute this package, so asset URLs must work from its local root.
      base: "./",
      publicDir,
      envDir: this.config.envDir,
      logLevel: "warn",
      plugins: [marker],
      build: { ...this.config.inlineConfig.build, emptyOutDir: true, write: true, watch: null },
    }, true);
    const buildConfig = builder.config;
    const environment = builder.environments.client;
    if (!environment || buildConfig.build.ssr || buildConfig.build.lib) {
      throw new Error("[minip] Native packages require a frontend app with an HTML entry.");
    }
    // configResolved hooks run concurrently, even with order: 'post'. Wait for
    // all of them before isolating outputs, and only then start Vite's build.
    const builds = new Set([
      buildConfig.build,
      ...Object.values(buildConfig.environments).map((entry) => entry.build),
      environment.config.build,
    ]);
    for (const options of builds) {
      const originalOutDir = path.resolve(buildConfig.root, options.outDir);
      const output = options.rollupOptions.output;
      const relocate = (entry: Rollup.OutputOptions) => {
        if (entry.file) throw new Error("[minip] Native packages require Rollup output.dir instead of output.file.");
        const relative = path.relative(originalOutDir, path.resolve(buildConfig.root, entry.dir ?? options.outDir));
        if (relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) {
          throw new Error("[minip] Native package builds require every Rollup output.dir to be inside build.outDir.");
        }
        return { ...entry, dir: path.join(outDir, relative) };
      };
      // Do not mutate rollupOptions shared by the top-level and environment configs.
      options.rollupOptions = { ...options.rollupOptions, output: output && (Array.isArray(output) ? output.map(relocate) : relocate(output)) };
      options.outDir = outDir;
      options.emptyOutDir = true;
      options.write = true;
      options.watch = null;
    }
    if (this.closed) throw new Error("The development server closed before the package was ready.");
    await builder.build(environment);
    if (this.closed) throw new Error("The development server closed before the package was ready.");
    const packaged = await this.packageApp(buildConfig);
    const hash = createHash("sha256");
    for await (const chunk of createReadStream(packaged.archivePath)) hash.update(chunk);
    const sha256 = hash.digest("hex");
    const snapshotsDirectory = path.join(directory, "snapshots");
    await mkdir(snapshotsDirectory, { recursive: true });
    const snapshotPath = path.join(snapshotsDirectory, `${sha256}.zip`);
    if (!this.snapshots.has(sha256)) {
      await copyFile(packaged.archivePath, snapshotPath, constants.COPYFILE_FICLONE);
      this.snapshots.set(sha256, { path: snapshotPath, size: (await stat(snapshotPath)).size });
    }
    // Refresh insertion order even if a rebuild produced an identical archive.
    const snapshot = this.snapshots.get(sha256)!;
    this.snapshots.delete(sha256);
    this.snapshots.set(sha256, snapshot);
    while (this.snapshots.size > 2) {
      const previous = this.snapshots.entries().next().value!;
      this.snapshots.delete(previous[0]);
      await rm(previous[1].path, { force: true });
    }
    this.current = { version: 1, app: packaged.app, snapshot: { sha256 } };
    this.builtGeneration = generation;
    this.config.logger.info("[minip] Native /app files are ready.");
    return this.current;
  }

  private async validateBuildPlugins(option: PluginOption): Promise<void> {
    const plugin = await option;
    if (!plugin) return;
    if (Array.isArray(plugin)) {
      for (const child of plugin) await this.validateBuildPlugins(child);
      return;
    }
    if (plugin.apply === "serve" || plugin.name === "vite-plugin-minip" || plugin.name === "vite-plugin-minip:package") return;
    throw new Error(`[minip] Declare build plugin "${plugin.name}" in a Vite config file. Native package builds need fresh plugin instances; inline build plugins cannot be shared with the running development server.`);
  }
}
