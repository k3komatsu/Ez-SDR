module settingfile;

import std.json;
import std.exception : enforce;
import std.algorithm : startsWith, endsWith, sort, canFind, map, all, splitter, findSplit, count;
import std.array : array, split;
import std.range : repeat;
import std.format : format;
import std.string : strip;
import std.algorithm.comparison : levenshteinDistance;
import std.uni : toLower;
import std.conv : to;
import std.ascii : isDigit, isAlpha;
import std.stdio;
import std.math : isNaN;


// 設定の不備を表す．msgは標準エラーにそのまま出す（"[EzSDR]"で始まらなければ，appが先頭に付ける）．#31
class ConfigError : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}


JSONValue[string] parseSettingFile(JSONValue[string] json)
{
    static
    JSONValue recursiveParse(JSONValue json, JSONValue[string] consts, ref bool updated)
    {
        if(json.type == JSONType.string) {
            auto str = json.str;
            if(str.startsWith("!COMPUTE(") && str.endsWith(")")) {
                auto expr = str[9 .. $ - 1];
                
                bool allConstsEvaluated;
                double evalResult = evaluateExpression(expr, consts, allConstsEvaluated);
                if(!allConstsEvaluated) {
                    // 定数の中にまだ評価されていないものがある場合は今回は諦めてスキップする
                    return json;
                } else {
                    updated = true;
                    return JSONValue(evalResult);
                }
            } else if(str.startsWith("!") && str.length >= 2 && isAlpha(str[1])) {
                debug writeln("Expanding constant for string: ", str);
                auto key = str[1 .. $];
                if(key in consts) {
                    if(isNotYetEvaluated(consts[key])) {
                        debug writeln("Constant ", key, " is not yet evaluated.");
                        // 定数自体がまだ評価されていない場合は今回は諦めてスキップする
                        return json;
                    } else {
                        updated = true;
                        debug writeln("Expanded constant: ", key, " -> ", consts[key]);
                        return consts[key];
                    }
                } else {
                    throw new Exception("Undefined constant: " ~ key);
                }
            }

            return json;
        }
        else if(json.type == JSONType.object) {
            JSONValue[string] result;
            foreach(k, v; json.object) {
                result[k] = recursiveParse(v, consts, updated);
            }
            return JSONValue(result);
        }
        else if(json.type == JSONType.array) {
            JSONValue[] result;
            foreach(v; json.array) {
                result ~= recursiveParse(v, consts, updated);
            }
            return JSONValue(result);
        }
        else {
            return json;
        }
    }


    // 再帰的に展開を繰り返す．また，定数展開や計算式展開が行われなくなるまで繰り返す
    while(1) {
        // もちろん"CONSTANTS"自体も展開されるので，ループの度に更新された定数を取得し直す
        JSONValue[string] consts;
        if("CONSTANTS" in json) {
            enforce(json["CONSTANTS"].type == JSONType.object, "In the setting file, 'CONSTANTS' must be an object");
            consts = json["CONSTANTS"].object;
        }

        // 更新があったかどうかを記録して，もし更新がなければループを抜ける
        bool updated = false;
        json = recursiveParse(JSONValue(json), consts, updated).object;
        if(!updated) break;
    }

    return json;
}

unittest
{
    JSONValue[string] json;
    json["CONSTANTS"] = JSONValue([
        "A": JSONValue(10),
        "B": JSONValue(5),
        "C": JSONValue("!COMPUTE(A * B)"),
        "D": JSONValue(["a", "b", "c"]),
    ]);

    json["value1"] = JSONValue("!A");
    json["value2"] = JSONValue("!COMPUTE(A + B * 2)");
    json["nested"] = JSONValue([
        "value3": JSONValue("!COMPUTE((C - B) / 5)")
    ]);
    json["array"] = JSONValue([
        JSONValue("!B"),
        JSONValue("!COMPUTE(C / A)"),
        JSONValue("!D"),
    ]);

    auto parsed = parseSettingFile(json);

    writeln(parsed);

    assert(parsed["value1"].get!double == 10);
    assert(parsed["value2"].get!double == 20);
    assert(parsed["nested"]["value3"].get!double == 9);
    assert(parsed["CONSTANTS"]["C"].get!double == 50);
    assert(parsed["array"][0].get!double == 5);
    assert(parsed["array"][1].get!double == 5);
    assert(parsed["array"][2].type == JSONType.array);
    assert(parsed["array"][2][0].get!string == "a");
    assert(parsed["array"][2][1].get!string == "b");
    assert(parsed["array"][2][2].get!string == "c");
}

private
bool isNotYetEvaluated(JSONValue jv)
{
    if(jv.type == JSONType.string) {
        auto str = jv.str;
        return (str.startsWith("!") && str.length >= 2 && isAlpha(str[1])) ||
                (str.startsWith("!COMPUTE(") && str.endsWith(")"));
    }

    return false;
}


private
void skipWhitespace(ref string expr) {
    while(expr.length > 0 && expr[0] == ' ') {
        expr = expr[1 .. $];
    }
}


double evaluateExpression(string expr, JSONValue[string] consts, ref bool allConstsEvaluated) {
    allConstsEvaluated = true;
    return parseExpression(expr, consts, allConstsEvaluated);
}


private
double parseExpression(ref string expr, JSONValue[string] consts, ref bool allConstsEvaluated) {
    debug writeln("Parsing expression from: ", expr);
    double x = parseTerm(expr, consts, allConstsEvaluated);
    while(expr.length > 0) {
        if(expr[0] == '+') { expr = expr[1 .. $]; x += parseTerm(expr, consts, allConstsEvaluated); }
        else if(expr[0] == '-') { expr = expr[1 .. $]; x -= parseTerm(expr, consts, allConstsEvaluated); }
        else if(expr[0] == ' ') { skipWhitespace(expr); }
        else break;
    }
    return x;
}


private
double parseTerm(ref string expr, JSONValue[string] consts, ref bool allConstsEvaluated) {
    debug writeln("Parsing term from: ", expr);
    double x = parseFactor(expr, consts, allConstsEvaluated);
    while(expr.length > 0) {
        if(expr[0] == '*') { expr = expr[1 .. $]; x *= parseFactor(expr, consts, allConstsEvaluated); }
        else if(expr[0] == '/') { expr = expr[1 .. $]; x /= parseFactor(expr, consts, allConstsEvaluated); }
        else if(expr[0] == ' ') { skipWhitespace(expr); }
        else break;
    }
    return x;
}


private
double parseFactor(ref string expr, JSONValue[string] consts, ref bool allConstsEvaluated) {
    debug writeln("Parsing factor from: ", expr);
    skipWhitespace(expr);

    if(expr.length > 0 && expr[0] == '(') {
        expr = expr[1 .. $]; // '(' を飛ばす
        double x = parseExpression(expr, consts, allConstsEvaluated);
        skipWhitespace(expr);
        enforce(expr[0] == ')', "Mismatched parentheses in expression");
        expr = expr[1 .. $]; // ')' を飛ばす
        return x;
    }
    
    // 数値の読み取り
    int start = 0;
    if(expr.length > 0 && (isDigit(expr[0]) || expr[0] == '-')) {
        start++;
        while (start < expr.length && (isDigit(expr[start]) || expr[start] == '.')) {
            start++;
        }

        debug writeln("Parsed number: ", expr[0 .. start]);
        auto result = to!double(expr[0 .. start]);
        expr = expr[start .. $];  // 読み取った部分を削除
        return result;
    } else {
        // 定数の読み取り
        while(start < expr.length && (isAlpha(expr[start]) || isDigit(expr[start]) || expr[start] == '_')) {
            start++;
        }
        auto key = expr[0 .. start];
        debug writeln("Parsed constant key: ", key);
        if(key in consts) {
            expr = expr[start .. $];  // 読み取った部分を削除
            if(isNotYetEvaluated(consts[key])) {
                allConstsEvaluated = false;
                return double.nan;
            }

            return consts[key].get!double;
        } else {
            throw new Exception("Undefined constant: " ~ key);
        }
    }
}

unittest
{
    bool allConstsEvaluated;
    assert(evaluateExpression("3 + 5 * (2 - 8)", null, allConstsEvaluated) == -27);
    assert(allConstsEvaluated == true);
    
    JSONValue[string] consts;
    consts["A"] = JSONValue(10);
    consts["B"] = JSONValue(2);
    assert(evaluateExpression("A * B + 5", consts, allConstsEvaluated) == 25);
    assert(allConstsEvaluated == true);

    assert(evaluateExpression("(A / B) * (B + 3) - 3", consts, allConstsEvaluated) == 22);
    assert(allConstsEvaluated == true);

    consts["C"] = JSONValue("!COMPUTE(A - 5)");
    assert(evaluateExpression("(A / B) * (B + 3) - C", consts, allConstsEvaluated).isNaN);
    assert(allConstsEvaluated == false);
}



