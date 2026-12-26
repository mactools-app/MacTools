'use strict';

const {readFileSync, writeFileSync} = require('node:fs');
const {join, resolve} = require('node:path');

const [input, output, installedModule] = process.argv.slice(2);
const modulePath = resolve(installedModule);
if (require(join(modulePath, 'package.json')).version !== '2.6.2') {
    throw new Error('Expected the fixed build-time renderer @resvg/resvg-js 2.6.2.');
}
const {Resvg} = require(modulePath);
const drawings = JSON.parse(readFileSync(input, 'utf8'));
const results = Object.create(null);
for (const [name, encoded] of Object.entries(drawings)) {
    try {
        // Input comes exclusively from the Swift static SVG validator. No font
        // discovery, external references, web context, or asset scripts are used.
        const svg = Buffer.from(encoded, 'base64');
        const rendered = new Resvg(svg, {font: {loadSystemFonts: false}}).render();
        if (rendered.width > 128 || rendered.height > 128) continue;
        results[name] = rendered.asPng().toString('base64');
    } catch {
        // An unsupported source drawing is absent, which triggers normal fallback.
    }
}
writeFileSync(output, JSON.stringify(results));
