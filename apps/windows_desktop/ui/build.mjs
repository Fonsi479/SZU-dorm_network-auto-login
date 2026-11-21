import { createHash } from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

const ui = new URL("./", import.meta.url);
const build = new URL("../../../build/", ui);
const output = new URL("windows-assets/ui/", build);
const [template, style, script] = await Promise.all([
  readFile(new URL("index.html", ui), "utf8"),
  readFile(new URL("style.css", ui), "utf8"),
  readFile(new URL("windows-ui/app.js", build), "utf8"),
]);

// HTML parsers normalize CRLF before checking CSP hashes. Produce the same
// byte stream during native Windows builds and cross-platform preview builds.
const normalize = (text) => text.replace(/\r\n?/g, "\n");
const hash = (text) => "'sha256-" + createHash("sha256").update(text).digest("base64") + "'";
const css = normalize(style);
const js = normalize(script);
const csp = [
  "default-src 'none'", "base-uri 'none'", "form-action 'none'",
  "object-src 'none'", "connect-src 'none'",
  "script-src " + hash(js), "style-src " + hash(css), "img-src data:",
].join("; ");
if (/<\/script/i.test(js) || /<\/style/i.test(css)) {
  throw new Error("An asset contains an HTML closing tag");
}

function replaceOnce(html, pattern, replacement) {
  if (Array.from(html.matchAll(pattern)).length !== 1) {
    throw new Error("Expected exactly one template insertion point for " + pattern);
  }
  return html.replace(pattern, () => replacement);
}

let html = normalize(template);
html = replaceOnce(html, /<meta charset="utf-8">/gi, '<meta charset="utf-8">\n<meta http-equiv="Content-Security-Policy" content="' + csp + '">');
html = replaceOnce(html, /<link\b[^>]*href=["'](?:\.\/)?style\.css["'][^>]*>/gi, "<style>" + css + "</style>");
html = replaceOnce(html, /<script\b[^>]*src=["'](?:\.\/)?app\.js["'][^>]*>\s*<\/script>/gi, "<script>" + js + "</script>");
await mkdir(output, { recursive: true });
await writeFile(new URL("index.html", output), html, "utf8");
console.log("Built " + fileURLToPath(new URL("index.html", output)));