// 設定のversionを調べ，v1またはv2ならv3に変換する．変換したらtrueを返す．
// warningsには，変換はしたがv2と動きが違う点を1行ずつ入れる．
bool convertSettingJSONToV3(ref JSONValue[string] settings, out string[] warnings)
{
    if("version" !in settings) {
        settings = convertSettingJSONFromV1ToV2(settings);
    } else {
        auto v = settings["version"];
        const isInt = v.type == JSONType.integer || v.type == JSONType.uinteger;
        const num = v.type == JSONType.integer ? v.integer : (v.type == JSONType.uinteger ? cast(long)v.uinteger : -1);
        if(isInt && num == 3)
            return false;
        if(!(isInt && num == 2))
            throw new ConfigError(format("[EzSDR] Unsupported config version %s (supported: 2 and 3).", v.toString()));
    }

    settings = convertSettingJSONFromV2ToV3(settings, warnings);
    return true;
}


JSONValue[string] convertSettingJSONFromV1ToV2(JSONValue[string] oldSettings)
{
    JSONValue[string] dst;
    foreach(dir; ["tx", "rx"]) {
        if(dir ~ "-args" !in oldSettings)
            continue;

        JSONValue[string] o;
        foreach(k; ["args", "rate", "freq", "gain", "ant", "subdev", "bw", "channels"])
            if(dir ~ "-" ~ k in oldSettings) o[k] = oldSettings[dir ~ "-" ~ k];
        foreach(k; ["clockref", "timeref", "timesync", "settling"])
            if(k in oldSettings) o[k] = oldSettings[k];
        if(dir ~ "_int_n" in oldSettings) o["int_n"] = oldSettings[dir ~ "_int_n"];
        if(dir == "rx" && "recv_align" in oldSettings) o["alignsize"] = oldSettings["recv_align"];

        dst[dir] = JSONValue([JSONValue(o)]);
    }

    if("port" in oldSettings)   dst["port"] = oldSettings["port"];
    if("otw" in oldSettings)    dst["otwfmt"] = oldSettings["otw"];
    if("cpufmt" in oldSettings) dst["cpufmt"] = oldSettings["cpufmt"];
    dst["version"] = 2;

    return dst;
}


private
bool isAddrKey(string k)
{
    return k.startsWith("addr") && k[4 .. $].all!isDigit;
}

// argsに書かれたaddr<数字>の値（ソート済み）
private
string[] addrValues(string args)
{
    string[] r;
    foreach(tok; args.splitter(',')) {
        auto kv = tok.findSplit("=");
        if(isAddrKey(kv[0].strip)) r ~= kv[2].strip;
    }
    sort(r);
    return r;
}

// マザーボードの数．UHDのseparate_device_addrと同じ決まりで，数字で終わるキーの添字の最大値+1（無ければ1）．
// 古い書き方 addr=<空白区切りの複数のアドレス> は，空白で分けた数．
private
size_t countMotherboards(string args)
{
    size_t n = 1;
    foreach(tok; args.splitter(',')) {
        auto kv = tok.findSplit("=");
        auto k = kv[0].strip;
        auto v = kv[2].strip;
        if(k == "addr" && v.length > 0) {
            auto cnt = v.splitter(' ').array.length;
            if(cnt > 1) return cnt;
        }

        size_t d = 0;
        while(d < k.length && isDigit(k[k.length - 1 - d])) d++;
        auto prefix = k[0 .. $ - d];
        if(d == 0 || prefix.length < 2 || isDigit(prefix[0]))
            continue;
        // 正規表現 ^(\D+\d*\D+)(\d*)$ の前半：数字の連なりは高々1つ
        size_t runs = 0;
        foreach(i, c; prefix)
            if(isDigit(c) && (i == 0 || !isDigit(prefix[i - 1]))) runs++;
        if(runs > 1)
            continue;

        size_t idx;
        try idx = k[$ - d .. $].to!size_t;
        catch(Exception) continue;
        if(idx + 1 > n) n = idx + 1;
    }
    return n;
}


