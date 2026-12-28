import Foundation
import JavaScriptCore

// Original, bundled data-only adapters. No Venera code or downloaded script is executed.
// Only JSON text crosses the Swift/JavaScript boundary.
enum CatalogAdapters {
    static let mangaDex = #"""
    "use strict";
    function text(x, max) {
        return typeof x === "string" ? x.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim().slice(0,max) : "";
    }
    function localized(value) {
        if (!value || typeof value !== "object") return "";
        const order = ["zh","zh-hk","en","ja","ja-ro"];
        for (const key of order) {
            const v = text(value[key], 10000);
            if (v) return v;
        }
        for (const key of Object.keys(value)) {
            const v = text(value[key], 10000);
            if (v) return v;
        }
        return "";
    }
    function item(row) {
        if (!row || row.type !== "manga" || typeof row.id !== "string" ||
            !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(row.id)) return null;
        const a = row.attributes || {};
        if (a.contentRating !== "safe") return null;
        const alt = Array.isArray(a.altTitles) ? a.altTitles : [];
        const title = text(localized(a.title) || alt.map(localized).find(Boolean), 240);
        if (!title) return null;
        const names = Array.isArray(a.tags) ? a.tags.map(t => text(localized(t && t.attributes && t.attributes.name),80)).filter(Boolean).slice(0,12) : [];
        return {externalID:row.id.toLowerCase(), title, subtitle:text(a.status,100),
            summary:text(localized(a.description),4000), tags:names, year:Number.isInteger(a.year) && a.year > 0 && a.year <= 9999 ? a.year : null};
    }
    function search(payload) {
        const r = JSON.parse(payload);
        if (r.result !== "ok" || !Array.isArray(r.data)) throw Error("invalid catalog response");
        return JSON.stringify(r.data.slice(0,15).map(item).filter(Boolean));
    }
    function detail(payload) {
        const r = JSON.parse(payload);
        if (r.result !== "ok" || !r.data) throw Error("invalid detail");
        return JSON.stringify(item(r.data));
    }
    """#

    static let aniList = #"""
    "use strict";
    function text(x, max) {
        return typeof x === "string" ? x.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim().slice(0,max) : "";
    }
    function item(a) {
        if (!a || a.type !== "MANGA" || a.isAdult !== false || !Number.isInteger(a.id) ||
            a.id <= 0 || a.id > 2147483647 || !a.title) return null;
        const title = text(a.title.english || a.title.romaji || a.title.native,240);
        if (!title) return null;
        const tags = Array.isArray(a.genres) ? a.genres.map(t => text(t,80)).filter(Boolean).slice(0,12) : [];
        const year = a.startDate && a.startDate.year;
        return {externalID:String(a.id), title, subtitle:text(a.status,100),
            summary:text(a.description,4000), tags, year:Number.isInteger(year) && year > 0 && year <= 9999 ? year : null};
    }
    function search(payload) {
        const r = JSON.parse(payload);
        if (r.errors && r.errors.length) throw Error("catalog API error");
        if (!r.data || !r.data.Page || !Array.isArray(r.data.Page.media)) throw Error("invalid catalog response");
        return JSON.stringify(r.data.Page.media.slice(0,15).map(item).filter(Boolean));
    }
    function detail(payload) {
        const r = JSON.parse(payload);
        if (r.errors && r.errors.length) throw Error("catalog API error");
        if (!r.data || !r.data.Media) throw Error("invalid detail");
        return JSON.stringify(item(r.data.Media));
    }
    """#

    static func decode<T: Decodable>(_ type: T.Type, source: CatalogSource, detail: Bool, data: Data) throws -> T {
        guard data.count <= CatalogTransport.maxBytes, let input = String(data: data, encoding: .utf8),
              let context = JSContext() else { throw Issue("无法读取来源数据") }
        // Context has no native exports, no injected network or filesystem functions.
        var failed = false
        context.exceptionHandler = { _,_ in failed = true }
        context.evaluateScript(source == .mangaDex ? mangaDex : aniList)
        guard !failed, let function = context.objectForKeyedSubscript(detail ? "detail" : "search"),
              let output = function.call(withArguments: [input]), !failed, output.isString,
              let json = output.toString(), json.utf8.count <= 300_000 else {
            throw Issue("来源数据解析失败")
        }
        do { return try JSONDecoder().decode(type, from: Data(json.utf8)) }
        catch { throw Issue("来源返回的内容无效或不可显示") }
    }
}
