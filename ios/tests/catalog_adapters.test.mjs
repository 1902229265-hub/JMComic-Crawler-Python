// Executes the exact bundled adapter source under Node's VM, not JavaScriptCore.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";
import { test } from "node:test";

const swift = readFileSync(new URL("../PocketJM/CatalogAdapters.swift",import.meta.url),"utf8");
function context(name) {
    const marker = 'static let ' + name + ' = #"""';
    const script = swift.split(marker)[1].split('"""#')[0];
    const ctx = vm.createContext(Object.create(null));
    vm.runInContext(script,ctx,{timeout:500});
    return ctx;
}
function invoke(ctx,name,payload) {
    ctx.input = JSON.stringify(payload);
    return JSON.parse(vm.runInContext(name + "(input)",ctx,{timeout:500}));
}
const uuid = "12345678-1234-1234-1234-123456789abc";
const md = (extra={}) => ({type:"manga",id:uuid,attributes:{title:{zh:"测试漫画",en:"Other"},description:{en:"<b>Example</b>"},contentRating:"safe",year:2022,...extra}});
const al = (extra={}) => ({id:7,type:"MANGA",isAdult:false,title:{native:"本",romaji:"Book"},description:"<i>Sample</i>",genres:["Action"],...extra});

test("MangaDex search details and localization",() => {
    const c=context("mangaDex");
    const rows=invoke(c,"search",{result:"ok",data:[md()]});
    assert.equal(rows[0].title,"测试漫画");
    assert.equal(rows[0].externalID,uuid);
    assert.equal(invoke(c,"detail",{result:"ok",data:md()}).summary,"Example");
});
test("MangaDex alternate title and fail closed rating",() => {
    const c=context("mangaDex");
    const rows=invoke(c,"search",{result:"ok",data:[md({title:{},altTitles:[{ja:"代替"}]}),md({contentRating:null}),md({contentRating:"pornographic"}),{...md(),id:"../../account"}]});
    assert.deepEqual(rows.map(x=>x.title),["代替"]);
});
test("AniList search and detail",() => {
    const c=context("aniList");
    assert.equal(invoke(c,"search",{data:{Page:{media:[al()]}}})[0].title,"Book");
    assert.equal(invoke(c,"detail",{data:{Media:al()}}).summary,"Sample");
});
test("AniList filters non-manga and missing/adult ratings",() => {
    const c=context("aniList");
    assert.equal(invoke(c,"search",{data:{Page:{media:[al({type:"ANIME"}),al({isAdult:true}),al({isAdult:null}),al({id:-1})]}}}).length,0);
});
test("both adapters reject malformed API responses",() => {
    assert.throws(()=>invoke(context("mangaDex"),"search",{result:"error"}));
    assert.throws(()=>invoke(context("aniList"),"search",{errors:[{message:"no"}]}));
    assert.throws(()=>invoke(context("aniList"),"detail",{data:{Media:null}}));
});
test("result count and length limits",() => {
    const c=context("mangaDex");
    const rows=invoke(c,"search",{result:"ok",data:Array.from({length:40},()=>md({title:{en:"A".repeat(1000)},description:{en:"B".repeat(20000)}}))});
    assert.equal(rows.length,15);
    assert.equal(rows[0].title.length,240);
    assert.equal(rows[0].summary.length,4000);
});
test("JSON input is data, not executable code",() => {
    const c=context("aniList");
    const p='"); globalThis.compromised=true; //';
    const x=invoke(c,"detail",{data:{Media:al({title:{english:p}})}});
    assert.equal(x.title,p);
    assert.equal(vm.runInContext("typeof compromised",c),"undefined");
});
test("no injected native, filesystem, network or cookie API",() => {
    for(const name of ["mangaDex","aniList"]) {
        const c=context(name);
        assert.equal(vm.runInContext("[typeof require,typeof process,typeof fetch,typeof XMLHttpRequest,typeof document,typeof Network,typeof localStorage,typeof FileManager].join(',')",c),Array(8).fill("undefined").join(","));
    }
});