// v2の設定をv3に変換する．対応の決まりは，docs/v3.mdの「v2の設定からの移行」を参照．
JSONValue[string] convertSettingJSONFromV2ToV3(JSONValue[string] src, out string[] warnings)
{
    bool anyTimesync = false;

    void need(bool cond, string loc, string msg) {
        if(!cond)
            throw new ConfigError("[EzSDR] Cannot convert the v2 config: " ~ (loc.length ? loc ~ ": " : "") ~ msg);
    }
    void warn(string loc, string msg) {
        warnings ~= "[EzSDR][v2->v3] WARNING: " ~ (loc.length ? loc ~ ": " : "") ~ msg;
    }
    bool has(JSONValue[string] o, string k) {
        return (k in o) !is null;
    }
    void checkKeys(JSONValue[string] o, string loc, string[] known) {
        foreach(k; sort(o.keys))
            if(!known.canFind(k))
                warn(loc, format("unknown key '%s' is ignored.", k));
    }
    string getStr(JSONValue[string] o, string key, string loc) {
        need(o[key].type == JSONType.string, loc ~ "." ~ key, "must be a string.");
        return o[key].str;
    }
    JSONValue[] getList(string key) {
        if(!has(src, key)) return null;
        enum msg = "must be an array of objects.";
        need(src[key].type == JSONType.array, "", format("'%s' %s", key, msg));
        foreach(e; src[key].array)
            need(e.type == JSONType.object, "", format("'%s' %s", key, msg));
        return src[key].array;
    }
    JSONValue strArray(string s, size_t n) {
        return JSONValue(repeat(JSONValue(s), n).array);
    }
    long[] parseChannels(JSONValue v, string loc) {
        enum msg = "must be a non-empty list of channel numbers.";
        long[] r;
        if(v.type == JSONType.string) {
            foreach(t; v.str.splitter(',')) {
                try r ~= t.strip.to!uint;
                catch(Exception) need(false, loc, msg);
            }
        } else {
            need(v.type == JSONType.array, loc, msg);
            foreach(x; v.array) {
                need(x.type == JSONType.integer || x.type == JSONType.uinteger, loc, msg);
                long c = x.type == JSONType.integer ? x.integer : cast(long)x.uinteger;
                need(c >= 0, loc, msg);
                r ~= c;
            }
        }
        need(r.length > 0, loc, msg);
        return r;
    }

    // args，clockref，timeref，timesync，settlingを読んでデバイスの骨組みを作る
    JSONValue[string] makeDevice(JSONValue[string] e, string loc, string mode) {
        need(has(e, "args"), loc, "'args' is required.");
        auto args = getStr(e, "args", loc);
        JSONValue[string] dev;
        dev["type"] = JSONValue("MultiUSRP");
        dev["mode"] = JSONValue(mode);
        dev["args"] = JSONValue(args);
        foreach(k; ["clockref", "timeref"])
            if(has(e, k)) dev[k] = strArray(getStr(e, k, loc), countMotherboards(args));

        if(has(e, "timesync")) {
            need(e["timesync"].type == JSONType.true_ || e["timesync"].type == JSONType.false_, loc ~ ".timesync", "must be a boolean.");
            if(e["timesync"].type == JSONType.true_) anyTimesync = true;
        }
        if(!has(e, "timesync") || e["timesync"].type != JSONType.true_)
            warn(loc, "timesync is false, but SimpleClient.sync() always uses PPS in v3.");
        if(has(e, "settling"))
            warn("", loc ~ ".settling is ignored in v3.");
        return dev;
    }

    // channels，subdev，rate，freq，gain，bw，ant，int_nを，チャネルごとの項目に直す
    void convertDir(ref JSONValue[string] dev, JSONValue[string] d, string loc, string dir, string devfmt) {
        need(has(d, "channels"), loc, "'channels' is required.");
        need(has(d, "rate"), loc, "'rate' is required.");
        need(has(d, "freq"), loc, "'freq' is required.");
        auto chans = parseChannels(d["channels"], loc ~ ".channels");

        static bool isNum(JSONValue v) {
            return v.type == JSONType.integer || v.type == JSONType.uinteger || v.type == JSONType.float_;
        }
        static double numOf(JSONValue v) {
            return v.type == JSONType.integer ? v.integer : (v.type == JSONType.uinteger ? v.uinteger : v.floating);
        }
        need(isNum(d["rate"]), loc ~ ".rate", "must be a number.");
        foreach(k; ["freq", "gain", "bw", "int_n"]) {
            if(!has(d, k)) continue;
            auto isOk = (JSONValue v) => k == "int_n" ? (v.type == JSONType.true_ || v.type == JSONType.false_) : isNum(v);
            auto what = k == "int_n" ? "a boolean" : "a number";
            if(d[k].type == JSONType.array) {
                need(d[k].array.length == chans.length, loc ~ "." ~ k,
                     format("has %d values but 'channels' has %d.", d[k].array.length, chans.length));
                foreach(j, v; d[k].array)
                    need(isOk(v), format("%s.%s[%d]", loc, k, j), "must be " ~ what ~ ".");
            } else {
                need(isOk(d[k]), loc ~ "." ~ k, format("must be %s%s.", what, k == "int_n" ? " or an array of booleans" : " or an array of numbers"));
            }
        }
        JSONValue pick(string k, size_t i) {
            return d[k].type == JSONType.array ? d[k].array[i] : d[k];
        }

        JSONValue[] entries;
        foreach(i, c; chans) {
            JSONValue[string] ent;
            ent["for-channels"] = JSONValue([JSONValue(c)]);
            ent["rate"] = d["rate"];
            ent["freq"] = pick("freq", i);
            foreach(k; ["gain", "bw"])
                if(has(d, k)) ent[k] = pick(k, i);
            // v3は正のbwだけ設定する（v2は0でも設定していた）
            // スカラーは全チャネル共通なので，注意は1回だけ
            if(has(d, "bw") && numOf(pick("bw", i)) <= 0 && (d["bw"].type == JSONType.array || i == 0))
                warn(d["bw"].type == JSONType.array ? format("%s.bw[%d]", loc, i) : loc ~ ".bw",
                     format("%s is not applied in v3 (only positive values are set).", pick("bw", i).toString()));
            if(has(d, "ant")) {
                getStr(d, "ant", loc);
                ent["ant"] = d["ant"];
            }
            // v3はキーがあるだけでinteger-Nにするので，trueのチャネルだけ書く
            if(has(d, "int_n") && pick("int_n", i).type == JSONType.true_)
                ent["int_n"] = JSONValue(true);
            entries ~= JSONValue(ent);
        }

        if(!has(d, "gain"))
            warn(loc, "'gain' is not specified. v3 sets 0 dB.");
        if(has(d, "subdev"))
            dev[dir ~ "-subdev"] = strArray(getStr(d, "subdev", loc), countMotherboards(dev["args"].str));

        JSONValue[string] st;
        st["channels"] = JSONValue(chans.map!(c => JSONValue(c)).array);
        if(devfmt !is null) st["devfmt"] = JSONValue(devfmt);
        dev[dir ~ "-channels"] = JSONValue(entries);
        dev[dir ~ "-streamers"] = JSONValue([JSONValue(st)]);
    }

    void checkAlign(JSONValue[string] e, string loc) {
        if(!has(e, "alignsize")) return;
        auto v = e["alignsize"];
        need((v.type == JSONType.integer && v.integer > 0) || (v.type == JSONType.uinteger && v.uinteger > 0),
             loc ~ ".alignsize", "must be a positive integer.");
    }

    JSONValue[string] mkCtrl(string type, string streamer) {
        JSONValue[string] c;
        c["type"] = JSONValue(type);
        c["streamers"] = JSONValue([JSONValue(streamer)]);
        return c;
    }

    if(has(src, "cpufmt")) {
        auto s = getStr(src, "cpufmt", "");
        need(s == "fc32", "cpufmt", format("only \"fc32\" is supported, got \"%s\".", s));
    }
    string devfmt = null;
    if(has(src, "otwfmt")) {
        auto s = getStr(src, "otwfmt", "");
        if(s == "sc8") devfmt = "ComplexInt8";
        else need(s == "sc16", "otwfmt", format("only \"sc16\" and \"sc8\" can be converted, got \"%s\".", s));
    }

    auto xcvrs = getList("xcvr");
    auto txs = getList("tx");
    auto rxs = getList("rx");
    need(xcvrs.length + txs.length + rxs.length > 0, "", "none of 'xcvr', 'tx', 'rx' is present.");
    checkKeys(src, "", ["version", "xcvr", "tx", "rx", "port", "cpufmt", "otwfmt", "CONSTANTS"]);

    enum txKeys = ["args", "timeref", "clockref", "channels", "subdev", "rate", "freq", "gain", "bw", "ant", "int_n", "timesync", "settling"];
    enum dirKeys = ["channels", "subdev", "rate", "freq", "gain", "bw", "ant", "int_n"];

    JSONValue[string] devices, ctrls;
    const nX = xcvrs.length, nT = txs.length;

    foreach(i, ex; xcvrs) {
        auto loc = format("xcvr[%d]", i);
        auto e = ex.object;
        checkKeys(e, loc, ["args", "timeref", "clockref", "timesync", "settling", "alignsize", "tx", "rx"]);
        checkAlign(e, loc);
        auto dev = makeDevice(e, loc, "TRX");
        foreach(dir; ["tx", "rx"]) {
            need(has(e, dir), loc, format("'%s' is required.", dir));
            need(e[dir].type == JSONType.object, loc ~ "." ~ dir, "must be an object.");
            checkKeys(e[dir].object, loc ~ "." ~ dir, dirKeys);
            convertDir(dev, e[dir].object, loc ~ "." ~ dir, dir, devfmt);
        }
        auto name = format("USRP%d", i);
        devices[name] = JSONValue(dev);
        ctrls[format("TX%d", i)] = JSONValue(mkCtrl("CyclicTX", name ~ ":TX:0"));
        auto rc = mkCtrl("CyclicRX", name ~ ":RX:0");
        if(has(e, "alignsize")) rc["alignSize"] = e["alignsize"];
        ctrls[format("RX%d", i)] = JSONValue(rc);
    }

    foreach(j, ex; txs) {
        auto loc = format("tx[%d]", j);
        auto e = ex.object;
        checkKeys(e, loc, txKeys);
        auto dev = makeDevice(e, loc, "TX");
        convertDir(dev, e, loc, "tx", devfmt);
        auto name = format("USRP%d", nX + j);
        devices[name] = JSONValue(dev);
        ctrls[format("TX%d", nX + j)] = JSONValue(mkCtrl("CyclicTX", name ~ ":TX:0"));
    }

    foreach(k, ex; rxs) {
        auto loc = format("rx[%d]", k);
        auto e = ex.object;
        checkKeys(e, loc, txKeys ~ "alignsize");
        checkAlign(e, loc);
        auto dev = makeDevice(e, loc, "RX");
        convertDir(dev, e, loc, "rx", devfmt);
        auto name = format("USRP%d", nX + nT + k);
        devices[name] = JSONValue(dev);
        auto rc = mkCtrl("CyclicRX", name ~ ":RX:0");
        if(has(e, "alignsize")) rc["alignSize"] = e["alignsize"];
        ctrls[format("RX%d", nX + k)] = JSONValue(rc);
    }

    // txとrxが同じアドレスを指すとき，TRXにまとめることを勧める
    foreach(j, tj; txs) foreach(k, rk; rxs) {
        auto a = addrValues(tj.object["args"].str);
        if(a.length > 0 && a == addrValues(rk.object["args"].str))
            warn("", format("USRP%d and USRP%d have the same address. Consider merging them into one \"TRX\" device (see config_examples/x310_UBX_TXRX_v3.json).", nX + j, nX + nT + k));
    }
    if(anyTimesync)
        warn("", "timesync: v3 does not synchronize at startup. Call SimpleClient.sync() from the client.");

    JSONValue[string] dst;
    dst["version"] = JSONValue(3);
    dst["devices"] = JSONValue(devices);
    dst["controllers"] = JSONValue(ctrls);
    if(has(src, "port")) dst["port"] = src["port"];
    return dst;
}


JSONValue[] getListOrAAFromJSON(JSONValue json, string nameKey = "name")
{
    JSONValue[] dst;

    if(json.type == JSONType.array) {
        foreach(e; json.array) {
            enforce(e.type == JSONType.object, "Each element must be an object.");
            enforce(nameKey in e.object, format("Each element must have the key '%s'.", nameKey));

            dst ~= e;
        }

        return dst;
    } else {
        // 連想配列形式なら，キーでソートして配列に変換する
        auto keys = json.object.keys;
        keys.sort();

        foreach(string key; keys) {
            auto e = json.object[key];
            enforce(e.type == JSONType.object, "Each element must be an object.");
            enforce(!(nameKey in e.object), format("Each element must not have the key '%s' when using associative array format.", nameKey));

            e[nameKey] = key;
            dst ~= e;
        }
    }

    return dst;
}


// ---- 事前検査（#31 段階1）：装置を開く前に，設定全体の骨組みと参照先を検査する ----

enum string[] deviceTypes = ["MultiUSRP", "UHD_RFNoC", "USRP_TX_LoopDRAM", "HackRF"];
enum string[] controllerTypes = ["CyclicTX", "CyclicRX"];
enum string[] controllerElemTypes = ["ComplexFloat32", "ComplexFloat64", "ComplexInt16", "ComplexInt8"];


