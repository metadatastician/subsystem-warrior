#!/usr/bin/env bun
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell <j.d.a.jewell@open.ac.uk>
//
// payload.js - materialise or check the E1 payload tree (card E1, "Payload").
//
//   payload.js write <payload.json> <dir>   create <dir> (must not exist)
//   payload.js check <payload.json> <dir>   compare <dir> with the spec
//
// Both print the tree's file list to stdout as I-JSON: path, type, mode,
// size and sha256 (of the full logical content, holes read as zeros). E2
// measures recovery against this list. Run with bun or node.
//
// What it does not do: set the owner. mke2fs -d copies each file's uid and
// gid, so the ext4 step must run as uid 0 or from a tarball (E1-L ext4 step).
// Exit: 0 = done / tree matches; 1 = tree differs from the spec; 2 = usage,
// spec or I/O error.
"use strict";

const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");

const BLOCK = 32; // bytes per SHA-256 output

function die(code, msg) {
  process.stderr.write(`payload: ${msg}\n`);
  process.exit(code);
}

/** The content stream of `rel`, bytes [from, to). */
function stream(seed, rel, from, to) {
  const out = Buffer.alloc(to - from);
  let k = Math.floor(from / BLOCK);
  let o = 0;
  while (o < out.length) {
    const h = crypto.createHash("sha256").update(`${seed}:${rel}:${k}`).digest();
    const start = k * BLOCK;
    const a = Math.max(from, start) - start;
    const b = Math.min(to, start + BLOCK) - start;
    h.copy(out, o, a, b);
    o += b - a;
    k += 1;
  }
  return out;
}

/** Expand the spec into a sorted list of concrete entries. */
function expand(spec) {
  if (spec.schema !== "subsystem-warrior-payload/1") die(2, `unknown schema ${spec.schema}`);
  if (!Number.isInteger(spec.mtime) || typeof spec.seed !== "string") die(2, "spec needs an integer mtime and a string seed");
  const list = [];
  for (const e of spec.entries) {
    if (typeof e.path !== "string" || e.path.startsWith("/") || e.path.split("/").includes("..")) die(2, `bad path ${e.path}`);
    if (e.type === "fill") {
      for (let i = 0; i < e.count; i++) {
        let name = e.name_prefix + String(i).padStart(e.digits, "0") + "-";
        if (name.length > e.name_length || e.name_length > 255) die(2, `fill name too long in ${e.path}`);
        name = name.padEnd(e.name_length, e.pad_char);
        list.push({ path: `${e.path}/${name}`, type: "file", mode: e.mode, size: 0 });
      }
    } else if (e.type === "text") {
      list.push({ path: e.path, type: "text", mode: e.mode, text: e.text, size: Buffer.byteLength(e.text) });
    } else if (["dir", "file", "sparse"].includes(e.type)) {
      list.push({ ...e });
    } else {
      die(2, `unknown entry type ${e.type} at ${e.path}`);
    }
  }
  for (const e of list) {
    if (e.type === "sparse") {
      let end = 0;
      for (const r of e.runs) {
        if (r.offset < end || r.offset + r.len > e.size) die(2, `runs of ${e.path} overlap or pass the end`);
        end = r.offset + r.len;
      }
    }
  }
  list.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  return list;
}

/** The full logical content of a non-directory entry. */
function content(seed, e) {
  if (e.type === "text") return Buffer.from(e.text);
  if (e.type === "file") return stream(seed, e.path, 0, e.size);
  const buf = Buffer.alloc(e.size); // holes read as zeros
  for (const r of e.runs) stream(seed, e.path, r.offset, r.offset + r.len).copy(buf, r.offset);
  return buf;
}

function sha256(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex");
}

function listing(seed, list) {
  return list.map((e) =>
    e.type === "dir"
      ? { path: e.path, type: "dir", mode: e.mode }
      : { path: e.path, type: e.type === "sparse" ? "sparse" : "file", mode: e.mode, size: e.size, sha256: sha256(content(seed, e)) },
  );
}

function write(spec, root) {
  if (fs.existsSync(root)) die(2, `${root} exists; write needs a fresh directory`);
  const list = expand(spec);
  fs.mkdirSync(root, { mode: 0o755 });
  for (const e of list) {
    const p = path.join(root, e.path);
    if (e.type === "dir") {
      fs.mkdirSync(p, { recursive: true });
    } else if (e.type === "sparse") {
      const fd = fs.openSync(p, "w");
      fs.ftruncateSync(fd, e.size);
      for (const r of e.runs) {
        const data = stream(spec.seed, e.path, r.offset, r.offset + r.len);
        fs.writeSync(fd, data, 0, data.length, r.offset);
      }
      fs.closeSync(fd);
    } else {
      fs.writeFileSync(p, content(spec.seed, e));
    }
    fs.chmodSync(p, parseInt(e.mode, 8));
  }
  // Times last, deepest first, so adding entries cannot move a directory's mtime.
  const t = spec.mtime;
  for (const e of [...list].reverse()) fs.utimesSync(path.join(root, e.path), t, t);
  fs.chmodSync(root, 0o755);
  fs.utimesSync(root, t, t);
  return list;
}

/** Problems found comparing the tree at `root` with the spec. */
function check(spec, root) {
  const list = expand(spec);
  const problems = [];
  const want = new Set(list.map((e) => e.path));
  const walk = (rel) => {
    for (const name of fs.readdirSync(path.join(root, rel)).sort()) {
      const r = rel ? `${rel}/${name}` : name;
      if (!want.has(r)) problems.push(`${r}: not in the spec`);
      if (fs.lstatSync(path.join(root, r)).isDirectory()) walk(r);
    }
  };
  walk("");
  for (const e of list) {
    const p = path.join(root, e.path);
    let st;
    try {
      st = fs.lstatSync(p);
    } catch {
      problems.push(`${e.path}: missing`);
      continue;
    }
    const isDir = st.isDirectory();
    if (isDir !== (e.type === "dir") || (!isDir && !st.isFile())) {
      problems.push(`${e.path}: wrong type`);
      continue;
    }
    if ((st.mode & 0o7777) !== parseInt(e.mode, 8)) problems.push(`${e.path}: mode ${(st.mode & 0o7777).toString(8)}, want ${e.mode}`);
    if (Math.floor(st.mtimeMs / 1000) !== spec.mtime) problems.push(`${e.path}: mtime ${Math.floor(st.mtimeMs / 1000)}, want ${spec.mtime}`);
    if (!isDir) {
      if (st.size !== e.size) problems.push(`${e.path}: size ${st.size}, want ${e.size}`);
      else if (sha256(fs.readFileSync(p)) !== sha256(content(spec.seed, e))) problems.push(`${e.path}: content differs`);
    }
  }
  return { list, problems };
}

function main() {
  const [cmd, specPath, root] = process.argv.slice(2);
  if (!["write", "check"].includes(cmd) || !specPath || !root) {
    die(2, "usage: payload.js write|check <payload.json> <dir>");
  }
  let spec;
  try {
    spec = JSON.parse(fs.readFileSync(specPath, "utf8"));
  } catch (err) {
    die(2, `cannot read ${specPath}: ${err.message}`);
  }
  if (cmd === "write") {
    const list = write(spec, root);
    process.stdout.write(JSON.stringify({ files: listing(spec.seed, list) }) + "\n");
    return;
  }
  const { list, problems } = check(spec, root);
  for (const p of problems) process.stderr.write(`payload: ${p}\n`);
  process.stdout.write(JSON.stringify({ files: listing(spec.seed, list), problems }) + "\n");
  process.exit(problems.length ? 1 : 0);
}

main();
