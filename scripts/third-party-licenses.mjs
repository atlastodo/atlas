#!/usr/bin/env node
// The third-party notices of what a release ships: the server and client core's Rust crates
// (`cargo metadata`, the normal-dependency closure of atlas-server and atlas-bridge), grouped by
// identical licence text, as THIRD_PARTY_NOTICES.txt in the server image and on the GitHub
// Release. cargo-deny (deny.toml) gates which licences those crates may have.
//
//   node scripts/third-party-licenses.mjs --notices FILE
//
// Needs cargo on PATH. Plain Node, no dependencies.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(import.meta.dirname, "..");

function rustPackages() {
  const meta = JSON.parse(
    execFileSync(
      "cargo",
      [
        "metadata",
        "--format-version",
        "1",
        "--locked",
        "--filter-platform",
        "x86_64-unknown-linux-gnu",
      ],
      { cwd: ROOT, encoding: "utf8", maxBuffer: 256 * 1024 * 1024 },
    ),
  );
  const byId = new Map(meta.packages.map((p) => [p.id, p]));
  const nodes = new Map(meta.resolve.nodes.map((n) => [n.id, n]));
  // The Rust binaries a release ships: the server and the client core bridge.
  const shipped = ["atlas-server", "atlas-bridge"];
  const roots = meta.packages.filter((p) => shipped.includes(p.name));
  const seen = new Set();
  const queue = roots.map((p) => p.id);
  while (queue.length) {
    const id = queue.shift();
    if (seen.has(id)) continue;
    seen.add(id);
    for (const dep of nodes.get(id)?.deps ?? []) {
      if (dep.dep_kinds.some((k) => k.kind === null)) queue.push(dep.pkg);
    }
  }
  const workspace = new Set(meta.workspace_members);
  return [...seen]
    .filter((id) => !workspace.has(id))
    .map((id) => byId.get(id))
    .map((p) => ({
      name: p.name,
      version: p.version,
      license: p.license ?? (p.license_file ? `see ${p.license_file}` : "UNKNOWN"),
      dir: path.dirname(p.manifest_path),
    }))
    .sort((a, b) => a.name.localeCompare(b.name) || a.version.localeCompare(b.version));
}

/** The licence and notice files a package ships, in a stable order. */
function licenseTexts(dir) {
  let files;
  try {
    files = fs.readdirSync(dir);
  } catch {
    return [];
  }
  return files
    .filter((f) => /^(licen[cs]e|copying|notice)([-_.].*)?$/i.test(f))
    .filter((f) => fs.statSync(path.join(dir, f)).isFile())
    .sort()
    .map((f) => fs.readFileSync(path.join(dir, f), "utf8").trim());
}

function writeNotices(file) {
  const out = [
    "Atlas third-party notices",
    "",
    "Atlas is licensed under the GNU Affero General Public License v3.0 only. It includes the",
    "third-party software below, each under its own licence. Packages with identical licence texts",
    "share one copy of the text.",
    "",
  ];
  const section = (title, pkgs) => {
    // Group packages by their exact licence text, so the many identical texts appear once.
    const groups = new Map();
    for (const p of pkgs) {
      const texts = licenseTexts(p.dir);
      const key = texts.length
        ? texts.join("\n\n")
        : `(No licence file is included; the package declares: ${p.license})`;
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(`${p.name} ${p.version} (${p.license})`);
    }
    out.push("=".repeat(78), title, "=".repeat(78), "");
    for (const [text, names] of groups) {
      out.push(...names, "", text, "", "-".repeat(78), "");
    }
  };
  section("Rust crates (the server and client core)", rustPackages());
  fs.writeFileSync(file, out.join("\n"));
  console.log(`Wrote ${file} (${(fs.statSync(file).size / 1024).toFixed(0)} KiB)`);
}

if (import.meta.main ?? process.argv[1] === import.meta.filename) {
  const at = process.argv.indexOf("--notices");
  if (at < 0 || !process.argv[at + 1]) {
    console.error("usage: third-party-licenses.mjs --notices FILE");
    process.exit(2);
  }
  writeNotices(process.argv[at + 1]);
}