private
string jsonGot(JSONValue v)
{
    final switch(v.type) {
    case JSONType.null_:     return "null";
    case JSONType.string:    return format(`string "%s"`, v.str);
    case JSONType.integer:   return format("integer %s", v.integer);
    case JSONType.uinteger:  return format("integer %s", v.uinteger);
    case JSONType.float_:    return format("number %s", v.floating);
    case JSONType.array:     return "array";
    case JSONType.object:    return "object";
    case JSONType.true_:
    case JSONType.false_:    return "boolean";
    }
}

private
string quoted(string[] xs)
{
    string[] q;
    foreach(x; xs) q ~= "'" ~ x ~ "'";
    string r;
    foreach(i, x; q) r ~= (i ? ", " : "") ~ x;
    return r;
}

// 近い名前があれば " Did you mean 'X'?"．大文字小文字だけの違いは必ず候補にする
private
string didYouMean(string s, string[] cands)
{
    string best;
    size_t bd = size_t.max;
    foreach(c; cands) {
        const d = c.toLower == s.toLower ? 0 : levenshteinDistance(s, c);
        if(d < bd) { bd = d; best = c; }
    }
    return (best.length && bd <= 2 && bd < s.length) ? format(" Did you mean '%s'?", best) : "";
}

private
int parseIndex(string s)
{
    try return s.to!int;
    catch(Exception) return -1;
}


// 設定（v3）の不備を「場所: 理由」の1行ずつで返す．設定は書き換えない．不備が無ければ空
string[] validateSettingsV3(JSONValue[string] settings)
{
    string[] errs;
    void err(string loc, string msg) { errs ~= loc ~ ": " ~ msg; }

    static struct Elem { string loc; string name; JSONValue[string] obj; }

    // "devices"，"controllers"を読む．連想配列の形と配列の形の両方を受ける
    // 読めなかった要素の名前はbrokenに入れ，unreadableは「どの名前かも分からない要素がある」ときに立てる（参照の検査の連鎖を止めるため）
    Elem[] list(string key, string hint, ref bool[string] broken, ref bool unreadable) {
        Elem[] r;
        auto p = key in settings;
        if(p is null) {
            unreadable = true;
            err(key, "required key is missing. " ~ hint);
        } else if(p.type == JSONType.object) {
            auto keys = p.object.keys;
            keys.sort();
            foreach(k; keys) {
                auto e = p.object[k];
                const loc = key ~ "." ~ k;
                if(e.type != JSONType.object) { err(loc, "must be an object, got " ~ jsonGot(e) ~ "."); broken[k] = true; continue; }
                if("name" in e.object) err(loc ~ ".name", format("remove this key; in object form the key '%s' is the name.", k));
                r ~= Elem(loc, k, e.object);
            }
        } else if(p.type == JSONType.array) {
            foreach(i, e; p.array) {
                const loc = format("%s[%s]", key, i);
                if(e.type != JSONType.object) { err(loc, "must be an object, got " ~ jsonGot(e) ~ "."); unreadable = true; continue; }
                auto n = "name" in e.object;
                if(n is null) { err(loc ~ ".name", `required key is missing (array form needs "name" in every element).`); unreadable = true; continue; }
                if(n.type != JSONType.string) { err(loc ~ ".name", "must be a string, got " ~ jsonGot(*n) ~ "."); unreadable = true; continue; }
                r ~= Elem(loc, n.str, e.object);
            }
        } else {
            unreadable = true;
            err(key, format(`must be an object (name -> settings) or an array of objects with "name", got %s.`, jsonGot(*p)));
        }
        return r;
    }

    // "type"が文字列で，候補のどれかであること．正しければtrue
    bool typeOk(Elem e, string kind, string[] cands, string shown, out string type) {
        auto t = "type" in e.obj;
        if(t is null) { err(e.loc ~ ".type", format("required key is missing. Available %s types: %s.", kind, shown)); return false; }
        if(t.type != JSONType.string) { err(e.loc ~ ".type", "must be a string, got " ~ jsonGot(*t) ~ "."); return false; }
        type = t.str;
        return true;
    }

    // port
    if(auto pp = "port" in settings) {
        const ok = (pp.type == JSONType.integer && pp.integer >= 1 && pp.integer <= 65535)
                || (pp.type == JSONType.uinteger && pp.uinteger <= 65535);
        if(!ok) err("port", format("must be an integer from 1 to 65535, got %s.", jsonGot(*pp)));
    } else {
        err("port", `required key is missing. Add "port": 8888, or pass --port.`);
    }

    // devices
    bool[string] brokenDevs;
    bool devsUnreadable = false;
    auto devices = list("devices", `Add "devices": { "<name>": { "type": ... } }.`, brokenDevs, devsUnreadable);
    Elem[string] devByName;
    string[string] devType;     // 型が正しいデバイスだけ
    foreach(d; devices) {
        devByName[d.name] = d;
        string t;
        if(!typeOk(d, "device", deviceTypes, quoted(deviceTypes), t)) continue;
        if(!deviceTypes.canFind(t))
            err(d.loc ~ ".type", format("unknown device type '%s'.%s Available: %s.", t, didYouMean(t, deviceTypes), quoted(deviceTypes)));
        else
            devType[d.name] = t;
    }
    auto devNames = devByName.keys;
    devNames.sort();

    // 参照先の検査．strはストリーマーの指定の全体
    void checkStreamer(string sloc, string str) {
        auto parts = str.split(":");
        const dev = parts.length ? parts[0] : "";
        if(dev.length == 0) {
            err(sloc, format("'%s' has no device name. Write '<device>:TX:<index>'.", str));
            return;
        }
        if(dev in brokenDevs) return;       // デバイスの定義の誤りは，そちらで出している
        if(dev !in devByName) {
            if(devsUnreadable) return;      // 名前の読めない要素が，この名前かもしれない
            err(sloc, format("device '%s' is not defined. %s%s", dev,
                devNames.length ? "Defined devices: " ~ quoted(devNames) ~ "." : "No devices are defined.",
                didYouMean(dev, devNames)));
            return;
        }
        auto ty = dev in devType;
        if(ty is null) return;      // デバイスの型の誤りは，そちらで出している
        auto rest = parts[1 .. $];

        string key;
        int idx = -1;
        switch(*ty) {
        case "MultiUSRP":
        case "UHD_RFNoC":
            if(rest.length == 2 && (rest[0] == "TX" || rest[0] == "RX") && (idx = parseIndex(rest[1])) >= 0) {
                key = rest[0] == "TX" ? "tx-streamers" : "rx-streamers";
            } else {
                err(sloc, format("'%s' must be '<device>:TX:<index>' or '<device>:RX:<index>' for a %s device, e.g. '%s:TX:0'.", str, *ty, dev));
                return;
            }
            break;
        case "USRP_TX_LoopDRAM":
            if(rest.length >= 1 && (idx = parseIndex(rest[0])) >= 0) {
                key = "tx-streamers";
            } else {
                err(sloc, format("'%s' must be '<device>:<index>' for a USRP_TX_LoopDRAM device; use '%s:0'.", str, dev));
                return;
            }
            break;
        default:
            return;     // HackRF：名前のあとは読まれない
        }

        const aloc = devByName[dev].loc ~ "." ~ key;
        auto arr = key in devByName[dev].obj;
        if(arr is null)
            err(sloc, format("'%s' refers to %s[%s], but %s is missing.", str, key, idx, aloc));
        else if(arr.type != JSONType.array)
            err(sloc, format("'%s' refers to %s[%s], but %s must be an array, got %s.", str, key, idx, aloc, jsonGot(*arr)));
        else if(idx >= arr.array.length)
            err(sloc, format("'%s' refers to %s[%s], but %s has %s entries%s.", str, key, idx, aloc, arr.array.length,
                arr.array.length ? format(" (valid index: 0 to %s)", arr.array.length - 1) : ""));
    }

    // controllers
    bool[string] brokenCtrls;
    bool ctrlsUnreadable;
    foreach(c; list("controllers", `Add "controllers": { "<name>": { "type": "CyclicTX", "streamers": ["<device>:TX:0"] } }.`, brokenCtrls, ctrlsUnreadable)) {
        string t;
        if(typeOk(c, "controller", controllerTypes, quoted(controllerTypes) ~ ", each optionally followed by ':ComplexFloat32', ':ComplexFloat64', ':ComplexInt16' or ':ComplexInt8'", t)) {
            auto tp = t.findSplit(":");
            if(!controllerTypes.canFind(tp[0]))
                err(c.loc ~ ".type", format("unknown controller type '%s'.%s Available: %s, each optionally followed by ':ComplexFloat32', ':ComplexFloat64', ':ComplexInt16' or ':ComplexInt8'.",
                    t, didYouMean(tp[0], controllerTypes), quoted(controllerTypes)));
            else if(tp[1].length && !controllerElemTypes.canFind(tp[2]))
                err(c.loc ~ ".type", format("unknown element type '%s' in '%s'.%s Available: %s.", tp[2], t, didYouMean(tp[2], controllerElemTypes), quoted(controllerElemTypes)));
        }

        auto s = "streamers" in c.obj;
        if(s is null) {
            err(c.loc ~ ".streamers", `required key is missing. Add "streamers": ["<device>:TX:0"].`);
        } else if(s.type != JSONType.array) {
            err(c.loc ~ ".streamers", "must be an array of strings, got " ~ jsonGot(*s) ~ ".");
        } else {
            foreach(i, e; s.array) {
                const sloc = format("%s.streamers[%s]", c.loc, i);
                if(e.type != JSONType.string) err(sloc, "must be a string, got " ~ jsonGot(e) ~ ".");
                else checkStreamer(sloc, e.str);
            }
        }
    }

    return errs;
}


