// A single fetch supplies exact Crystal source text and relative links to MEMFS.
const fs = require("node:fs");
const path = require("node:path");
const {gzipSync} = require("node:zlib");

const [root, output] = process.argv.slice(2);
const sources = [];
const links = [];
const decoder = new TextDecoder("utf-8", {fatal: true, ignoreBOM: true});

function visit(dir) {
  for (const entry of fs.readdirSync(dir, {withFileTypes: true})) {
    const file = path.join(dir, entry.name);
    const name = path.relative(root, file);
    if (entry.isDirectory()) visit(file);
    else if (entry.isSymbolicLink()) {
      const target = fs.readlinkSync(file);
      const resolved = path.relative(root, path.resolve(dir, target));
      if (path.isAbsolute(target) || resolved === ".." || resolved.startsWith("../")) {
        throw Error("External stdlib link: " + name);
      }
      links.push([name, target]);
    } else if (name === "VERSION" || name.endsWith(".cr")) {
      sources.push([name, decoder.decode(fs.readFileSync(file))]);
    }
  }
}
visit(root);
const archive = gzipSync(JSON.stringify({sources, links}), {level: 9});
fs.writeFileSync(output, archive);
console.log("Stdlib:", sources.length, "files,", links.length, "links,", archive.length, "compressed bytes");
