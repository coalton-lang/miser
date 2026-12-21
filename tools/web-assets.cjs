// Prepend the exact set of published assets to the standalone browser loader.
const {createHash} = require('node:crypto');
const {readFileSync, readdirSync, statSync} = require('node:fs');
const {basename, join} = require('node:path');
const [loader, ...files] = process.argv.slice(2);
const assets = {};
function index(file, name) {
    if (statSync(file).isDirectory()) {
        for (const child of readdirSync(file)) index(join(file, child), name + '/' + child);
    } else {
        assets[name] = createHash('sha256').update(readFileSync(file)).digest('hex');
    }
}
for (const file of files) index(file, basename(file));
console.log('var miserAssets = ' + JSON.stringify(assets) + ';');
process.stdout.write(readFileSync(loader));