// 不備があればConfigErrorを投げる．sourceは設定の出どころ（ファイル名かstdin）
void throwIfInvalid(string[] errs, string source, bool converted)
{
    if(errs.length == 0) return;
    string head = format("[EzSDR] Invalid config (%s)%s: %s %s", source,
        converted ? " (converted from v2; locations refer to the converted config printed above)" : "",
        errs.length, errs.length == 1 ? "error" : "errors");
    foreach(e; errs) head ~= "\n[EzSDR]   " ~ e;
    throw new ConfigError(head);
}


// 設定のテキストをJSONの objectとして読む．文法の誤りやトップが objectでないときはConfigError
JSONValue[string] parseConfigText(const(char)[] text, string source)
{
    JSONValue v;
    try v = parseJSON(text);
    catch(JSONException ex) throw new ConfigError(format("[EzSDR] Invalid config (%s): not valid JSON: %s", source, ex.msg.idup));
    if(v.type != JSONType.object)
        throwIfInvalid(["(top level): must be an object, got " ~ jsonGot(v) ~ "."], source, false);
    return v.object;
}


// 起動の引数 --port．1〜65535
ushort parsePortOption(string s)
{
    long p = -1;
    try p = s.to!long;
    catch(Exception) {}
    if(p < 1 || p > 65535)
        throw new ConfigError(format("[EzSDR] --port: must be an integer from 1 to 65535, got '%s'.", s));
    return cast(ushort) p;
}


version(unittest)
{
    private JSONValue[string] J(string s) { return parseJSON(s).object; }

    private bool anyWarn(string[] w, string part) { return w.canFind!(x => x.canFind(part)); }

    private string errorOf(string json) {
        string[] w;
        // dip1008のもとでは，catchの外に出した例外は解放されるので，catchの中でmsgを複製する
        try convertSettingJSONToV3(J(json), w);
        catch(Exception ex) return ex.msg.idup;
        assert(false, "no exception: " ~ json);
    }

    private bool convertForTest(string json, out JSONValue[string] dst, out string[] w) {
        dst = J(json);
        return convertSettingJSONToV3(dst, w);
    }
}

// x310_UBX_TXRX.json相当．出力を全文で比べる
unittest
{
    JSONValue[string] dst;
    string[] w;
    assert(convertForTest(`{
        "version": 2,
        "tx": [{ "args": "addr0=192.168.41.31,send_frame_size=9000", "timesync": true,
                 "__comment__timeref": "external", "__comment__clockref": "external",
                 "rate": 20e6, "freq": 2.4e9, "gain": 30, "channels": "0", "subdev": "A:0", "ant": "TX/RX" }],
        "rx": [{ "args": "addr0=192.168.41.31,recv_frame_size=9000", "timesync": true,
                 "__comment__timeref": "external", "__comment__clockref": "external",
                 "rate": 20e6, "freq": 2.4e9, "gain": 30, "channels": "0", "subdev": "A:0", "ant": "RX2" }],
        "port": 8888 }`, dst, w));

    auto expected = parseJSON(`{
        "version": 3,
        "devices": {
            "USRP0": { "type": "MultiUSRP", "mode": "TX", "args": "addr0=192.168.41.31,send_frame_size=9000",
                "tx-subdev": ["A:0"],
                "tx-channels": [ { "for-channels": [0], "rate": 20e6, "freq": 2.4e9, "gain": 30, "ant": "TX/RX" } ],
                "tx-streamers": [ { "channels": [0] } ] },
            "USRP1": { "type": "MultiUSRP", "mode": "RX", "args": "addr0=192.168.41.31,recv_frame_size=9000",
                "rx-subdev": ["A:0"],
                "rx-channels": [ { "for-channels": [0], "rate": 20e6, "freq": 2.4e9, "gain": 30, "ant": "RX2" } ],
                "rx-streamers": [ { "channels": [0] } ] }
        },
        "controllers": {
            "TX0": { "type": "CyclicTX", "streamers": ["USRP0:TX:0"] },
            "RX0": { "type": "CyclicRX", "streamers": ["USRP1:RX:0"] }
        },
        "port": 8888 }`);
    assert(JSONValue(dst) == expected, JSONValue(dst).toPrettyString);

    // 知らないキー4つ，同じアドレス，timesync
    assert(w.length == 6, w.to!string);
    assert(w.canFind!(x => x.canFind("tx[0]: unknown key '__comment__timeref' is ignored.")));
    assert(anyWarn(w, "USRP0 and USRP1 have the same address"));
    assert(anyWarn(w, "Call SimpleClient.sync()"));
}

// n210_XCVR2.json相当
unittest
{
    JSONValue[string] dst;
    string[] w;
    convertForTest(`{ "version": 2, "xcvr": [
        { "args": "addr0=192.168.10.211", "timesync": true, "timeref": "external", "clockref": "external",
          "tx": { "rate": 10e6, "freq": 2.40e9, "gain": 30, "channels": "0", "ant": "J1" },
          "rx": { "rate": 10e6, "freq": 2.40e9, "gain": 30, "channels": "0", "ant": "J1" } },
        { "args": "addr0=192.168.10.212", "timesync": true, "timeref": "external", "clockref": "external",
          "tx": { "rate": 10e6, "freq": 2.50e9, "gain": 30, "channels": "0", "ant": "J1" },
          "rx": { "rate": 10e6, "freq": 2.50e9, "gain": 30, "channels": "0", "ant": "J1" } } ],
        "port": 8888 }`, dst, w);
    auto d = dst["devices"].object;
    auto c = dst["controllers"].object;
    assert(d.length == 2 && c.length == 4);
    assert(d["USRP1"]["mode"].str == "TRX");
    assert(d["USRP1"]["clockref"] == parseJSON(`["external"]`));
    assert(d["USRP1"]["timeref"] == parseJSON(`["external"]`));
    assert(d["USRP1"]["tx-channels"][0]["freq"].floating == 2.5e9);
    assert(d["USRP1"]["rx-channels"][0]["ant"].str == "J1");
    assert(c["TX1"]["streamers"][0].str == "USRP1:TX:0");
    assert(c["RX0"]["streamers"][0].str == "USRP0:RX:0");
    assert(c["RX0"]["type"].str == "CyclicRX" && c["TX0"]["type"].str == "CyclicTX");
    assert(w.length == 1 && anyWarn(w, "Call SimpleClient.sync()"), w.to!string);
}

// xcvr 1つ + tx 1つ + rx 1つの番号
unittest
{
    JSONValue[string] dst;
    string[] w;
    enum ch = `"rate": 1e6, "freq": 1e9, "gain": 0, "channels": [0]`;
    convertForTest(`{ "version": 2,
        "xcvr": [{ "args": "addr0=1.1.1.1", "tx": { ` ~ ch ~ ` }, "rx": { ` ~ ch ~ ` } }],
        "tx": [{ "args": "addr0=1.1.1.2", ` ~ ch ~ ` }],
        "rx": [{ "args": "addr0=1.1.1.3", ` ~ ch ~ ` }] }`, dst, w);
    auto d = dst["devices"].object;
    auto c = dst["controllers"].object;
    assert(d.length == 3 && c.length == 4);
    assert(d["USRP0"]["mode"].str == "TRX" && d["USRP1"]["mode"].str == "TX" && d["USRP2"]["mode"].str == "RX");
    assert(c["TX0"]["streamers"][0].str == "USRP0:TX:0");
    assert(c["TX1"]["streamers"][0].str == "USRP1:TX:0");
    assert(c["RX0"]["streamers"][0].str == "USRP0:RX:0");
    assert(c["RX1"]["streamers"][0].str == "USRP2:RX:0");
    assert("port" !in dst);
}

// channels "0,1"，freq と int_n の配列
unittest
{
    JSONValue[string] dst;
    string[] w;
    convertForTest(`{ "version": 2, "tx": [{ "args": "addr0=1.1.1.1", "rate": 1e6, "channels": "0,1",
        "freq": [2.4e9, 2.5e9], "int_n": [true, false], "gain": [10, 20], "bw": 5e6 }] }`, dst, w);
    auto d = dst["devices"]["USRP0"];
    auto e = d["tx-channels"].array;
    assert(e.length == 2);
    assert(e[0]["for-channels"] == parseJSON(`[0]`) && e[1]["for-channels"] == parseJSON(`[1]`));
    assert(e[0]["freq"].floating == 2.4e9 && e[1]["freq"].floating == 2.5e9);
    assert(e[0]["gain"].integer == 10 && e[1]["gain"].integer == 20);
    assert(e[0]["bw"].floating == 5e6 && e[1]["bw"].floating == 5e6);
    assert("int_n" in e[0].object && e[0]["int_n"].type == JSONType.true_);
    assert("int_n" !in e[1].object);
    assert(d["tx-streamers"][0]["channels"] == parseJSON(`[0, 1]`));
}

