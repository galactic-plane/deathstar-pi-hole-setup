// Runs functions from a web page's scripts without a browser, for the suites in tests/.
"use strict";
const fs = require("fs");

// The named top-level functions of the page, evaluated after `stubs` (which defines `els`, the
// elements the functions wrote to, and whatever else they call)
function load(file, names, stubs) {
    const page = fs.readFileSync(file, "utf8");
    const source = names.map(name => {
        const found = page.match(new RegExp("^(?:async )?function " + name + "\\(.*$", "m"));
        if (!found) throw new Error("no function " + name);
        const count = c => found[0].split(c).length;
        return count("{") === count("}") ? found[0]
            : page.slice(found.index, page.indexOf("\n}", found.index) + 2);
    }).join("\n");
    return new Function(stubs + "\n" + source + "\nreturn {" + names.join(",") + ", els};")();
}

// Prints "name<TAB>got<TAB>want", what the suites compare; what fn throws is a result too
async function check(name, fn, want) {
    let got;
    try {
        got = JSON.stringify(await fn());
    } catch (e) {
        got = "raised " + e.name;
    }
    console.log([name, got, JSON.stringify(want)].join("\t"));
}

module.exports = { load, check };
