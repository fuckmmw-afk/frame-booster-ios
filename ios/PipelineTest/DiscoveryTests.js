const assert = require("node:assert/strict");
const vm = require("node:vm");
const fs = require("node:fs");
const code = fs.readFileSync(__dirname + "/../Discovery/SmoothMedia.js", "utf8");
const doc = {
    location: new URL("https://m.ok.ru/video/42"),
    baseURI: "https://m.ok.ru/video/42",
    querySelectorAll: selector => selector === "[data-options]" ? options :
        selector === "iframe" ? [{src: "https://ok.ru/videoembed/42", contentWindow: null}] : []
};
function player(metadata) {
    return {getAttribute: () => JSON.stringify({flashvars: {metadata}})};
}
const meta = {movie: {id:"42"}, videos:[{name:"hd", url:"https://cdn.test/?v=42&sig=1%2B2"}],
              hlsManifestUrl:"https://cdn.test/list?id=42"};
const options = [player(meta), player(JSON.stringify(meta)), player("bad json"),
                 player({movie:{id:99}, videos:[{url:"https://cdn.test/other.mp4"}]})];
const window = {document:doc, location:doc.location, performance:{getEntriesByType:()=>[
    {name:"https://cdn.test/movie", initiatorType:"video"},
    {name:"https://cdn.test/segment.m4s", initiatorType:"video"},
    {name:"https://cdn.test/image.png"}]}};
const context = {window, URL, Set};
vm.runInNewContext(code, context);
let result;
context.ExtensionPreprocessingJS.run({completionFunction: value => { result = value.items; }});
assert.deepEqual(Array.from(result, x => x.url), [meta.videos[0].url, meta.hlsManifestUrl,
    "https://cdn.test/movie", "https://ok.ru/videoembed/42"]);
assert.equal(result[0].label,"OK · hd");
assert.equal(result[3].label,"Страница плеера");
console.log("Video discovery and Safari preprocessing passed");