// addr0, addr1 で clockref などが2要素になる
unittest
{
    JSONValue[string] dst;
    string[] w;
    convertForTest(`{ "version": 2, "rx": [{ "args": "addr0=1.1.1.1,addr1=1.1.1.2", "clockref": "mimo", "timeref": "mimo",
        "subdev": "A:0", "rate": 1e6, "freq": 1e9, "gain": 0, "channels": [0, 1] }] }`, dst, w);
    auto d = dst["devices"]["USRP0"];
    assert(d["clockref"] == parseJSON(`["mimo", "mimo"]`));
    assert(d["timeref"] == parseJSON(`["mimo", "mimo"]`));
    assert(d["rx-subdev"] == parseJSON(`["A:0", "A:0"]`));
    // addr0が2回書かれていても1台として数える
    assert(countMotherboards("addr0=1.1.1.1,addr0=1.1.1.2") == 1);
    assert(countMotherboards("type=x300") == 1);
}

// alignsize と otwfmt
unittest
{
    JSONValue[string] dst;
    string[] w;
    enum ch = `"rate": 1e6, "freq": 1e9, "gain": 0, "channels": [0]`;
    convertForTest(`{ "version": 2, "otwfmt": "sc8", "cpufmt": "fc32",
        "xcvr": [{ "args": "addr0=1.1.1.1", "alignsize": 8192, "tx": { ` ~ ch ~ ` }, "rx": { ` ~ ch ~ ` } }],
        "rx": [{ "args": "addr0=1.1.1.2", "alignsize": 1024, ` ~ ch ~ ` }] }`, dst, w);
    auto c = dst["controllers"];
    assert(c["RX0"]["alignSize"].integer == 8192);
    assert(c["RX1"]["alignSize"].integer == 1024);
    assert("alignSize" !in c["TX0"].object);
    assert(dst["devices"]["USRP0"]["tx-streamers"][0]["devfmt"].str == "ComplexInt8");
    assert(dst["devices"]["USRP1"]["rx-streamers"][0]["devfmt"].str == "ComplexInt8");

    convertForTest(`{ "version": 2, "otwfmt": "sc16", "tx": [{ "args": "a=b", ` ~ ch ~ ` }] }`, dst, w);
    assert("devfmt" !in dst["devices"]["USRP0"]["tx-streamers"][0].object);
}

// v1 (x300_1G_TXRX.json相当) が v1 -> v2 -> v3 と通る
unittest
{
    JSONValue[string] dst;
    string[] w;
    assert(convertForTest(`{
        "tx-args": "addr0=192.168.10.2", "rx-args": "addr0=192.168.10.2",
        "tx-rate": 10e6, "rx-rate": 10e6, "tx-freq": 2.45e9, "rx-freq": 2.45e9, "tx-gain": 10, "rx-gain": 30,
        "clockref": "internal", "timeref": "internal", "timesync": true,
        "tx-channels": "0", "rx-channels": "0", "tx-subdev": "A:0", "rx-subdev": "B:0",
        "tx-ant": "TX/RX", "rx-ant": "TX/RX", "recv_align": 2048, "port": 8888 }`, dst, w));
    assert(dst["version"].integer == 3 && dst["port"].integer == 8888);
    auto d = dst["devices"].object;
    assert(d["USRP0"]["args"].str == "addr0=192.168.10.2" && d["USRP0"]["mode"].str == "TX");
    assert(d["USRP1"]["args"].str == "addr0=192.168.10.2" && d["USRP1"]["mode"].str == "RX");
    assert(d["USRP0"]["clockref"] == parseJSON(`["internal"]`) && d["USRP1"]["timeref"] == parseJSON(`["internal"]`));
    assert(d["USRP0"]["tx-subdev"] == parseJSON(`["A:0"]`) && d["USRP1"]["rx-subdev"] == parseJSON(`["B:0"]`));
    assert(dst["controllers"]["RX0"]["alignSize"].integer == 2048);
    // timesync: true は v1 でも失われない
    assert(!anyWarn(w, "timesync is false"));
    assert(anyWarn(w, "same address"));

    // v3 はそのまま通る
    assert(!convertForTest(`{ "version": 3, "devices": {}, "controllers": {} }`, dst, w));
    assert(w.length == 0 && dst["version"].integer == 3);
}

// 断る場面．メッセージにキーの場所が入る
unittest
{
    enum ch = `"rate": 1e6, "freq": 1e9, "gain": 0, "channels": [0]`;
    string tx(string extra) { return `{ "version": 2, "tx": [{ "args": "a=b", ` ~ extra ~ ` }] }`; }

    assert(errorOf(`{ "version": 4 }`) == "[EzSDR] Unsupported config version 4 (supported: 2 and 3).");
    assert(errorOf(`{ "version": 2 }`).canFind("none of 'xcvr', 'tx', 'rx' is present."));
    assert(errorOf(`{ "version": 2, "tx": {} }`).canFind("'tx' must be an array of objects."));
    assert(errorOf(`{ "version": 2, "rx": [1] }`).canFind("'rx' must be an array of objects."));
    assert(errorOf(`{ "version": 2, "rx": [{ ` ~ ch ~ ` }] }`).canFind("rx[0]: 'args' is required."));
    assert(errorOf(tx(`"rate": 1e6, "freq": 1e9`)).canFind("tx[0]: 'channels' is required."));
    assert(errorOf(tx(`"freq": 1e9, "channels": [0]`)).canFind("tx[0]: 'rate' is required."));
    assert(errorOf(tx(`"rate": 1e6, "channels": [0]`)).canFind("tx[0]: 'freq' is required."));
    assert(errorOf(`{ "version": 2, "xcvr": [{ "args": "a=b", "tx": { ` ~ ch ~ ` } }] }`).canFind("xcvr[0]: 'rx' is required."));
    assert(errorOf(tx(`"rate": 1e6, "freq": 1e9, "channels": []`)).canFind("tx[0].channels: must be a non-empty list of channel numbers."));
    assert(errorOf(tx(`"rate": 1e6, "freq": 1e9, "channels": "a"`)).canFind("tx[0].channels: must be a non-empty list"));
    assert(errorOf(tx(`"rate": 1e6, "freq": [1e9], "channels": [0, 1]`)).canFind("tx[0].freq: has 1 values but 'channels' has 2."));
    assert(errorOf(`{ "version": 2, "cpufmt": "sc16", "tx": [{ "args": "a=b", ` ~ ch ~ ` }] }`).canFind(`cpufmt: only "fc32" is supported, got "sc16".`));
    assert(errorOf(`{ "version": 2, "otwfmt": "sc12", "tx": [{ "args": "a=b", ` ~ ch ~ ` }] }`).canFind(`otwfmt: only "sc16" and "sc8" can be converted, got "sc12".`));
    assert(errorOf(tx(ch ~ `, "clockref": 1`)).canFind("tx[0].clockref: must be a string."));
    assert(errorOf(`{ "tx-args": "a=b" }`).canFind("tx[0]: 'channels' is required."));
    assert(errorOf(`{ "port": 1 }`).canFind("none of 'xcvr', 'tx', 'rx' is present."));
}

// 値の型の検査，argsのtrim，bw<=0の注意
unittest
{
    enum base = `"args": "a=b", "rate": 1e6, "channels": [0]`;
    string tx(string extra) { return `{ "version": 2, "tx": [{ ` ~ base ~ `, ` ~ extra ~ ` }] }`; }

    assert(errorOf(tx(`"freq": 1e9, "int_n": 1`)).canFind("tx[0].int_n: must be a boolean"));
    assert(errorOf(tx(`"freq": 1e9, "int_n": [1]`)).canFind("tx[0].int_n[0]: must be a boolean."));
    assert(errorOf(tx(`"freq": "1e9"`)).canFind("tx[0].freq: must be a number"));
    assert(errorOf(tx(`"freq": 1e9, "gain": 30, "bw": "x"`)).canFind("tx[0].bw: must be a number"));
    assert(errorOf(`{ "version": 2, "tx": [{ "args": "a=b", "rate": "1e6", "freq": 1e9, "channels": [0] }] }`).canFind("tx[0].rate: must be a number."));
    assert(errorOf(`{ "version": 2, "tx": [{ "args": "a=b", "rate": 1e6, "freq": 1e9, "channels": [0, 1], "gain": [30, "x"] }] }`).canFind("tx[0].gain[1]: must be a number."));
    assert(errorOf(`{ "version": 2, "rx": [{ ` ~ base ~ `, "freq": 1e9, "alignsize": 0 }] }`).canFind("rx[0].alignsize: must be a positive integer."));
    assert(errorOf(`{ "version": 2, "rx": [{ ` ~ base ~ `, "freq": 1e9, "alignsize": "4096" }] }`).canFind("rx[0].alignsize: must be a positive integer."));
    assert(errorOf(tx(`"freq": 1e9, "ant": 1`)).canFind("tx[0].ant: must be a string."));
    assert(errorOf(tx(`"freq": 1e9, "subdev": 1`)).canFind("tx[0].subdev: must be a string."));

    JSONValue[string] dst;
    string[] w;
    convertForTest(`{ "version": 2, "rx": [{ "args": "addr0=192.168.10.2,addr1 =192.168.10.3", "clockref": "external",
        "channels": [0], "rate": 1e6, "freq": 1e9, "gain": 0, "bw": 0 }] }`, dst, w);
    assert(dst["devices"]["USRP0"]["clockref"] == parseJSON(`["external", "external"]`));
    assert(anyWarn(w, "rx[0].bw: 0 is not applied in v3 (only positive values are set)."), w.to!string);
    assert(countMotherboards("addr0 = 1.1.1.1 , addr1=2.2.2.2") == 2);
    // UHDのseparate_device_addrと同じ数え方
    assert(countMotherboards("resource0=RIO0,resource1=RIO1") == 2);
    assert(countMotherboards("addr=a b") == 2);
    assert(countMotherboards("addr0=a,addr1=b") == 2);
    assert(countMotherboards("addr0=a,addr1=b,send_frame_size=9000") == 2);
    assert(countMotherboards("addr=a,send_frame_size=9000") == 1);
    assert(countMotherboards("recv_offload_thread_0_cpu=1,type=x300") == 1);

    // スカラーのbw: 0 は，複数チャネルでも注意は1行
    convertForTest(`{ "version": 2, "tx": [{ "args": "a=b", "rate": 1e6, "freq": 1e9, "gain": 0, "bw": 0, "channels": [0, 1] }] }`, dst, w);
    assert(w.count!(x => x.canFind(".bw: 0 is not applied")) == 1, w.to!string);
    assert(addrValues("addr0 = 1.1.1.1") == ["1.1.1.1"]);
}

// 変換した結果が getListOrAAFromJSON に通る
unittest
{
    JSONValue[string] dst;
    string[] w;
    convertForTest(`{ "version": 2, "tx": [{ "args": "a=b", "rate": 1e6, "freq": 1e9, "gain": 0, "channels": [0] }],
        "rx": [{ "args": "a=b", "rate": 1e6, "freq": 1e9, "gain": 0, "channels": [0] }] }`, dst, w);
    auto devs = getListOrAAFromJSON(dst["devices"]);
    auto ctrls = getListOrAAFromJSON(dst["controllers"]);
    assert(devs.length == 2 && devs[0]["name"].str == "USRP0" && devs[1]["name"].str == "USRP1");
    assert(ctrls.length == 2 && ctrls[0]["name"].str == "RX0" && ctrls[1]["name"].str == "TX0");
}


// ---- 事前検査の unittest（#31 段階1） ----

version(unittest)
{
    private string[] errorsOf3(string json) { return validateSettingsV3(J(json)); }

    private bool hasErr(string[] e, string part) { return anyWarn(e, part); }

    // 正しい設定に差し替えを入れる．dev，ctrl は "devices"，"controllers" の中身
    private string cfg3(string dev, string ctrl, string tail = `"port": 8888`) {
        return `{ "version": 3, "devices": ` ~ dev ~ `, "controllers": ` ~ ctrl ~ `, ` ~ tail ~ ` }`;
    }

    enum okDev = `{ "U": { "type": "MultiUSRP", "tx-streamers": [{}, {}], "rx-streamers": [{}] } }`;
    enum okCtrl = `{ "TX0": { "type": "CyclicTX", "streamers": ["U:TX:1"] } }`;
}

unittest
{
    assert(errorsOf3(cfg3(okDev, okCtrl)).length == 0);
    // 配列の形
    assert(errorsOf3(cfg3(`[{ "name": "U", "type": "HackRF" }]`, `[{ "name": "C", "type": "CyclicRX:ComplexInt8", "streamers": ["U"] }]`)).length == 0);
    // 検査は設定を書き換えない
    auto s = J(cfg3(okDev, okCtrl));
    auto before = JSONValue(s).toString;
    validateSettingsV3(s);
    assert(JSONValue(s).toString == before);
}

unittest
{
    // トップ
    auto e = errorsOf3(`{ "version": 3 }`);
    assert(e.length == 3, e.to!string);
    assert(hasErr(e, `devices: required key is missing. Add "devices"`));
    assert(hasErr(e, `controllers: required key is missing.`));
    assert(hasErr(e, `port: required key is missing. Add "port": 8888, or pass --port.`));

    assert(hasErr(errorsOf3(cfg3(okDev, okCtrl, `"port": "8888"`)), `port: must be an integer from 1 to 65535, got string "8888".`));
    assert(hasErr(errorsOf3(cfg3(okDev, okCtrl, `"port": 70000`)), `port: must be an integer from 1 to 65535, got integer 70000.`));
    assert(hasErr(errorsOf3(cfg3(okDev, okCtrl, `"port": 0`)), `port: must be an integer from 1 to 65535`));
    assert(errorsOf3(cfg3(okDev, okCtrl, `"port": 65535`)).length == 0);
    assert(hasErr(errorsOf3(cfg3(`"x"`, okCtrl)), `devices: must be an object (name -> settings) or an array of objects with "name", got string "x".`));
    assert(hasErr(errorsOf3(cfg3(`{ "A": 1 }`, okCtrl)), `devices.A: must be an object, got integer 1.`));
    assert(hasErr(errorsOf3(cfg3(`[1]`, okCtrl)), `devices[0]: must be an object, got integer 1.`));
    assert(hasErr(errorsOf3(cfg3(`[{ "type": "HackRF" }]`, `{}`)), `devices[0].name: required key is missing (array form needs "name" in every element).`));
    assert(hasErr(errorsOf3(cfg3(`[{ "name": 5, "type": "HackRF" }]`, `{}`)), `devices[0].name: must be a string, got integer 5.`));
    assert(hasErr(errorsOf3(cfg3(`{ "H": { "name": "H", "type": "HackRF" } }`, `{}`)), `devices.H.name: remove this key; in object form the key 'H' is the name.`));
}

unittest
{
    // type
    assert(hasErr(errorsOf3(cfg3(`{ "A": {} }`, `{}`)), `devices.A.type: required key is missing. Available device types: 'MultiUSRP', 'UHD_RFNoC', 'USRP_TX_LoopDRAM', 'HackRF'.`));
    assert(hasErr(errorsOf3(cfg3(`{ "A": { "type": 1 } }`, `{}`)), `devices.A.type: must be a string, got integer 1.`));
    auto e = errorsOf3(cfg3(`{ "A": { "type": "MultiUSPR" } }`, `{}`));
    assert(hasErr(e, `devices.A.type: unknown device type 'MultiUSPR'. Did you mean 'MultiUSRP'? Available:`), e.to!string);
    e = errorsOf3(cfg3(okDev, `{ "TX0": { "type": "CyclicTx", "streamers": [] } }`));
    assert(hasErr(e, `controllers.TX0.type: unknown controller type 'CyclicTx'. Did you mean 'CyclicTX'? Available: 'CyclicTX', 'CyclicRX'`), e.to!string);
    assert(hasErr(errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX:Foo", "streamers": [] } }`)), `controllers.C.type: unknown element type 'Foo'`));
    assert(hasErr(errorsOf3(cfg3(okDev, `{ "C": { "streamers": [] } }`)), `controllers.C.type: required key is missing.`));
}

unittest
{
    // streamers と参照先
    assert(hasErr(errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX" } }`)), `controllers.C.streamers: required key is missing. Add "streamers"`));
    assert(hasErr(errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX", "streamers": "U:TX:0" } }`)), `controllers.C.streamers: must be an array of strings, got string`));
    assert(hasErr(errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX", "streamers": [0] } }`)), `controllers.C.streamers[0]: must be a string, got integer 0.`));
    auto e = errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX", "streamers": ["V:TX:0"] } }`));
    assert(hasErr(e, `controllers.C.streamers[0]: device 'V' is not defined. Defined devices: 'U'.`), e.to!string);
    e = errorsOf3(cfg3(`{ "USRP0": { "type": "HackRF" } }`, `{ "C": { "type": "CyclicTX", "streamers": ["USRP9"] } }`));
    assert(hasErr(e, `device 'USRP9' is not defined. Defined devices: 'USRP0'. Did you mean 'USRP0'?`), e.to!string);

    // 書式：MultiUSRP と UHD_RFNoC
    foreach(t; ["MultiUSRP", "UHD_RFNoC"]) {
        string dev = `{ "U": { "type": "` ~ t ~ `", "tx-streamers": [{}], "rx-streamers": [{}] } }`;
        string c(string s) { return `{ "C": { "type": "CyclicTX", "streamers": ["` ~ s ~ `"] } }`; }
        assert(errorsOf3(cfg3(dev, c("U:TX:0"))).length == 0);
        assert(errorsOf3(cfg3(dev, c("U:RX:0"))).length == 0);
        foreach(bad; ["U", "U:tx:0", "U:TX:a", "U:TX:-1", "U:TX:0:1"])
            assert(hasErr(errorsOf3(cfg3(dev, c(bad))), format("'%s' must be '<device>:TX:<index>' or '<device>:RX:<index>' for a %s device, e.g. 'U:TX:0'.", bad, t)));
        assert(hasErr(errorsOf3(cfg3(dev, c("U:TX:3"))), "'U:TX:3' refers to tx-streamers[3], but devices.U.tx-streamers has 1 entries (valid index: 0 to 0)."));
        assert(hasErr(errorsOf3(cfg3(`{ "U": { "type": "` ~ t ~ `" } }`, c("U:RX:0"))), "but devices.U.rx-streamers is missing."));
        assert(hasErr(errorsOf3(cfg3(`{ "U": { "type": "` ~ t ~ `", "rx-streamers": 1 } }`, c("U:RX:0"))), "devices.U.rx-streamers must be an array"));
    }

    // USRP_TX_LoopDRAM
    string loop = `{ "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{}, {}] } }`;
    string lc(string s) { return `{ "C": { "type": "CyclicTX", "streamers": ["` ~ s ~ `"] } }`; }
    assert(errorsOf3(cfg3(loop, lc("D:1"))).length == 0);
    assert(hasErr(errorsOf3(cfg3(loop, lc("D"))), "'D' must be '<device>:<index>' for a USRP_TX_LoopDRAM device; use 'D:0'."));
    assert(hasErr(errorsOf3(cfg3(loop, lc("D:x"))), "must be '<device>:<index>'"));
    assert(hasErr(errorsOf3(cfg3(loop, lc("D:2"))), "'D:2' refers to tx-streamers[2], but devices.D.tx-streamers has 2 entries (valid index: 0 to 1)."));

    // HackRF は名前のあとを読まない
    assert(errorsOf3(cfg3(`{ "H": { "type": "HackRF" } }`, lc("H:whatever"))).length == 0);

    // 配列の形の場所
    assert(hasErr(errorsOf3(cfg3(`[{ "name": "D", "type": "USRP_TX_LoopDRAM", "tx-streamers": [] }]`, `[{ "name": "C", "type": "CyclicTX", "streamers": ["D:0"] }]`)),
        "controllers[0].streamers[0]: 'D:0' refers to tx-streamers[0], but devices[0].tx-streamers has 0 entries."));
}

unittest
{
    // 不備はすべて集める．型の誤りのデバイスを指す参照では，行を増やさない
    auto e = errorsOf3(cfg3(`{ "A": { "type": "Nope" }, "B": { "type": "HackRF" } }`,
        `{ "C": { "type": "CyclicTX", "streamers": ["A:TX:0", "B", "Z"] } }`, `"port": "x"`));
    assert(e.length == 3, e.to!string);
    assert(hasErr(e, "port: "));
    assert(hasErr(e, "devices.A.type: unknown device type 'Nope'."));
    assert(hasErr(e, "controllers.C.streamers[2]: device 'Z' is not defined."));

    // 文面（出力の形）
    bool threw1, threw2;
    try throwIfInvalid(e, "c.json", true);
    catch(ConfigError ex) {
        assert(ex.msg.startsWith("[EzSDR] Invalid config (c.json) (converted from v2; locations refer to the converted config printed above): 3 errors\n[EzSDR]   "), ex.msg);
        threw1 = true;
    }
    assert(threw1, "no exception");
    try throwIfInvalid(["x: y"], "stdin", false);
    catch(ConfigError ex) {
        assert(ex.msg == "[EzSDR] Invalid config (stdin): 1 error\n[EzSDR]   x: y");
        threw2 = true;
    }
    assert(threw2, "no exception");
    throwIfInvalid(null, "stdin", false);   // 不備なしは投げない
}

unittest
{
    // JSON の文法とトップレベル
    void expectMsg(string text, string part) {
        try parseConfigText(text, "config.json");
        catch(ConfigError ex) { assert(ex.msg.canFind(part), ex.msg); return; }
        assert(false, "no exception: " ~ text);
    }
    expectMsg(`{"version":3,`, "[EzSDR] Invalid config (config.json): not valid JSON: ");
    expectMsg(`[]`, "(top level): must be an object, got array.");
    assert(parseConfigText(`{"a": 1}`, "x")["a"].integer == 1);
}

// --port の範囲
unittest
{
    foreach(s; ["0", "-1", "65536", "abc", "", "1e3", "32768x"])
        assertThrownConfig(s);
    assert(parsePortOption("1") == 1);
    assert(parsePortOption("32768") == 32768);
    assert(parsePortOption("65535") == 65535);
}

version(unittest)
{
    private void assertThrownConfig(string s) {
        try parsePortOption(s);
        catch(ConfigError ex) { assert(ex.msg.canFind("--port: must be an integer from 1 to 65535"), ex.msg); return; }
        assert(false, "no exception: " ~ s);
    }
}

// 定義が壊れているデバイスを指す参照は，行を増やさない．空の名前でも範囲外を読まない
unittest
{
    auto e = errorsOf3(`{"version":3,"port":8888,"devices":{"A":1},"controllers":{"C":{"type":"CyclicTX","streamers":["A:TX:0"]}}}`);
    assert(e.length == 1 && hasErr(e, "devices.A: must be an object"), e.to!string);
    e = errorsOf3(`{"version":3,"port":8888,"controllers":{"C":{"type":"CyclicTX","streamers":["A:TX:0"]}}}`);
    assert(e.length == 1 && hasErr(e, "devices: required key is missing"), e.to!string);
    e = errorsOf3(`{"version":3,"port":8888,"devices":[{"type":"HackRF"}],"controllers":{"C":{"type":"CyclicTX","streamers":["A"]}}}`);
    assert(e.length == 1 && hasErr(e, "devices[0].name: required key is missing"), e.to!string);
    e = errorsOf3(`{"version":3,"port":8888,"devices":"x","controllers":{"C":{"type":"CyclicTX","streamers":["A"]}}}`);
    assert(e.length == 1 && hasErr(e, "devices: must be an object"), e.to!string);

    // 名前の読めない要素があっても，ほかのデバイスを指す参照の書式は検査する
    e = errorsOf3(`{"version":3,"port":8888,"devices":[{"type":"HackRF"},{"name":"U","type":"MultiUSRP","tx-streamers":[{}]}],"controllers":{"C":{"type":"CyclicTX","streamers":["U:tx:0"]}}}`);
    assert(e.length == 2 && hasErr(e, "devices[0].name: required key is missing") && hasErr(e, "'U:tx:0' must be '<device>:TX:<index>'"), e.to!string);

    e = errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX", "streamers": ["", ":TX:0"] } }`));
    assert(e.length == 2 && hasErr(e, "controllers.C.streamers[0]: '' has no device name.") && hasErr(e, "controllers.C.streamers[1]: ':TX:0' has no device name."), e.to!string);
}

// 互換性の番人：配布している設定例（v1・v2を含む）と，v2 からの変換の結果は，エラー 0 件で通る
unittest
{
    import std.file : dirEntries, SpanMode, readText;
    size_t n = 0;
    foreach(dir; ["config_examples", "client/examples"])
        foreach(f; dirEntries(dir, "*.json", SpanMode.depth)) {
            if(!f.isFile || f.name.canFind("old_v1v2")) continue;
            auto s = parseSettingFile(parseJSON(readText(f.name)).object);
            string[] w;
            convertSettingJSONToV3(s, w);
            auto e = validateSettingsV3(s);
            assert(e.length == 0, f.name ~ ": " ~ e.to!string);
            ++n;
        }
    assert(n >= 19, "too few example configs were checked: " ~ n.to!string);

    JSONValue[string] dst;
    string[] w;
    convertForTest(`{
        "version": 2,
        "tx": [{ "args": "addr0=192.168.41.31", "rate": 20e6, "freq": 2.4e9, "gain": 30, "channels": "0" }],
        "rx": [{ "args": "addr0=192.168.41.31", "rate": 20e6, "freq": 2.4e9, "gain": 30, "channels": "0,1" }],
        "port": 8888 }`, dst, w);
    auto e = validateSettingsV3(dst);
    assert(e.length == 0, e.to!string);
}
