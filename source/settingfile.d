module settingfile;

import std.json;
import std.exception : enforce;
import std.algorithm : startsWith, endsWith, sort, canFind, map, all, splitter, findSplit, count;
import std.array : array, split, replace;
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
    JSONValue recursiveParse(JSONValue json, JSONValue[string] consts, ref bool updated, string loc)
    {
        if(json.type == JSONType.string) {
            auto str = json.str;
            if(str.startsWith("!COMPUTE(") && str.endsWith(")")) {
                auto expr = str[9 .. $ - 1];
                
                bool allConstsEvaluated;
                double evalResult;
                try evalResult = evaluateExpression(expr, consts, allConstsEvaluated);
                catch(ConfigError ex) throw new ConfigError(loc ~ ": " ~ ex.msg.idup);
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
                    throw new ConfigError(format("[EzSDR] Invalid config: %s: undefined constant '%s' (not in \"CONSTANTS\").", loc, key));
                }
            }

            return json;
        }
        else if(json.type == JSONType.object) {
            JSONValue[string] result;
            foreach(k, v; json.object) {
                // "__"で始まるキーはコメントなので，値の定数は展開しない
                result[k] = k.startsWith("__") ? v : recursiveParse(v, consts, updated, loc.length ? loc ~ "." ~ k : k);
            }
            return JSONValue(result);
        }
        else if(json.type == JSONType.array) {
            JSONValue[] result;
            foreach(i, v; json.array) {
                result ~= recursiveParse(v, consts, updated, format("%s[%s]", loc, i));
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
            enforce!ConfigError(json["CONSTANTS"].type == JSONType.object, "[EzSDR] Invalid config: CONSTANTS: must be an object, got " ~ jsonGot(json["CONSTANTS"]) ~ ".");
            consts = json["CONSTANTS"].object;
        }

        // 更新があったかどうかを記録して，もし更新がなければループを抜ける
        bool updated = false;
        json = recursiveParse(JSONValue(json), consts, updated, "").object;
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
            throw new ConfigError(format("undefined constant '%s' in the expression (not in \"CONSTANTS\").", key));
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
            if(key.startsWith("__")) continue;      // コメント
            auto e = json.object[key];
            enforce(e.type == JSONType.object, "Each element must be an object.");
            enforce(!(nameKey in e.object), format("Each element must not have the key '%s' when using associative array format.", nameKey));

            e[nameKey] = key;
            dst ~= e;
        }
    }

    return dst;
}


// ---- USRP_TX_LoopDRAM の書き下し（#27）：UHD_RFNoC の設定に書き換える ----

private
void eachElem(ref JSONValue root, string nameKey, scope void delegate(string name, ref JSONValue elem) f)
{
    if(root.type == JSONType.array) {
        foreach(ref e; root.array)
            if(e.type == JSONType.object) f(nameKey in e.object && e.object[nameKey].type == JSONType.string ? e.object[nameKey].str : "", e);
    } else if(root.type == JSONType.object) {
        foreach(k, ref e; root.object)
            if(!k.startsWith("__") && e.type == JSONType.object) f(k, e);
    }
}

private
long idOf(JSONValue v)
{
    switch(v.type) {
    case JSONType.integer:  return v.integer;
    case JSONType.uinteger: return cast(long)v.uinteger;
    default:                return cast(long)v.floating;
    }
}

// 事前検査を通った設定の USRP_TX_LoopDRAM を，同じ意味の UHD_RFNoC に書き換える．書き換えた装置の名前を返す．
// freq が無いか負のチャネルは，LoopDRAM がそのストリーマーの残りのチャネルの Radio の設定を飛ばすので，その radios を出さない
string[] lowerLoopDRAMToRFNoC(ref JSONValue[string] settings, out string[] warnings)
{
    string[] names;
    auto devs = "devices" in settings;
    if(devs is null) return names;

    eachElem(*devs, "name", (string name, ref JSONValue dev) {
        auto src = dev.object;
        auto ty = "type" in src;
        if(ty is null || ty.type != JSONType.string || ty.str != "USRP_TX_LoopDRAM") return;

        JSONValue[string] dst;
        // 写すのは共通のキー，name，コメントだけ．未知のキー（"rx-streamers" など）は，UHD_RFNoC が読んでしまうので写さない
        foreach(k, v; src)
            if(k == "args" || k == "clockref" || k == "timeref" || k == "name" || k.startsWith("__")) dst[k] = v;
        dst["type"] = "UHD_RFNoC";

        JSONValue[] conns, radios, streamers;
        auto sts = "tx-streamers" in src;
        if(sts !is null && sts.type == JSONType.array) foreach(si, st; sts.array) {
            auto o = st.object;
            const n = "radio_id" in o ? o["radio_id"].array.length : 1;
            JSONValue[] connectTo;
            bool skipRadios;
            foreach(i; 0 .. n) {
                JSONValue at(string k, long dflt) { return k in o ? o[k].array[i] : JSONValue(dflt); }
                const rep = format("0/Replay#%s:%s", idOf(at("replay_id", 0)), idOf(at("replay_ch", 0)));
                const rad = format("0/Radio#%s:%s", idOf(at("radio_id", 0)), idOf(at("radio_ch", 0)));
                conns ~= JSONValue(rep ~ " => " ~ rad);
                connectTo ~= JSONValue(rep);
                if(skipRadios) continue;
                auto f = "freq" in o;
                if(f is null || numOf(f.array[i]) < 0) {
                    skipRadios = true;
                    warnings ~= format("[EzSDR] WARNING: devices.%s.tx-streamers[%s].freq[%s]: is missing or negative; the radio settings of channel %s and later of this streamer are not applied.", name, si, i, i);
                    continue;
                }
                JSONValue[string] r;
                r["for"] = JSONValue([JSONValue(rad)]);
                foreach(kv; [["tx_args", "tx-args"], ["freq", "tx-freq"], ["rate", "tx-rate"], ["gain", "tx-gain"], ["ant", "tx-ant"], ["bw", "tx-bw"]])
                    if(kv[0] in o) r[kv[1]] = o[kv[0]].array[i];
                radios ~= JSONValue(r);
            }
            streamers ~= JSONValue(["type": JSONValue("replay"), "connect_to": JSONValue(connectTo)]);
        }
        dst["connections"] = JSONValue(conns);
        dst["radios"] = JSONValue(radios);
        dst["tx-streamers"] = JSONValue(streamers);
        dev = JSONValue(dst);
        names ~= name;
    });
    if(names.length == 0) return names;

    // コントローラの "<name>:<n>[:...]" を "<name>:TX:<n>" に直す（3 番目以降は今も読まれていない）
    auto ctrls = "controllers" in settings;
    if(ctrls !is null) eachElem(*ctrls, "name", (string _n, ref JSONValue c) {
        auto ss = "streamers" in c.object;
        if(ss is null || ss.type != JSONType.array) return;
        foreach(ref s; ss.array) {
            if(s.type != JSONType.string) continue;
            auto p = s.str.split(":");
            if(p.length >= 2 && names.canFind(p[0]) && parseIndex(p[1]) >= 0)
                s = JSONValue(format("%s:TX:%s", p[0], parseIndex(p[1])));
        }
    });
    return names;
}


// ---- 事前検査（#31 段階1）：装置を開く前に，設定全体の骨組みと参照先を検査する ----

enum string[] deviceTypes = ["MultiUSRP", "UHD_RFNoC", "USRP_TX_LoopDRAM", "HackRF", "BladeRF"];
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


// ---- 型ごとのキーの表（#31 段階2）．今のコード（D と cpp/）が実際に読むキーだけを載せる ----

// 1つのストリーマーのチャネル数の上限．送信の LoopByBurst（device/package.d の maxSlot）と受信の cyclicrx.d の C[][32] が
// これを超えるとリリースビルドでスタックを壊す（#30）
enum size_t maxStreamerChannels = 32;

private enum Kind { str, num, nonNegNum, nonNegInt, boolean, strArr, uintArr, numArr, flag, choice, objArr }

// required：無ければエラー．sub：objArr の要素の表の名前．note：choice では値の呼び名，それ以外では欠落のときの補足
private struct KeySpec
{
    string key;
    Kind kind;
    bool required;
    string sub;
    string[] choices;
    string note;
}

private
KeySpec[] specsOf(string tbl)
{
    alias K = Kind;
    KeySpec s(string k, Kind kind, bool req = false, string note = null) { return KeySpec(k, kind, req, null, null, note); }
    KeySpec fmt(string k) { return KeySpec(k, K.choice, false, null, controllerElemTypes.dup, "format"); }
    KeySpec objs(string k, string sub) { return KeySpec(k, K.objArr, false, sub); }
    KeySpec mode(string[] ch, bool req) { return KeySpec("mode", K.choice, req, null, ch, "mode"); }

    switch(tbl) {
    // デバイス（cpp/uhd_usrp/multiusrp.cpp:311-381，hackrf.d:63-135 など）
    case "MultiUSRP":
        return [mode(["TX", "RX", "TRX"], false), s("args", K.str), s("clockref", K.strArr), s("timeref", K.strArr),
                s("tx-subdev", K.strArr), s("rx-subdev", K.strArr),
                objs("tx-channels", "MultiUSRP.chan"), objs("rx-channels", "MultiUSRP.chan"),
                objs("tx-streamers", "MultiUSRP.streamer"), objs("rx-streamers", "MultiUSRP.streamer")];
    case "MultiUSRP.chan":
        return [s("for-channels", K.uintArr, true), s("rate", K.nonNegNum, true, "sampling rate in Hz"), s("freq", K.nonNegNum, true, "center frequency in Hz"),
                s("gain", K.num), s("bw", K.num), s("lo_offset", K.num), s("int_n", K.flag), s("ant", K.str)];
    case "MultiUSRP.streamer":
        return [s("channels", K.uintArr, true), fmt("srvfmt"), fmt("devfmt")];
    case "UHD_RFNoC":
        return [s("args", K.str), s("clockref", K.strArr), s("timeref", K.strArr), s("connections", K.strArr),
                objs("tx-streamers", "RFNoC.tx"), objs("rx-streamers", "RFNoC.rx"), objs("radios", "RFNoC.radio")];
    case "RFNoC.tx":
    case "RFNoC.rx":
        return [KeySpec("type", K.choice, false, null, ["default", "replay"], "streamer type"),
                s(tbl == "RFNoC.tx" ? "connect_to" : "connect_from", K.strArr), fmt("srvfmt"), fmt("devfmt")];
    case "RFNoC.radio":
        return [s("for", K.strArr),
                s("tx-args", K.str), s("tx-freq", K.num), s("tx-rate", K.num), s("tx-gain", K.num), s("tx-ant", K.str), s("tx-bw", K.num),
                s("rx-args", K.str), s("rx-freq", K.num), s("rx-rate", K.num), s("rx-gain", K.num), s("rx-ant", K.str), s("rx-bw", K.num)];
    case "USRP_TX_LoopDRAM":
        return [s("args", K.str), s("clockref", K.strArr), s("timeref", K.strArr), objs("tx-streamers", "LoopDRAM.streamer")];
    case "LoopDRAM.streamer":
        return [s("tx_args", K.strArr, true, "one USRP args string per channel"), s("radio_id", K.uintArr), s("radio_ch", K.uintArr),
                s("replay_id", K.uintArr), s("replay_ch", K.uintArr), s("freq", K.numArr), s("rate", K.numArr), s("gain", K.numArr),
                s("ant", K.strArr), s("bw", K.numArr)];
    case "HackRF":
        return [mode(["TX", "RX"], true), s("serial", K.str, true), s("rate", K.num, true, "sampling rate in Hz"), s("freq", K.num, true, "center frequency in Hz"),
                s("bw", K.num), s("HW_sync", K.boolean), s("useRFAmp", K.boolean), s("useANTPwr", K.boolean), s("clkout", K.boolean),
                s("gain", K.nonNegInt), s("bufferSize", K.nonNegInt)];
    // bladeRF 2.0 micro（cpp/bladerf/bladerf.cpp）．"mode" は無く，tx-freq・rx-freq の有無で向きが決まる．利得は必須（下の検査）
    case "BladeRF":
        return [s("serial", K.str), s("rate", K.num, true, "sampling rate in Hz"),
                s("tx-freq", K.num), s("tx-gain", K.num), s("tx-bw", K.num),
                s("rx-freq", K.num), s("rx-gain", K.num), s("rx-bw", K.num), fmt("srvfmt")];
    // コントローラ（cyclictx.d:125，cyclicrx.d:431-443）．CyclicTX に alignSize は無い
    case "CyclicTX":
        return [s("singleThread", K.boolean)];
    case "CyclicRX":
        return [s("singleThread", K.boolean), s("alignSize", K.nonNegInt), s("initStreaming", K.boolean)];
    default:
        return null;
    }
}

// 設定の最上位で読まれるキー（app.d，settingfile.d，cyclicrx.d の parseMaxReceiveBytes）
enum string[] topKeys = ["version", "devices", "controllers", "port", "CONSTANTS", "maxReceiveBytes"];


private
double numOf(JSONValue v)
{
    return v.type == JSONType.integer ? cast(double) v.integer : (v.type == JSONType.uinteger ? cast(double) v.uinteger : v.floating);
}

private
bool isNumber(JSONValue v)
{
    return v.type == JSONType.integer || v.type == JSONType.uinteger || v.type == JSONType.float_;
}

private
bool isNonNegInt(JSONValue v)
{
    return v.type == JSONType.uinteger || (v.type == JSONType.integer && v.integer >= 0);
}

// 整数の配列を C++ は nlohmann の get<std::vector<int>> などで読み，実数は static_cast で受ける
// （/usr/include/nlohmann/detail/conversions/from_json.hpp:67）．!COMPUTE の結果は必ず実数になるので，0以上で整数の値の実数も受ける
private
bool isNonNegWhole(JSONValue v)
{
    import std.math : floor;
    return isNonNegInt(v) || (v.type == JSONType.float_ && v.floating >= 0 && v.floating == floor(v.floating) && v.floating < 4294967296.0);
}

// 値が表の形に合わなければ，直し方を添えた文面を返す．合えば空
private
string kindProblem(JSONValue v, KeySpec sp)
{
    const got = jsonGot(v);
    // 文字列で書かれた数・真偽値には，引用符を外すよう添える
    string unquote() {
        if(v.type != JSONType.string) return "";
        auto t = v.str.strip;
        bool ok = t == "true" || t == "false";
        if(!ok) { try { t.to!double; ok = true; } catch(Exception) {} }
        return ok ? " Write it without quotes: " ~ t ~ "." : "";
    }
    // 配列であるべき所の単一の値には，配列で書くよう添える
    string oneToArray(bool elemOk) { return elemOk ? " Write [" ~ v.toString ~ "]." : ""; }

    // 配列の各要素．最初の不適合を返す
    string elems(bool function(JSONValue) ok, string what) {
        foreach(i, e; v.array)
            if(!ok(e)) return format("must be an array of %s; element [%s] is %s.", what, i, jsonGot(e));
        return "";
    }

    final switch(sp.kind) {
    case Kind.str:
        return v.type == JSONType.string ? "" : "must be a string, got " ~ got ~ ".";
    case Kind.num:
        return isNumber(v) ? "" : "must be a number, got " ~ got ~ "." ~ unquote();
    case Kind.nonNegNum:
        if(!isNumber(v)) return "must be a number, got " ~ got ~ "." ~ unquote();
        return numOf(v) >= 0 ? "" : "must not be negative, got " ~ got ~ ".";
    case Kind.nonNegInt:
        return isNonNegInt(v) ? "" : "must be a non-negative integer, got " ~ got ~ "." ~ unquote();
    case Kind.boolean:
        return (v.type == JSONType.true_ || v.type == JSONType.false_) ? "" : "must be true or false, got " ~ got ~ "." ~ unquote();
    case Kind.flag:
        return "";
    case Kind.choice:
        if(v.type == JSONType.string && sp.choices.canFind(v.str)) return "";
        const what = sp.note.length ? sp.note : "value";
        if(v.type == JSONType.string && v.str == "TRX" && sp.key == "mode")
            return `HackRF has no TRX mode; use "TX" or "RX".`;
        if(v.type != JSONType.string) return format("must be a string, got %s. Use one of %s.", got, quoted(sp.choices));
        return format("unknown %s '%s'.%s Use one of %s.", what, v.str, didYouMean(v.str, sp.choices), quoted(sp.choices));
    case Kind.strArr:
        if(v.type != JSONType.array) return "must be an array of strings, got " ~ got ~ "." ~ oneToArray(v.type == JSONType.string);
        return elems(e => e.type == JSONType.string, "strings");
    case Kind.uintArr:
        if(v.type != JSONType.array) return "must be an array of non-negative integers, got " ~ got ~ "." ~ oneToArray(isNonNegWhole(v));
        return elems(&isNonNegWhole, "non-negative integers");
    case Kind.numArr:
        if(v.type != JSONType.array) return "must be an array of numbers, got " ~ got ~ "." ~ oneToArray(isNumber(v));
        return elems(&isNumber, "numbers");
    case Kind.objArr:
        return v.type == JSONType.array ? "" : "must be an array of objects, got " ~ got ~ ".";
    }
}


// 設定（v3）の不備を「場所: 理由」の1行ずつで返す．設定は書き換えない．不備が無ければ空
// warningsには，起動はするが注意が要る点（読まれないキーなど）を，出力する形（"[EzSDR] WARNING: ..."）で1行ずつ入れる
string[] validateSettingsV3(JSONValue[string] settings, out string[] warnings)
{
    string[] errs;
    void err(string loc, string msg) { errs ~= loc ~ ": " ~ msg; }
    void warn(string loc, string msg) { warnings ~= "[EzSDR] WARNING: " ~ loc ~ ": " ~ msg; }
    static string aN(string dir) { return dir == "TX" ? "a TX" : "an RX"; }

    // 表のとおりに，オブジェクトのキーの有無と型を検査する．表に無いキーは警告（"__"で始まるキーはコメント）
    // extra は表に無いが読まれるキー（呼び出し側で検査する）
    void checkObj(string loc, JSONValue[string] o, string tbl, string[] extra = null) {
        auto specs = specsOf(tbl);
        string[] known = extra.dup;
        foreach(sp; specs) {
            if(!known.canFind(sp.key)) known ~= sp.key;
            const kloc = loc ~ "." ~ sp.key;
            auto p = sp.key in o;
            if(p is null) {
                if(sp.required)
                    err(kloc, "required key is missing." ~ (sp.kind == Kind.choice ? format(" Use %s.", quoted(sp.choices)) : (sp.note.length ? " (" ~ sp.note ~ ")." : "")));
                continue;
            }
            const m = kindProblem(*p, sp);
            if(m.length) { err(kloc, m); continue; }
            if(sp.kind == Kind.objArr)
                foreach(i, e; p.array) {
                    const eloc = format("%s[%s]", kloc, i);
                    if(e.type == JSONType.object) checkObj(eloc, e.object, sp.sub);
                    else err(eloc, "must be an object, got " ~ jsonGot(e) ~ ".");
                }
        }
        auto keys = o.keys;
        keys.sort();
        foreach(k; keys) {
            if(k.startsWith("__") || known.canFind(k)) continue;
            const dym = didYouMean(k, known);
            warn(loc, format("unknown key '%s' is ignored.%s", k, dym.length ? dym : " Known keys: " ~ quoted(known) ~ "."));
        }
    }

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
                if(k.startsWith("__")) continue;    // コメント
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

    // 最上位の未知のキー
    foreach(k; settings.keys.sort) {
        if(k.startsWith("__") || topKeys.canFind(k)) continue;
        const dym = didYouMean(k, topKeys.dup);
        warn("(top level)", format("unknown key '%s' is ignored.%s", k, dym.length ? dym : " Known keys: " ~ quoted(topKeys.dup) ~ "."));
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
        if(!deviceTypes.canFind(t)) {
            err(d.loc ~ ".type", format("unknown device type '%s'.%s Available: %s.", t, didYouMean(t, deviceTypes), quoted(deviceTypes)));
            continue;
        }
        devType[d.name] = t;
        // setup が全要素を読むものだけを検査する．MultiUSRP の tx-channels・rx-channels は mode が使うほう（multiusrp.cpp:349-380），
        // tx-streamers・rx-streamers は参照されたときに番号で読まれる（multiusrp.cpp:390，430）ので，参照された要素だけを checkStreamer で検査する
        auto o = d.obj.dup;
        string[] extra = ["type", "name"];
        string mm = "TRX";
        if(t == "MultiUSRP") {
            auto mp = "mode" in d.obj;
            mm = mp is null ? "TRX" : (mp.type == JSONType.string && ["TX", "RX", "TRX"].canFind(mp.str) ? mp.str : "");
            string[] unread = ["tx-streamers", "rx-streamers"];
            if(mm == "RX") unread ~= ["tx-channels", "tx-subdev"];
            if(mm == "TX") unread ~= ["rx-channels", "rx-subdev"];
            foreach(k; unread) { o.remove(k); extra ~= k; }
        }
        checkObj(d.loc, o, t, extra);

        // mode は TX・RX・TRX のどれか．省くと TRX（multiusrp.cpp:323-329）．mode が不正なら，そちらで出しているので連鎖させない
        if(t == "MultiUSRP" && mm.length) {
            if(mm != "RX" && "tx-channels" !in d.obj)
                err(d.loc ~ ".tx-channels", `required key is missing (needed when mode is "TX" or "TRX". Without "mode", the mode is "TRX"; write "mode": "RX" for a receive-only device).`);
            if(mm != "TX" && "rx-channels" !in d.obj)
                err(d.loc ~ ".rx-channels", `required key is missing (needed when mode is "RX" or "TRX". Without "mode", the mode is "TRX"; write "mode": "TX" for a transmit-only device).`);
        }

        // BladeRF：向きは "tx-freq"・"rx-freq" の有無で決まる（"mode" は無い）．利得は必須（受信は常に手動で，AGC のまま測らない）
        if(t == "BladeRF") {
            const hasTx = ("tx-freq" in d.obj) !is null, hasRx = ("rx-freq" in d.obj) !is null;
            if(!hasTx && !hasRx) err(d.loc, `needs "tx-freq" or "rx-freq" (or both).`);
            foreach(dir; ["tx", "rx"]) {
                const f = dir ~ "-freq", g = dir ~ "-gain";
                if(f in d.obj) {
                    if(g !in d.obj)
                        err(d.loc ~ "." ~ g, format(`required key is missing (needed when "%s" is set; %s).`, f,
                            dir == "tx" ? "the transmit gain must be set explicitly" : "the receive gain is always manual"));
                } else {
                    foreach(k; [g, dir ~ "-bw"])
                        if(k in d.obj) warn(d.loc ~ "." ~ k, format(`is ignored because "%s" is not set.`, f));
                }
            }
            auto sf = "srvfmt" in d.obj;
            if(sf !is null && sf.type == JSONType.string && controllerElemTypes.canFind(sf.str) && sf.str != "ComplexFloat32" && sf.str != "ComplexInt16")
                err(d.loc ~ ".srvfmt", format("BladeRF supports 'ComplexFloat32' and 'ComplexInt16', got '%s'.", sf.str));
        }

        // HackRF：libhackrf へ渡すと未定義動作になる値、0 や空で意味を成さない値を起動前に断る（型が違うものは checkObj が出している）
        if(t == "HackRF") {
            import std.math : isFinite;
            if(auto p = "bufferSize" in d.obj)
                if(isNonNegInt(*p) && numOf(*p) == 0) err(d.loc ~ ".bufferSize", "must be 1 or more, got 0.");
            if(auto p = "rate" in d.obj)
                if(isNumber(*p) && !(numOf(*p) >= 1 && isFinite(numOf(*p)) && numOf(*p) < 134217728.0))     // hackrf_set_sample_rate の double→uint32 の変換が未定義になる範囲（1 Hz 未満は 1 << (e + 4) の指数が負になる）
                    err(d.loc ~ ".rate", format("must be at least 1 and less than 134217728 (2^27) Hz, got %s.", jsonGot(*p)));
            if(auto p = "bw" in d.obj)
                if(isNumber(*p) && !(numOf(*p) >= 1 && isFinite(numOf(*p)) && numOf(*p) < 4294967296.0))     // uint に切り捨てて libhackrf へ渡すので、1 以上
                    err(d.loc ~ ".bw", format("must be at least 1 and less than 4294967296 Hz, got %s.", jsonGot(*p)));
            if(auto p = "gain" in d.obj)
                if(isNonNegInt(*p) && numOf(*p) > 4294967295.0)
                    err(d.loc ~ ".gain", format("must be at most 4294967295, got %s.", jsonGot(*p)));
            if(auto p = "serial" in d.obj)
                if(p.type == JSONType.string && p.str.length == 0)
                    err(d.loc ~ ".serial", "must not be empty. Write the serial number of the HackRF.");
        }

        // USRP_TX_LoopDRAM は書き下す前の形の決まり：全要素を読み，配列の長さが揃わなければ断る（lowerLoopDRAMToRFNoC が書き下す）
        if(t == "USRP_TX_LoopDRAM") {
            auto a = "tx-streamers" in d.obj;
            if(a !is null && a.type == JSONType.array) foreach(i, e; a.array) {
                if(e.type != JSONType.object) continue;
                const sloc = format("%s.tx-streamers[%s]", d.loc, i);
                auto r = "radio_id" in e.object;
                if(r !is null && r.type != JSONType.array) continue;
                const n = r is null ? 1 : r.array.length;
                foreach(k; ["tx_args", "radio_ch", "replay_id", "replay_ch", "freq", "rate", "gain", "ant", "bw"]) {
                    auto q = k in e.object;
                    if(q is null && k == "tx_args") continue;       // 必須として出している
                    if(q !is null && q.type != JSONType.array) continue;
                    const len = q is null ? 1 : q.array.length;
                    if(len != n)
                        err(sloc ~ "." ~ k, q is null
                            ? format("required key is missing (it needs %s entries, the same number as radio_id).", n)
                            : format("has %s entries, but radio_id has %s.", len, n));
                }
            }
        }
    }
    auto devNames = devByName.keys;
    devNames.sort();

    // 1つのストリーマーのチャネル数は maxStreamerChannels まで（参照された要素だけ．参照されなければ今も壊れずに動く）
    void tooMany(string loc, long n, string what) {
        if(n > maxStreamerChannels)
            err(loc, format("has %s entries, but a streamer can have at most %s channels (%s).", n, maxStreamerChannels, what));
    }
    bool[string] refChecked;
    string[string] hackrfUsedBy;    // HackRF を最初に参照した場所（HackRF のストリーマーは装置ごとに一つ）
    string[string] bladeUsedBy;     // BladeRF の <名前>:TX|RX を最初に参照した場所（同じストリーマーは 1 つのコントローラだけが使える）

    // 参照先の検査．strはストリーマーの指定の全体
    // cdir はコントローラが扱う向き（"TX"，"RX"，型が不明なら ""）．celem はコントローラの要素型（"type" の ":" のあと．省くと ComplexFloat32．不明なら ""）
    void checkStreamer(string sloc, string str, string cdir, string celem) {
        // 装置の型とコントローラの要素型の照合（装置を開いたあとの enforce で，スタックトレースで落ちる前に断る）
        void checkElem(string dev, string devfmt, string hint) {
            if(celem.length && celem != devfmt)
                err(sloc, format(`'%s' handles %s, but this controller handles %s. Write "type": "%s:%s" on the controller%s.`,
                    str, devfmt, celem, cdir == "TX" ? "CyclicTX" : "CyclicRX", devfmt, hint));
        }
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
        case "BladeRF":
            // 番号は 0 だけ（ライブラリの同期ストリームが向きごとに一つ）．その向きを使えるかは tx-freq・rx-freq の有無で決まる
            if(!(rest.length == 2 && (rest[0] == "TX" || rest[0] == "RX") && parseIndex(rest[1]) == 0)) {
                err(sloc, format("'%s' must be '%s:TX:0' or '%s:RX:0' for a BladeRF device.", str, dev, dev));
                return;
            }
            if(cdir.length && cdir != rest[0]) {
                err(sloc, format("'%s' is %s streamer, but this controller is %s and needs %s streamer.", str, aN(rest[0]), cdir == "TX" ? "CyclicTX" : "CyclicRX", aN(cdir)));
                return;
            }
            if((rest[0].toLower ~ "-freq") !in devByName[dev].obj) {
                err(sloc, format(`'%s' is %s streamer, but %s has no "%s-freq".`, str, aN(rest[0]), devByName[dev].loc, rest[0].toLower));
                return;
            }
            {
                // 装置の型は "srvfmt"（省くと ComplexFloat32．不正な値と型の違いは，装置の側で出している）
                auto sf = "srvfmt" in devByName[dev].obj;
                const devfmt = sf is null ? "ComplexFloat32" : (sf.type == JSONType.string ? sf.str : "");
                if(devfmt == "ComplexFloat32" || devfmt == "ComplexInt16")
                    checkElem(dev, devfmt, format(` (or change "srvfmt" of %s)`, devByName[dev].loc));
            }
            // 同じ向きのストリーマーを二つ以上が参照すると，一方の停止が他方の受信状態を止め，作業バッファーも競合する
            const used = dev ~ ":" ~ rest[0];
            if(auto prev = used in bladeUsedBy) {
                err(sloc, format("'%s' is already used by %s; a BladeRF streamer can be used by only one controller.", str, *prev));
                return;
            }
            bladeUsedBy[used] = sloc;
            return;
        default:
            // HackRF：名前のあとは読まれない．向きは mode が決める
            auto hm = "mode" in devByName[dev].obj;
            if(cdir.length && hm !is null && hm.type == JSONType.string && (hm.str == "TX" || hm.str == "RX") && hm.str != cdir)
                err(sloc, format(`'%s' is %s streamer (%s.mode is "%s"), but this controller is %s and needs %s streamer.`, str, aN(hm.str), devByName[dev].loc, hm.str, cdir == "TX" ? "CyclicTX" : "CyclicRX", aN(cdir)));
            // HackRF のサンプルは常に ComplexInt8
            checkElem(dev, "ComplexInt8", "");
            // 一つの装置は一つのストリーマー．二つ以上が参照すると，一方の停止が他方の転送を止める
            if(auto prev = dev in hackrfUsedBy)
                err(sloc, format("'%s' is already used by %s; a HackRF has one streamer and can be used by only one controller.", str, *prev));
            else
                hackrfUsedBy[dev] = sloc;
            return;
        }

        // 向きの食い違い：装置の mode と合わない／コントローラの型と合わない
        const sdir = *ty == "USRP_TX_LoopDRAM" ? "TX" : rest[0];
        auto dm = "mode" in devByName[dev].obj;
        // コントローラの向きの検査を先に行う．これを通れば，コントローラとストリーマーの向きは同じ
        if(cdir.length && cdir != sdir) {
            err(sloc, format("'%s' is %s streamer, but this controller is %s and needs %s streamer.", str, aN(sdir), cdir == "TX" ? "CyclicTX" : "CyclicRX", aN(cdir)));
            return;
        }
        // 装置の mode と逆向きのストリーマーは断る（TRX はどちらも受ける）．送信と受信のチャネルは，mode が使うほうだけ設定される
        if(*ty == "MultiUSRP" && dm !is null && dm.type == JSONType.string && (dm.str == "TX" || dm.str == "RX") && dm.str != sdir) {
            err(sloc, format(`'%s' is %s streamer, but %s.mode is "%s". Set "mode": "TRX" (and configure %s-channels), or use a device whose mode is "%s" or "TRX".`,
                str, aN(sdir), devByName[dev].loc, dm.str, sdir.toLower, sdir));
            return;
        }

        const aloc = devByName[dev].loc ~ "." ~ key;
        auto arr = key in devByName[dev].obj;
        if(arr is null)
            err(sloc, format("'%s' refers to %s[%s], but %s is missing.", str, key, idx, aloc));
        else if(arr.type != JSONType.array) {
            if(*ty == "MultiUSRP")      // 参照されたときにだけ読む型．ほかの型は，デバイスの側で出している
                err(sloc, format("'%s' refers to %s[%s], but %s must be an array, got %s.", str, key, idx, aloc, jsonGot(*arr)));
        }
        else if(idx >= arr.array.length)
            err(sloc, format("'%s' refers to %s[%s], but %s has %s entries%s.", str, key, idx, aloc, arr.array.length,
                arr.array.length ? format(" (valid index: 0 to %s)", arr.array.length - 1) : ""));
        else if(*ty == "MultiUSRP" || *ty == "USRP_TX_LoopDRAM") {
            // 参照されたときにだけ読まれる要素．形と，チャネル数の上限を検査する（UHD_RFNoC は setup が全部読むので検査済み）
            const eloc = format("%s[%s]", aloc, idx);
            if(eloc in refChecked) return;
            refChecked[eloc] = true;
            auto el = arr.array[idx];
            if(el.type != JSONType.object) { err(eloc, "must be an object, got " ~ jsonGot(el) ~ "."); return; }
            if(*ty == "MultiUSRP") {
                checkObj(eloc, el.object, "MultiUSRP.streamer");
                auto c = "channels" in el.object;
                if(c !is null && c.type == JSONType.array) tooMany(eloc ~ ".channels", c.array.length, "the transmit and receive buffers hold up to 32 channels");
            } else {
                auto r = "radio_id" in el.object;
                tooMany(eloc ~ ".radio_id", r is null ? 1 : (r.type == JSONType.array ? r.array.length : 0), "the transmit buffers hold up to 32 channels");
            }
        }
    }

    // controllers
    bool[string] brokenCtrls;
    bool ctrlsUnreadable;
    foreach(c; list("controllers", `Add "controllers": { "<name>": { "type": "CyclicTX", "streamers": ["<device>:TX:0"] } }.`, brokenCtrls, ctrlsUnreadable)) {
        string t;
        string cdir, celem;
        if(typeOk(c, "controller", controllerTypes, quoted(controllerTypes) ~ ", each optionally followed by ':ComplexFloat32', ':ComplexFloat64', ':ComplexInt16' or ':ComplexInt8'", t)) {
            auto tp = t.findSplit(":");
            if(controllerTypes.canFind(tp[0])) {
                cdir = tp[0] == "CyclicTX" ? "TX" : "RX";
                celem = tp[1].length ? (controllerElemTypes.canFind(tp[2]) ? tp[2] : "") : "ComplexFloat32";
                auto o = c.obj.dup;
                // CyclicTX は alignSize を読まない（Q5：黙って無視せず断る）
                if(cdir == "TX" && "alignSize" in o) {
                    err(c.loc ~ ".alignSize", "is only used by CyclicRX and is not applied to CyclicTX. Remove it.");
                    o.remove("alignSize");
                }
                checkObj(c.loc, o, tp[0], ["type", "name", "streamers"]);
            }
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
            if(s.array.length == 0)
                err(c.loc ~ ".streamers", `must not be empty. Add "streamers": ["<device>:TX:0"].`);
            foreach(i, e; s.array) {
                const sloc = format("%s.streamers[%s]", c.loc, i);
                if(e.type != JSONType.string) err(sloc, "must be a string, got " ~ jsonGot(e) ~ ".");
                else checkStreamer(sloc, e.str, cdir, celem);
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
    private string[] errorsOf3(string json) { string[] w; return validateSettingsV3(J(json), w); }

    private string[] warningsOf3(string json) { string[] w; validateSettingsV3(J(json), w); return w; }

    private bool hasErr(string[] e, string part) { return anyWarn(e, part); }

    // 正しい設定に差し替えを入れる．dev，ctrl は "devices"，"controllers" の中身
    private string cfg3(string dev, string ctrl, string tail = `"port": 8888`) {
        return `{ "version": 3, "devices": ` ~ dev ~ `, "controllers": ` ~ ctrl ~ `, ` ~ tail ~ ` }`;
    }

    enum okDev = `{ "U": { "type": "MultiUSRP", "tx-channels": [], "rx-channels": [],
        "tx-streamers": [{ "channels": [0] }, { "channels": [1] }], "rx-streamers": [{ "channels": [0] }] } }`;
    enum hackrfBase = `"serial": "s", "rate": 1e6, "freq": 1e9`;
    enum hackrf = `"mode": "RX", ` ~ hackrfBase;
    enum okCtrl = `{ "TX0": { "type": "CyclicTX", "streamers": ["U:TX:1"] } }`;
}

unittest
{
    assert(errorsOf3(cfg3(okDev, okCtrl)).length == 0);
    // 配列の形
    assert(errorsOf3(cfg3(`[{ "name": "U", "type": "HackRF", ` ~ hackrf ~ ` }]`, `[{ "name": "C", "type": "CyclicRX:ComplexInt8", "streamers": ["U"] }]`)).length == 0);
    // 検査は設定を書き換えない
    auto s = J(cfg3(okDev, okCtrl));
    auto before = JSONValue(s).toString;
    string[] w0;
    validateSettingsV3(s, w0);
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
    assert(hasErr(errorsOf3(cfg3(`{ "A": {} }`, `{}`)), `devices.A.type: required key is missing. Available device types: 'MultiUSRP', 'UHD_RFNoC', 'USRP_TX_LoopDRAM', 'HackRF', 'BladeRF'.`));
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
        string dev = `{ "U": { "type": "` ~ t ~ `", "tx-channels": [], "rx-channels": [], "tx-streamers": [{ "channels": [0] }], "rx-streamers": [{ "channels": [0] }] } }`;
        string c(string s) { return `{ "C": { "type": "` ~ (s.canFind(":RX:") ? "CyclicRX" : "CyclicTX") ~ `", "streamers": ["` ~ s ~ `"] } }`; }
        assert(errorsOf3(cfg3(dev, c("U:TX:0"))).length == 0);
        assert(errorsOf3(cfg3(dev, c("U:RX:0"))).length == 0);
        foreach(bad; ["U", "U:tx:0", "U:TX:a", "U:TX:-1", "U:TX:0:1"])
            assert(hasErr(errorsOf3(cfg3(dev, c(bad))), format("'%s' must be '<device>:TX:<index>' or '<device>:RX:<index>' for a %s device, e.g. 'U:TX:0'.", bad, t)));
        assert(hasErr(errorsOf3(cfg3(dev, c("U:TX:3"))), "'U:TX:3' refers to tx-streamers[3], but devices.U.tx-streamers has 1 entries (valid index: 0 to 0)."));
        assert(hasErr(errorsOf3(cfg3(`{ "U": { "type": "` ~ t ~ `" } }`, c("U:RX:0"))), "but devices.U.rx-streamers is missing."));
        assert(hasErr(errorsOf3(cfg3(`{ "U": { "type": "` ~ t ~ `", "rx-streamers": 1 } }`, c("U:RX:0"))),
            t == "MultiUSRP" ? "devices.U.rx-streamers must be an array, got integer 1." : "devices.U.rx-streamers: must be an array of objects, got integer 1."));
    }

    // USRP_TX_LoopDRAM
    string loop = `{ "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }, { "tx_args": [""] }] } }`;
    string lc(string s) { return `{ "C": { "type": "CyclicTX", "streamers": ["` ~ s ~ `"] } }`; }
    assert(errorsOf3(cfg3(loop, lc("D:1"))).length == 0);
    assert(hasErr(errorsOf3(cfg3(loop, lc("D"))), "'D' must be '<device>:<index>' for a USRP_TX_LoopDRAM device; use 'D:0'."));
    assert(hasErr(errorsOf3(cfg3(loop, lc("D:x"))), "must be '<device>:<index>'"));
    assert(hasErr(errorsOf3(cfg3(loop, lc("D:2"))), "'D:2' refers to tx-streamers[2], but devices.D.tx-streamers has 2 entries (valid index: 0 to 1)."));

    // HackRF は名前のあとを読まない
    assert(errorsOf3(cfg3(`{ "H": { "type": "HackRF", "mode": "TX", ` ~ hackrfBase ~ ` } }`, lc("H:whatever").replace("CyclicTX", "CyclicTX:ComplexInt8"))).length == 0);

    // 配列の形の場所
    assert(hasErr(errorsOf3(cfg3(`[{ "name": "D", "type": "USRP_TX_LoopDRAM", "tx-streamers": [] }]`, `[{ "name": "C", "type": "CyclicTX", "streamers": ["D:0"] }]`)),
        "controllers[0].streamers[0]: 'D:0' refers to tx-streamers[0], but devices[0].tx-streamers has 0 entries."));
}

unittest
{
    // 不備はすべて集める．型の誤りのデバイスを指す参照では，行を増やさない
    auto e = errorsOf3(cfg3(`{ "A": { "type": "Nope" }, "B": { "type": "HackRF", ` ~ hackrf ~ ` } }`,
        `{ "C": { "type": "CyclicRX:ComplexInt8", "streamers": ["A:TX:0", "B", "Z"] } }`, `"port": "x"`));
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
    e = errorsOf3(`{"version":3,"port":8888,"devices":[{"type":"HackRF"},{"name":"U","type":"MultiUSRP","mode":"TX","tx-channels":[],"tx-streamers":[{"channels":[0]}]}],"controllers":{"C":{"type":"CyclicTX","streamers":["U:tx:0"]}}}`);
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
            string[] w, warns;
            convertSettingJSONToV3(s, w);
            auto e = validateSettingsV3(s, warns);
            assert(e.length == 0, f.name ~ ": " ~ e.to!string);
            assert(warns.length == 0, f.name ~ ": " ~ warns.to!string);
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
    string[] warns;
    auto e = validateSettingsV3(dst, warns);
    assert(e.length == 0 && warns.length == 0, e.to!string ~ warns.to!string);
}


// ---- 型ごとのキーの表の unittest（#31 段階2） ----

version(unittest)
{
    // 表ごとの検査用の設定．ELEM の所に，その表のオブジェクトを入れる
    private struct TblCase { string tbl, devs, ctrls, base, loc; }

    private enum hackrfTX = `{ "H": { "type": "HackRF", "mode": "TX", ` ~ hackrfBase ~ ` } }`;
    private enum hackrfRX = `{ "H": { "type": "HackRF", "mode": "RX", ` ~ hackrfBase ~ ` } }`;

    private TblCase[] tblCases() {
        const noCtrl = `{}`;
        return [
            TblCase("MultiUSRP", `{ "U": ELEM }`, noCtrl, `{ "type": "MultiUSRP", "mode": "TRX", "tx-channels": [], "rx-channels": [] }`, "devices.U"),
            TblCase("MultiUSRP.chan", `{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [ELEM] } }`, noCtrl, `{ "for-channels": [0], "rate": 1e6, "freq": 1e9 }`, "devices.U.tx-channels[0]"),
            TblCase("MultiUSRP.streamer", `{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "tx-streamers": [ELEM] } }`, `{ "C": { "type": "CyclicTX", "streamers": ["U:TX:0"] } }`, `{ "channels": [0] }`, "devices.U.tx-streamers[0]"),
            TblCase("UHD_RFNoC", `{ "R": ELEM }`, noCtrl, `{ "type": "UHD_RFNoC" }`, "devices.R"),
            TblCase("RFNoC.tx", `{ "R": { "type": "UHD_RFNoC", "tx-streamers": [ELEM] } }`, noCtrl, `{}`, "devices.R.tx-streamers[0]"),
            TblCase("RFNoC.rx", `{ "R": { "type": "UHD_RFNoC", "rx-streamers": [ELEM] } }`, noCtrl, `{}`, "devices.R.rx-streamers[0]"),
            TblCase("RFNoC.radio", `{ "R": { "type": "UHD_RFNoC", "radios": [ELEM] } }`, noCtrl, `{}`, "devices.R.radios[0]"),
            TblCase("USRP_TX_LoopDRAM", `{ "D": ELEM }`, noCtrl, `{ "type": "USRP_TX_LoopDRAM" }`, "devices.D"),
            TblCase("LoopDRAM.streamer", `{ "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [ELEM] } }`, noCtrl, `{ "tx_args": [""] }`, "devices.D.tx-streamers[0]"),
            TblCase("HackRF", `{ "H": ELEM }`, noCtrl, `{ "type": "HackRF", "mode": "RX", ` ~ hackrfBase ~ ` }`, "devices.H"),
            TblCase("BladeRF", `{ "B": ELEM }`, noCtrl, `{ "type": "BladeRF", "rate": 10e6, "rx-freq": 2.45e9, "rx-gain": 30 }`, "devices.B"),
            TblCase("CyclicTX", hackrfTX, `{ "C": ELEM }`, `{ "type": "CyclicTX:ComplexInt8", "streamers": ["H"] }`, "controllers.C"),
            TblCase("CyclicRX", hackrfRX, `{ "C": ELEM }`, `{ "type": "CyclicRX:ComplexInt8", "streamers": ["H"] }`, "controllers.C"),
        ];
    }

    private string tblConfig(TblCase t, JSONValue[string] elem) {
        const e = JSONValue(elem).toString;
        return cfg3(t.devs.replace("ELEM", e), t.ctrls.replace("ELEM", e));
    }
}

// 表の 1 キーにつき，型違いの例を 1 件（表を回して作る）．必須キーは，欠落の例も 1 件
unittest
{
    JSONValue bad(Kind k) {
        final switch(k) {
        case Kind.str:       return JSONValue(5);
        case Kind.num:
        case Kind.nonNegNum: return JSONValue("1e6");
        case Kind.nonNegInt: return JSONValue("1");
        case Kind.boolean:   return JSONValue(1);
        case Kind.strArr:    return JSONValue(5);
        case Kind.uintArr:   return JSONValue("x");
        case Kind.numArr:    return JSONValue("x");
        case Kind.flag:      return JSONValue(null);
        case Kind.choice:    return JSONValue(5);
        case Kind.objArr:    return JSONValue(5);
        }
    }

    size_t checked = 0;
    foreach(t; tblCases()) {
        // 土台の設定は，エラーも警告も無い
        string[] w;
        auto base = parseJSON(t.base).object;
        auto e0 = validateSettingsV3(J(tblConfig(t, base)), w);
        assert(e0.length == 0 && w.length == 0, t.tbl ~ ": " ~ e0.to!string ~ w.to!string);

        foreach(sp; specsOf(t.tbl)) {
            const kloc = t.loc ~ "." ~ sp.key;
            // MultiUSRP のストリーマーは，参照されたときにだけ検査する（MultiUSRP.streamer の表で確かめる）
            if(sp.kind != Kind.flag && !(t.tbl == "MultiUSRP" && sp.key.endsWith("-streamers"))) {
                auto o = base.dup;
                o[sp.key] = bad(sp.kind);
                auto e = errorsOf3(tblConfig(t, o));
                assert(hasErr(e, kloc ~ ": "), kloc ~ " (" ~ t.tbl ~ "): " ~ e.to!string);
                ++checked;
            }
            if(sp.required) {
                auto o = base.dup;
                o.remove(sp.key);
                auto e = errorsOf3(tblConfig(t, o));
                assert(hasErr(e, kloc ~ ": required key is missing."), kloc ~ " (" ~ t.tbl ~ "): " ~ e.to!string);
            }
        }
        // 表に無いキーは警告で，エラーにはならない
        auto o = base.dup;
        o["zzz_unknown"] = JSONValue(1);
        assert(errorsOf3(tblConfig(t, o)).length == 0);
        assert(hasErr(warningsOf3(tblConfig(t, o)), t.loc ~ ": unknown key 'zzz_unknown' is ignored."), t.tbl);
    }
    assert(checked >= 60, checked.to!string);
}

// 直し方の文面
unittest
{
    string dev(string chan) { return `{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [ ` ~ chan ~ ` ] } }`; }
    enum ok = `"for-channels": [0], "rate": 1e6, "freq": 1e9`;
    auto e = errorsOf3(cfg3(dev(`{ "for-channels": [0], "rate": 1e6, "freq": "2.4e9" }`), `{}`));
    assert(hasErr(e, `devices.U.tx-channels[0].freq: must be a number, got string "2.4e9". Write it without quotes: 2.4e9.`), e.to!string);
    e = errorsOf3(cfg3(dev(`{ "for-channels": 0, "rate": 1e6, "freq": 1e9 }`), `{}`));
    assert(hasErr(e, `devices.U.tx-channels[0].for-channels: must be an array of non-negative integers, got integer 0. Write [0].`), e.to!string);
    e = errorsOf3(cfg3(dev(`{ "for-channels": [0, -1, 2], "rate": 1e6, "freq": 1e9 }`), `{}`));
    assert(hasErr(e, `for-channels: must be an array of non-negative integers; element [1] is integer -1.`), e.to!string);
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "clockref": "external" } }`, `{}`));
    assert(hasErr(e, `devices.U.clockref: must be an array of strings, got string "external". Write ["external"].`), e.to!string);
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "args": 5 } }`, `{}`));
    assert(hasErr(e, `devices.U.args: must be a string, got integer 5.`), e.to!string);
    // 負の rate と freq は，C++ が断る
    e = errorsOf3(cfg3(dev(`{ "for-channels": [0], "rate": -1, "freq": -2.0 }`), `{}`));
    assert(hasErr(e, `tx-channels[0].rate: must not be negative, got integer -1.`) && hasErr(e, `tx-channels[0].freq: must not be negative, got number -2`), e.to!string);
    assert(errorsOf3(cfg3(dev(`{ ` ~ ok ~ `, "rate": 0 }`), `{}`)).length == 0);
    // srvfmt，devfmt
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "tx-streamers": [{ "channels": [0], "srvfmt": "fc32", "devfmt": "ComplexInt16" }] } }`, `{ "C": { "type": "CyclicTX", "streamers": ["U:TX:0"] } }`));
    assert(e.length == 1 && hasErr(e, `devices.U.tx-streamers[0].srvfmt: unknown format 'fc32'. Use one of 'ComplexFloat32', 'ComplexFloat64', 'ComplexInt16', 'ComplexInt8'.`), e.to!string);
    // RFNoC のストリーマーの type
    e = errorsOf3(cfg3(`{ "R": { "type": "UHD_RFNoC", "tx-streamers": [{ "type": "Replay" }, { "type": "replay" }, {}] } }`, `{}`));
    assert(e.length == 1 && hasErr(e, `devices.R.tx-streamers[0].type: unknown streamer type 'Replay'. Did you mean 'replay'? Use one of 'default', 'replay'.`), e.to!string);
    // alignSize は非負の整数．0 は今までどおり許す（4096 になる）
    string rx(string extra) { return cfg3(hackrfRX, `{ "C": { "type": "CyclicRX:ComplexInt8", "streamers": ["H"], ` ~ extra ~ ` } }`); }
    assert(errorsOf3(rx(`"alignSize": 0`)).length == 0 && errorsOf3(rx(`"alignSize": 8192`)).length == 0);
    assert(hasErr(errorsOf3(rx(`"alignSize": -1`)), `controllers.C.alignSize: must be a non-negative integer, got integer -1.`));
    assert(hasErr(errorsOf3(rx(`"alignSize": 4096.0`)), `controllers.C.alignSize: must be a non-negative integer, got number 4096`));
    assert(hasErr(errorsOf3(rx(`"alignSize": "4096"`)), `Write it without quotes: 4096.`));
    // モードごとの必須
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX" } }`, `{}`));
    assert(e.length == 1 && hasErr(e, `devices.U.tx-channels: required key is missing`), e.to!string);
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP" } }`, `{}`));
    assert(e.length == 2 && hasErr(e, `devices.U.tx-channels: required`) && hasErr(e, `devices.U.rx-channels: required`), e.to!string);
    assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "RX", "rx-channels": [] } }`, `{}`)).length == 0);
}

// Q5：今まで別の値として動いていた 4 つは，断る
unittest
{
    foreach(m; [`"tx"`, `"Both"`, `5`]) {
        auto e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": ` ~ m ~ `, "tx-channels": [], "rx-channels": [] } }`, `{}`));
        assert(e.length == 1 && hasErr(e, "devices.U.mode: "), m ~ e.to!string);
    }
    assert(hasErr(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "tx", "tx-channels": [] } }`, `{}`)), `devices.U.mode: unknown mode 'tx'. Did you mean 'TX'? Use one of 'TX', 'RX', 'TRX'.`));
    foreach(m; ["TX", "RX", "TRX"])
        assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "` ~ m ~ `", "tx-channels": [], "rx-channels": [] } }`, `{}`)).length == 0);

    auto e = errorsOf3(cfg3(hackrfTX, `{ "C": { "type": "CyclicTX:ComplexInt8", "streamers": ["H"], "alignSize": 4096 } }`));
    assert(e.length == 1 && hasErr(e, "controllers.C.alignSize: is only used by CyclicRX"), e.to!string);
    assert(warningsOf3(cfg3(hackrfTX, `{ "C": { "type": "CyclicTX:ComplexInt8", "streamers": ["H"], "alignSize": 4096 } }`)).length == 0);

    e = errorsOf3(cfg3(hackrfTX, `{ "C": { "type": "CyclicTX", "streamers": [] } }`));
    assert(e.length == 1 && hasErr(e, `controllers.C.streamers: must not be empty.`), e.to!string);

    e = errorsOf3(cfg3(`{ "H": { "type": "HackRF", "mode": "TRX", ` ~ hackrfBase ~ ` } }`, `{}`));
    assert(e.length == 1 && hasErr(e, `devices.H.mode: HackRF has no TRX mode; use "TX" or "RX".`), e.to!string);
    e = errorsOf3(cfg3(`{ "H": { "type": "HackRF", ` ~ hackrfBase ~ ` } }`, `{}`));
    assert(e.length == 1 && hasErr(e, `devices.H.mode: required key is missing. Use 'TX', 'RX'.`), e.to!string);
}

// 未知のキーの警告．"__" で始まるキーはどの階層でも黙って読み飛ばす．"syncmode" も未知のキー
unittest
{
    // コメント
    enum cm = `"__comment": "x"`;
    auto s = `{ ` ~ cm ~ `, "version": 3, "port": 8888,
        "devices": { "U": { ` ~ cm ~ `, "type": "MultiUSRP", "mode": "TX",
            "tx-channels": [{ ` ~ cm ~ `, "for-channels": [0], "rate": 1e6, "freq": 1e9 }],
            "tx-streamers": [{ ` ~ cm ~ `, "channels": [0] }] } },
        "controllers": { "C": { ` ~ cm ~ `, "type": "CyclicTX", "streamers": ["U:TX:0"] } } }`;
    assert(errorsOf3(s).length == 0);
    assert(warningsOf3(s).length == 0, warningsOf3(s).to!string);

    // syncmode は特別扱いしない
    auto w = warningsOf3(cfg3(hackrfTX, `{ "TX0": { "type": "CyclicTX:ComplexInt8", "streamers": ["H"], "syncmode": "x" } }`));
    assert(w.length == 1 && w[0].startsWith("[EzSDR] WARNING: controllers.TX0: unknown key 'syncmode' is ignored. Known keys: "), w.to!string);

    // 近いキーがあれば Did you mean
    w = warningsOf3(cfg3(hackrfRX, `{ "RX0": { "type": "CyclicRX:ComplexInt8", "streamers": ["H"], "alignsize": 4096 } }`));
    assert(w == ["[EzSDR] WARNING: controllers.RX0: unknown key 'alignsize' is ignored. Did you mean 'alignSize'?"], w.to!string);
    w = warningsOf3(cfg3(`{ "H": { "type": "HackRF", "mode": "TX", ` ~ hackrfBase ~ `, "foo": 1 } }`, `{}`));
    assert(w.length == 1 && w[0].startsWith("[EzSDR] WARNING: devices.H: unknown key 'foo' is ignored. Known keys: 'type', 'name', 'mode', 'serial'"), w.to!string);
    // 配列の形の場所
    w = warningsOf3(cfg3(`[{ "name": "H", "type": "HackRF", "mode": "TX", ` ~ hackrfBase ~ `, "serail": 1 }]`, `{}`));
    assert(w.length == 1 && w[0].canFind("devices[0]: unknown key 'serail' is ignored. Did you mean 'serial'?"), w.to!string);

    // 最上位．maxReceiveBytes と CONSTANTS は読まれるので警告しない
    w = warningsOf3(cfg3(`{}`, `{}`, `"port": 8888, "maxReceiveBytes": 1000, "CONSTANTS": {}, "prot": 1`));
    assert(w.length == 1 && w[0].canFind("(top level): unknown key 'prot' is ignored."), w.to!string);
}

// 向きの食い違い，チャネル数の上限，LoopDRAM の配列の長さ
unittest
{
    import std.range : iota;
    // コントローラの型と，ストリーマーの向き
    auto e = errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicRX", "streamers": ["U:TX:0"] } }`));
    assert(e.length == 1 && hasErr(e, `controllers.C.streamers[0]: 'U:TX:0' is a TX streamer, but this controller is CyclicRX and needs an RX streamer.`), e.to!string);
    e = errorsOf3(cfg3(hackrfRX, `{ "C": { "type": "CyclicTX:ComplexInt8", "streamers": ["H"] } }`));
    assert(e.length == 1 && hasErr(e, `'H' is an RX streamer (devices.H.mode is "RX"), but this controller is CyclicTX`), e.to!string);
    // 装置の mode と，ストリーマーの向き
    // 装置の mode と逆向きのストリーマーは断る（Q5 の 5 件目）．TRX はどちらも受ける
    auto modeMismatch = cfg3(`{ "U": { "type": "MultiUSRP", "mode": "RX", "rx-channels": [], "tx-streamers": [{ "channels": [0] }] } }`, `{ "TX0": { "type": "CyclicTX", "streamers": ["U:TX:0"] } }`);
    e = errorsOf3(modeMismatch);
    assert(e.length == 1 && e[0] == `controllers.TX0.streamers[0]: 'U:TX:0' is a TX streamer, but devices.U.mode is "RX". Set "mode": "TRX" (and configure tx-channels), or use a device whose mode is "TX" or "TRX".`, e.to!string);
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "rx-streamers": [{ "channels": [0] }] } }`, `{ "C": { "type": "CyclicRX", "streamers": ["U:RX:0"] } }`));
    assert(e.length == 1 && hasErr(e, `'U:RX:0' is an RX streamer, but devices.U.mode is "TX". Set "mode": "TRX" (and configure rx-channels), or use a device whose mode is "RX" or "TRX".`), e.to!string);
    // コントローラの向きも合っていないときは，コントローラの向きのエラーだけが出る
    e = errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "RX", "rx-channels": [], "tx-streamers": [{ "channels": [0] }] } }`, `{ "C": { "type": "CyclicRX", "streamers": ["U:TX:0"] } }`));
    assert(e.length == 1 && hasErr(e, `'U:TX:0' is a TX streamer, but this controller is CyclicRX and needs an RX streamer.`), e.to!string);
    foreach(m; [`"mode": "TRX", `, ``])
        assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", ` ~ m ~ `"tx-channels": [], "rx-channels": [], "tx-streamers": [{ "channels": [0] }], "rx-streamers": [{ "channels": [0] }] } }`,
            `{ "A": { "type": "CyclicTX", "streamers": ["U:TX:0"] }, "B": { "type": "CyclicRX", "streamers": ["U:RX:0"] } }`)).length == 0);
    // LoopDRAM は送信だけ
    e = errorsOf3(cfg3(`{ "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }] } }`, `{ "C": { "type": "CyclicRX", "streamers": ["D:0"] } }`));
    assert(e.length == 1 && hasErr(e, `'D:0' is a TX streamer, but this controller is CyclicRX`), e.to!string);

    // チャネル数：MultiUSRP
    string chans(size_t n) { return JSONValue(iota(n).map!(i => JSONValue(i)).array).toString; }
    string mu(size_t n) { return `{ "U": { "type": "MultiUSRP", "mode": "RX", "rx-channels": [], "rx-streamers": [{ "channels": ` ~ chans(n) ~ ` }] } }`; }
    enum refRX = `{ "C": { "type": "CyclicRX", "streamers": ["U:RX:0"] } }`;
    assert(errorsOf3(cfg3(mu(32), refRX)).length == 0);
    assert(errorsOf3(cfg3(mu(33), `{}`)).length == 0);       // 参照されない要素は，今も壊れずに動く
    e = errorsOf3(cfg3(mu(33), refRX));
    assert(e.length == 1 && hasErr(e, `devices.U.rx-streamers[0].channels: has 33 entries, but a streamer can have at most 32 channels`), e.to!string);
    // LoopDRAM は radio_id の長さ．ほかの配列は同じ長さでなければならない
    string ld(size_t n) {
        const args = JSONValue(iota(n).map!(i => JSONValue("")).array).toString;
        return `{ "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "radio_id": ` ~ chans(n) ~ `, "tx_args": ` ~ args ~ ` }] } }`;
    }
    assert(!hasErr(errorsOf3(cfg3(ld(32), `{ "C": { "type": "CyclicTX", "streamers": ["D:0"] } }`)), "at most 32 channels"));
    assert(!hasErr(errorsOf3(cfg3(ld(33), `{}`)), "at most 32 channels"));      // 参照されない要素は数えない
    e = errorsOf3(cfg3(ld(33), `{ "C": { "type": "CyclicTX", "streamers": ["D:0"] } }`));
    assert(hasErr(e, `devices.D.tx-streamers[0].radio_id: has 33 entries, but a streamer can have at most 32 channels`), e.to!string);
    assert(hasErr(e, `tx-streamers[0].radio_ch: required key is missing (it needs 33 entries, the same number as radio_id).`), e.to!string);
    e = errorsOf3(cfg3(`{ "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "radio_id": [0, 1], "tx_args": ["", ""], "freq": [1e9], "radio_ch": [0, 0], "replay_id": [0, 0], "replay_ch": [0, 1], "rate": [1e6, 1e6], "gain": [0, 0], "ant": ["", ""], "bw": [0, 0] }] } }`, `{}`));
    assert(e.length == 1 && hasErr(e, `tx-streamers[0].freq: has 1 entries, but radio_id has 2.`), e.to!string);
}

// 参照されたときにだけ読まれるストリーマーの要素は，参照されなければ検査しない（今動いている設定を断らない）
unittest
{
    string dev(string second) { return `{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [],
        "tx-streamers": [{ "channels": [0] }, ` ~ second ~ `] } }`; }
    string ref0 = `{ "C": { "type": "CyclicTX", "streamers": ["U:TX:0"] } }`;
    string ref1 = `{ "C": { "type": "CyclicTX", "streamers": ["U:TX:1"] } }`;
    foreach(second; [`{}`, `{ "channels": "0", "srvfmt": "fc32", "foo": 1 }`, `5`])
        assert(errorsOf3(cfg3(dev(second), ref0)).length == 0 && warningsOf3(cfg3(dev(second), ref0)).length == 0, second);
    auto e = errorsOf3(cfg3(dev(`{}`), ref1));
    assert(e.length == 1 && hasErr(e, "devices.U.tx-streamers[1].channels: required key is missing."), e.to!string);
    e = errorsOf3(cfg3(dev(`5`), ref1));
    assert(e.length == 1 && hasErr(e, "devices.U.tx-streamers[1]: must be an object, got integer 5."), e.to!string);
    // 2 つのコントローラが同じ要素を参照しても，行は 1 つ
    e = errorsOf3(cfg3(dev(`{}`), `{ "A": { "type": "CyclicTX", "streamers": ["U:TX:1"] }, "B": { "type": "CyclicTX", "streamers": ["U:TX:1"] } }`));
    assert(e.length == 1, e.to!string);
    // 使われないほうの channels は，mode が使わなければ読まれない
    assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "RX", "rx-channels": [], "tx-channels": 5 } }`, `{}`)).length == 0);
}

// 定数の展開に場所が付く
unittest
{
    void expect(string json, string part) {
        try parseSettingFile(J(json));
        catch(ConfigError ex) { assert(ex.msg.canFind(part), ex.msg); return; }
        assert(false, "no exception: " ~ json);
    }
    expect(`{ "devices": { "H": { "mode": "!FOO" } } }`, `devices.H.mode: undefined constant 'FOO' (not in "CONSTANTS").`);
    expect(`{ "devices": [ { "a": ["x", "!FOO"] } ] }`, `devices[0].a[1]: undefined constant 'FOO'`);
    expect(`{ "CONSTANTS": { "A": 1 }, "devices": { "H": { "rate": "!COMPUTE(A * FOO)" } } }`, `devices.H.rate: undefined constant 'FOO' in the expression`);
    expect(`{ "CONSTANTS": 5 }`, `CONSTANTS: must be an object, got integer 5.`);
}


// レビューの指摘の直し
unittest
{
    // !COMPUTE の結果（実数）で書いたチャネル番号は，C++ が受けるので断らない
    auto s = `{ "version": 3, "port": 8888, "CONSTANTS": { "CH": "!COMPUTE(0+1)" },
        "devices": {
            "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [{ "for-channels": ["!CH"], "rate": 1e6, "freq": 1e9 }],
                   "tx-streamers": [{ "channels": ["!CH", 0] }] },
            "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "radio_id": ["!CH"], "radio_ch": ["!CH"], "replay_id": ["!CH"], "replay_ch": ["!CH"], "tx_args": [""] }] } },
        "controllers": { "A": { "type": "CyclicTX", "streamers": ["U:TX:0"] }, "B": { "type": "CyclicTX", "streamers": ["D:0"] } } }`;
    auto expanded = parseSettingFile(J(s));
    assert(expanded["devices"]["U"]["tx-streamers"][0]["channels"][0].type == JSONType.float_);
    string[] w;
    auto e = validateSettingsV3(expanded, w);
    assert(e.length == 0 && w.length == 0, e.to!string ~ w.to!string);
    // 小数と負の数は断る．gain などの D が読む整数は，実数を断るまま
    assert(hasErr(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [{ "for-channels": [0.5], "rate": 1e6, "freq": 1e9 }] } }`, `{}`)), "for-channels: must be an array of non-negative integers; element [0] is number 0.5."));
    assert(hasErr(errorsOf3(cfg3(`{ "H": { "type": "HackRF", "gain": 30.0, ` ~ hackrf ~ ` } }`, `{}`)), "devices.H.gain: must be a non-negative integer"));

    // MultiUSRP の subdev は，mode が使わない向きは読まれない
    assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "RX", "rx-channels": [], "tx-subdev": 5 } }`, `{}`)).length == 0);
    assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "rx-subdev": 5 } }`, `{}`)).length == 0);
    assert(errorsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "tx-subdev": 5 } }`, `{}`)).length == 1);

    // "__" のキーは，連想配列の形の devices・controllers の直下でも読み飛ばす
    auto c = cfg3(`{ "__comment": "x", "H": { "type": "HackRF", "mode": "TX", ` ~ hackrfBase ~ ` } }`, `{ "__c": 1, "C": { "type": "CyclicTX:ComplexInt8", "streamers": ["H"] } }`);
    assert(errorsOf3(c).length == 0 && warningsOf3(c).length == 0);
    auto devs = getListOrAAFromJSON(J(c)["devices"]);
    assert(devs.length == 1 && devs[0]["name"].str == "H");
    assert(getListOrAAFromJSON(J(c)["controllers"]).length == 1);
    // "__" のキーの値は，定数の展開をしない
    auto kept = parseSettingFile(J(`{ "CONSTANTS": { "A": 1 }, "__note": "!Nothing here", "x": { "__n": ["!Nope"], "y": "!A" } }`));
    assert(kept["__note"].str == "!Nothing here" && kept["x"]["__n"][0].str == "!Nope" && kept["x"]["y"].integer == 1);

    // Known keys に同じキーを二度出さない
    auto w2 = warningsOf3(cfg3(`{ "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [], "foo": 1 } }`, `{}`));
    assert(w2.length == 1 && w2[0].count("'tx-streamers'") == 1 && w2[0].count("'type'") == 1, w2.to!string);
}


// USRP_TX_LoopDRAM の書き下し（#27）
unittest
{
    string[] w;
    // 書き下して，事前検査を通ることも確かめる
    JSONValue[string] lower(string json, out string[] names, out string[] warn) {
        auto s = J(json);
        names = lowerLoopDRAMToRFNoC(s, warn);
        string[] cw;
        auto c = s.dup;
        if("port" !in c) c["port"] = 8888;
        auto e = validateSettingsV3(c, cw);
        assert(e.length == 0, e.to!string);
        return s;
    }
    bool same(JSONValue[string] a, string json) { return JSONValue(a) == JSONValue(J(json)); }
    enum chan2 = `"tx_args": ["", ""], "radio_id": [0, 1], "radio_ch": [0, 0], "replay_id": [0, 0], "replay_ch": [0, 1],
                  "rate": [200e6, 200e6], "freq": [0, 0], "gain": [0, 0], "ant": ["", ""], "bw": [200e6, 200e6]`;
    enum chan1(int r, int c) = `"tx_args": [""], "radio_id": [` ~ r.stringof ~ `], "radio_ch": [0], "replay_id": [0], "replay_ch": [` ~ c.stringof
        ~ `], "rate": [200e6], "freq": [0], "gain": [0], "ant": [""], "bw": [200e6]`;
    enum radios = `"radios": [
        { "for": ["0/Radio#0:0"], "tx-args": "", "tx-freq": 0, "tx-rate": 200e6, "tx-gain": 0, "tx-ant": "", "tx-bw": 200e6 },
        { "for": ["0/Radio#1:0"], "tx-args": "", "tx-freq": 0, "tx-rate": 200e6, "tx-gain": 0, "tx-ant": "", "tx-bw": 200e6 }]`;
    enum conns = `"connections": ["0/Replay#0:0 => 0/Radio#0:0", "0/Replay#0:1 => 0/Radio#1:0"]`;
    string[] names, warn;

    // 1, 2. 設定例 2 つ
    auto r = lower(`{ "version": 3, "devices": { "USRP_TX0": { "type": "USRP_TX_LoopDRAM", "args": "addr0=192.168.10.2", "timeref": ["internal"], "clockref": ["internal"],
        "tx-streamers": [{ ` ~ chan2 ~ ` }] } },
        "controllers": { "TX0": { "type": "CyclicTX", "streamers": ["USRP_TX0:0"] } }, "port": 8888 }`, names, warn);
    assert(names == ["USRP_TX0"] && warn.length == 0);
    assert(same(r, `{ "version": 3, "devices": { "USRP_TX0": { "type": "UHD_RFNoC", "args": "addr0=192.168.10.2", "timeref": ["internal"], "clockref": ["internal"], ` ~ conns ~ `, ` ~ radios ~ `,
        "tx-streamers": [{ "type": "replay", "connect_to": ["0/Replay#0:0", "0/Replay#0:1"] }] } },
        "controllers": { "TX0": { "type": "CyclicTX", "streamers": ["USRP_TX0:TX:0"] } }, "port": 8888 }`));
    r = lower(`{ "version": 3, "devices": { "USRP_TX0": { "type": "USRP_TX_LoopDRAM", "args": "addr0=192.168.10.2", "timeref": ["internal"], "clockref": ["internal"],
        "tx-streamers": [{ ` ~ chan1!(0, 0) ~ ` }, { ` ~ chan1!(1, 1) ~ ` }] } },
        "controllers": { "TX0": { "type": "CyclicTX", "streamers": ["USRP_TX0:0"] }, "TX1": { "type": "CyclicTX", "streamers": ["USRP_TX0:1"] } }, "port": 8888 }`, names, warn);
    assert(warn.length == 0);
    assert(same(r, `{ "version": 3, "devices": { "USRP_TX0": { "type": "UHD_RFNoC", "args": "addr0=192.168.10.2", "timeref": ["internal"], "clockref": ["internal"], ` ~ conns ~ `, ` ~ radios ~ `,
        "tx-streamers": [{ "type": "replay", "connect_to": ["0/Replay#0:0"] }, { "type": "replay", "connect_to": ["0/Replay#0:1"] }] } },
        "controllers": { "TX0": { "type": "CyclicTX", "streamers": ["USRP_TX0:TX:0"] }, "TX1": { "type": "CyclicTX", "streamers": ["USRP_TX0:TX:1"] } }, "port": 8888 }`));

    // 3. 省いたキーの既定．freq が無いので radios は出ず，警告が 1 行
    r = lower(`{ "version": 3, "devices": { "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }] } }, "controllers": {} }`, names, warn);
    assert(same(r, `{ "version": 3, "devices": { "D": { "type": "UHD_RFNoC", "connections": ["0/Replay#0:0 => 0/Radio#0:0"], "radios": [],
        "tx-streamers": [{ "type": "replay", "connect_to": ["0/Replay#0:0"] }] } }, "controllers": {} }`));
    assert(warn.length == 1 && warn[0].canFind("devices.D.tx-streamers[0].freq[0]"), warn.to!string);

    // 4. freq が負のチャネル：その streamer の残りの radios は出ない．次の streamer は出る
    string two(string f0) {
        return `{ "version": 3, "devices": { "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [
            { "tx_args": ["", ""], "radio_id": [0, 1], "freq": ` ~ f0 ~ `, "radio_ch": [0, 0], "replay_id": [0, 0], "replay_ch": [0, 1], "rate": [1e6, 1e6], "gain": [0, 0], "ant": ["", ""], "bw": [1e6, 1e6] }, { "tx_args": [""], "radio_id": [2], "freq": [1e9] }] } }, "controllers": {} }`;
    }
    r = lower(two(`[1e9, -1]`), names, warn);
    assert(r["devices"]["D"]["radios"].array.length == 2 && r["devices"]["D"]["radios"][0]["for"][0].str == "0/Radio#0:0"
        && r["devices"]["D"]["radios"][1]["for"][0].str == "0/Radio#2:0" && warn.length == 1);
    r = lower(two(`[-1, 1e9]`), names, warn);
    assert(r["devices"]["D"]["radios"].array.length == 1 && r["devices"]["D"]["radios"][0]["for"][0].str == "0/Radio#2:0" && warn.length == 1);
    assert(r["devices"]["D"]["connections"].array.length == 3);

    // 5. ストリーマー名．ほかの装置の指定は変わらない
    r = lower(`{ "version": 3, "devices": { "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }, { "tx_args": [""] }] },
        "U": { "type": "MultiUSRP", "mode": "TX", "tx-channels": [{ "for-channels": [0], "rate": 1e6, "freq": 1e9 }], "tx-streamers": [{ "channels": [0] }] },
        "H": { "type": "HackRF", "mode": "TX", "serial": "x", "rate": 1e6, "freq": 1e9 } },
        "controllers": { "A": { "type": "CyclicTX:ComplexInt8", "streamers": ["D:0", "D:1", "D:0:x", "D:01", "U:TX:0", "H"] } } }`, names, warn);
    assert(r["controllers"]["A"]["streamers"].array.map!(x => x.str).array == ["D:TX:0", "D:TX:1", "D:TX:0", "D:TX:1", "U:TX:0", "H"]);
    assert(r["devices"]["U"]["type"].str == "MultiUSRP" && r["devices"]["H"]["type"].str == "HackRF");

    // 6. 配列の形．name が残る
    r = lower(`{ "version": 3, "devices": [{ "name": "D", "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }] }],
        "controllers": [{ "name": "C", "type": "CyclicTX", "streamers": ["D:0"] }] }`, names, warn);
    assert(names == ["D"] && r["devices"][0]["name"].str == "D" && r["devices"][0]["type"].str == "UHD_RFNoC");
    assert(r["controllers"][0]["name"].str == "C" && r["controllers"][0]["streamers"][0].str == "D:TX:0");

    // 7. LoopDRAM が無い設定は変えない
    const plain = `{ "version": 3, "devices": { "H": { "type": "HackRF", "mode": "TX", "serial": "x", "rate": 1e6, "freq": 1e9 } },
        "controllers": { "C": { "type": "CyclicTX:ComplexInt8", "streamers": ["H"] } } }`;
    auto p = J(plain);
    assert(lowerLoopDRAMToRFNoC(p, warn).length == 0 && warn.length == 0 && same(p, plain));

    // 8. 2 台と混在
    r = lower(`{ "version": 3, "devices": { "A": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }] },
        "B": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": [""] }] }, "H": { "type": "HackRF", "mode": "TX", "serial": "x", "rate": 1e6, "freq": 1e9 } },
        "controllers": { "C": { "type": "CyclicTX", "streamers": ["A:0", "B:0"] } } }`, names, warn);
    assert(names == ["A", "B"] && r["devices"]["A"]["type"].str == "UHD_RFNoC" && r["devices"]["B"]["type"].str == "UHD_RFNoC"
        && r["devices"]["H"]["type"].str == "HackRF" && r["controllers"]["C"]["streamers"][1].str == "B:TX:0");

    // 9. replay_id が 2 種類
    r = lower(`{ "version": 3, "devices": { "D": { "type": "USRP_TX_LoopDRAM", "tx-streamers": [{ "tx_args": ["", ""], "radio_id": [0, 1], "radio_ch": [0, 0], "replay_id": [0, 1], "replay_ch": [0, 0], "freq": [0, 0], "rate": [1e6, 1e6], "gain": [0, 0], "ant": ["", ""], "bw": [1e6, 1e6] }] } },
        "controllers": {} }`, names, warn);
    assert(r["devices"]["D"]["tx-streamers"][0]["connect_to"].array.map!(x => x.str).array == ["0/Replay#0:0", "0/Replay#1:0"]);

    // 10. コメントのキー
    r = lower(`{ "version": 3, "devices": { "__c": "x", "D": { "__note": "n", "type": "USRP_TX_LoopDRAM", "tx-streamers": [] } }, "controllers": {} }`, names, warn);
    assert(r["devices"]["D"]["__note"].str == "n" && r["devices"]["__c"].str == "x");

    // 未知のキーは写さない．結果は事前検査を通る
    r = lower(`{ "version": 3, "devices": { "D": { "type": "USRP_TX_LoopDRAM", "rx-streamers": [0], "foo": 1, "tx-streamers": [{ "tx_args": [""] }] } }, "controllers": {} }`, names, warn);
    assert("rx-streamers" !in r["devices"]["D"].object && "foo" !in r["devices"]["D"].object);
}


// BladeRF（bladeRF 2.0 micro）の検査（#37 段階 B1）
unittest
{
    enum rxOnly = `"type": "BladeRF", "rate": 10e6, "rx-freq": 2.45e9, "rx-gain": 30`;
    enum trx = rxOnly ~ `, "tx-freq": 2.45e9, "tx-gain": 30, "serial": "f12c"`;
    string one(string body_) { return `{ "B": { ` ~ body_ ~ ` } }`; }
    string ctrl(string ty, string st) { return `{ "C": { "type": "` ~ ty ~ `", "streamers": ["` ~ st ~ `"] } }`; }

    // 正しい設定：エラーも警告も無い．型の名前は事前検査を通る
    assert(errorsOf3(cfg3(one(rxOnly), ctrl("CyclicRX", "B:RX:0"))).length == 0);
    assert(warningsOf3(cfg3(one(trx), ctrl("CyclicRX:ComplexInt16", "B:RX:0"))).length == 0);
    assert(errorsOf3(cfg3(one(rxOnly ~ `, "srvfmt": "ComplexInt16"`), `{}`)).length == 0);

    // 向きが一つも無い
    assert(hasErr(errorsOf3(cfg3(one(`"type": "BladeRF", "rate": 10e6`), `{}`)), `devices.B: needs "tx-freq" or "rx-freq" (or both).`));

    // 利得は必須（向きがあるとき）
    auto e = errorsOf3(cfg3(one(`"type": "BladeRF", "rate": 10e6, "rx-freq": 2.45e9`), `{}`));
    assert(e.length == 1 && hasErr(e, `devices.B.rx-gain: required key is missing (needed when "rx-freq" is set; the receive gain is always manual).`), e.to!string);
    e = errorsOf3(cfg3(one(`"type": "BladeRF", "rate": 10e6, "tx-freq": 2.45e9`), `{}`));
    assert(e.length == 1 && hasErr(e, `devices.B.tx-gain: required key is missing (needed when "tx-freq" is set; the transmit gain must be set explicitly).`), e.to!string);

    // 向きが無いのに書いた利得・帯域幅は読まれない（警告）
    auto w = warningsOf3(cfg3(one(rxOnly ~ `, "tx-gain": 10, "tx-bw": 1e6`), `{}`));
    assert(anyWarn(w, `devices.B.tx-gain: is ignored because "tx-freq" is not set.`) && anyWarn(w, `devices.B.tx-bw: is ignored because "tx-freq" is not set.`));

    // srvfmt は ComplexFloat32 と ComplexInt16 だけ
    assert(hasErr(errorsOf3(cfg3(one(rxOnly ~ `, "srvfmt": "ComplexInt8"`), `{}`)), `devices.B.srvfmt: BladeRF supports 'ComplexFloat32' and 'ComplexInt16', got 'ComplexInt8'.`));
    assert(hasErr(errorsOf3(cfg3(one(rxOnly ~ `, "srvfmt": "ComplexFloat64"`), `{}`)), `devices.B.srvfmt: BladeRF supports 'ComplexFloat32' and 'ComplexInt16', got 'ComplexFloat64'.`));
    assert(hasErr(errorsOf3(cfg3(one(rxOnly ~ `, "srvfmt": "ComplexInt9"`), `{}`)), `devices.B.srvfmt: unknown format 'ComplexInt9'.`));

    // "mode" は無い（読まれないキーの警告）
    assert(anyWarn(warningsOf3(cfg3(one(rxOnly ~ `, "mode": "RX"`), `{}`)), `devices.B: unknown key 'mode' is ignored.`));

    // ストリーマーの書式・番号・向き
    foreach(bad; ["B", "B:RX", "B:RX:1", "B:XX:0", "B:RX:x", "B:RX:0:1"])
        assert(hasErr(errorsOf3(cfg3(one(trx), ctrl("CyclicRX", bad))), `'` ~ bad ~ `' must be 'B:TX:0' or 'B:RX:0' for a BladeRF device.`), bad);
    assert(hasErr(errorsOf3(cfg3(one(trx), ctrl("CyclicRX", "B:TX:0"))), `'B:TX:0' is a TX streamer, but this controller is CyclicRX and needs an RX streamer.`));
    assert(hasErr(errorsOf3(cfg3(one(trx), ctrl("CyclicTX", "B:RX:0"))), `'B:RX:0' is an RX streamer, but this controller is CyclicTX and needs a TX streamer.`));
    // rx-freq の無い装置の RX ストリーマー
    enum txOnly = `"type": "BladeRF", "rate": 10e6, "tx-freq": 2.45e9, "tx-gain": 30`;
    assert(hasErr(errorsOf3(cfg3(one(txOnly), ctrl("CyclicRX", "B:RX:0"))), `'B:RX:0' is an RX streamer, but devices.B has no "rx-freq".`));

    // 送信（B2）：tx-freq を書いた設定と，その <名前>:TX:0 を参照するコントローラは通る（型は srvfmt に合わせる）
    assert(errorsOf3(cfg3(one(txOnly), `{}`)).length == 0);
    assert(errorsOf3(cfg3(one(txOnly), ctrl("CyclicTX", "B:TX:0"))).length == 0);
    assert(errorsOf3(cfg3(one(trx), ctrl("CyclicTX", "B:TX:0"))).length == 0);
    assert(errorsOf3(cfg3(one(trx ~ `, "srvfmt": "ComplexInt16"`), ctrl("CyclicTX:ComplexInt16", "B:TX:0"))).length == 0);
    assert(errorsOf3(cfg3(one(trx), ctrl("CyclicRX", "B:RX:0"))).length == 0);      // 同じ装置の受信は通る
    // 同じ装置の送信と受信を別のコントローラが使うのは通る（向きごとに別のストリーマー）
    assert(errorsOf3(cfg3(one(trx), `{ "T": { "type": "CyclicTX", "streamers": ["B:TX:0"] }, "R": { "type": "CyclicRX", "streamers": ["B:RX:0"] } }`)).length == 0);

    // 同じ BladeRF の RX を二つのコントローラ，または同じコントローラの二か所が参照する設定は断る
    string two(string st2) {
        return `{ "A": { "type": "CyclicRX", "streamers": ["B:RX:0"] }, "C": { "type": "CyclicRX", "streamers": [` ~ st2 ~ `] } }`;
    }
    auto e2 = errorsOf3(cfg3(one(rxOnly), two(`"B:RX:0"`)));
    assert(e2.length == 1 && hasErr(e2, `controllers.C.streamers[0]: 'B:RX:0' is already used by controllers.A.streamers[0]; a BladeRF streamer can be used by only one controller.`), e2.to!string);
    e2 = errorsOf3(cfg3(one(rxOnly), `{ "A": { "type": "CyclicRX", "streamers": ["B:RX:0", "B:RX:0"] } }`));
    assert(e2.length == 1 && hasErr(e2, `controllers.A.streamers[1]: 'B:RX:0' is already used by controllers.A.streamers[0]`), e2.to!string);
    // 同じ BladeRF の TX を二つのコントローラ，または同じコントローラの二か所が参照する設定も断る
    string twoTx(string st2) {
        return `{ "A": { "type": "CyclicTX", "streamers": ["B:TX:0"] }, "C": { "type": "CyclicTX", "streamers": [` ~ st2 ~ `] } }`;
    }
    e2 = errorsOf3(cfg3(one(trx), twoTx(`"B:TX:0"`)));
    assert(e2.length == 1 && hasErr(e2, `controllers.C.streamers[0]: 'B:TX:0' is already used by controllers.A.streamers[0]; a BladeRF streamer can be used by only one controller.`), e2.to!string);
    e2 = errorsOf3(cfg3(one(trx), `{ "A": { "type": "CyclicTX", "streamers": ["B:TX:0", "B:TX:0"] } }`));
    assert(e2.length == 1 && hasErr(e2, `controllers.A.streamers[1]: 'B:TX:0' is already used by controllers.A.streamers[0]`), e2.to!string);
    // 別の装置の TX は通る
    assert(errorsOf3(cfg3(`{ "B": { ` ~ trx ~ ` }, "D": { ` ~ trx ~ ` } }`, twoTx(`"D:TX:0"`))).length == 0);
    // 別の装置の RX は通る（A は B，C は D）
    assert(errorsOf3(cfg3(`{ "B": { ` ~ rxOnly ~ ` }, "D": { ` ~ rxOnly ~ ` } }`, two(`"D:RX:0"`))).length == 0);
}

// 装置の型とコントローラの要素型の照合（HackRF は ComplexInt8，BladeRF は srvfmt）、HackRF の二重参照、HackRF の値の検査
unittest
{
    enum hrx = `"type": "HackRF", "mode": "RX", "serial": "x", "rate": 10e6, "freq": 2.45e9`;
    string one(string body_) { return `{ "H": { ` ~ body_ ~ ` } }`; }
    string ctrl(string ty, string st) { return `{ "C": { "type": "` ~ ty ~ `", "streamers": ["` ~ st ~ `"] } }`; }

    // HackRF：ComplexInt8 のコントローラだけ通る。直し方を添えて断る
    assert(errorsOf3(cfg3(one(hrx), ctrl("CyclicRX:ComplexInt8", "H:RX:0"))).length == 0);
    auto e = errorsOf3(cfg3(one(hrx), ctrl("CyclicRX", "H")));
    assert(e.length == 1 && hasErr(e, `controllers.C.streamers[0]: 'H' handles ComplexInt8, but this controller handles ComplexFloat32. Write "type": "CyclicRX:ComplexInt8" on the controller.`), e.to!string);
    assert(hasErr(errorsOf3(cfg3(one(hrx), ctrl("CyclicRX:ComplexInt16", "H"))), `handles ComplexInt8, but this controller handles ComplexInt16.`));
    assert(hasErr(errorsOf3(cfg3(one(hrx.replace(`"RX"`, `"TX"`)), ctrl("CyclicTX", "H"))), `Write "type": "CyclicTX:ComplexInt8"`));
    assert(errorsOf3(cfg3(one(hrx.replace(`"RX"`, `"TX"`)), ctrl("CyclicTX:ComplexInt8", "H"))).length == 0);

    // BladeRF：srvfmt（省くと ComplexFloat32）に合わせる
    enum brx = `"type": "BladeRF", "rate": 10e6, "rx-freq": 2.45e9, "rx-gain": 30`;
    assert(errorsOf3(cfg3(one(brx), ctrl("CyclicRX:ComplexFloat32", "H:RX:0"))).length == 0);
    assert(errorsOf3(cfg3(one(brx ~ `, "srvfmt": "ComplexInt16"`), ctrl("CyclicRX:ComplexInt16", "H:RX:0"))).length == 0);
    e = errorsOf3(cfg3(one(brx), ctrl("CyclicRX:ComplexInt16", "H:RX:0")));
    assert(e.length == 1 && hasErr(e, `'H:RX:0' handles ComplexFloat32, but this controller handles ComplexInt16. Write "type": "CyclicRX:ComplexFloat32" on the controller (or change "srvfmt" of devices.H).`), e.to!string);
    assert(hasErr(errorsOf3(cfg3(one(brx ~ `, "srvfmt": "ComplexInt16"`), ctrl("CyclicRX", "H:RX:0"))), `handles ComplexInt16, but this controller handles ComplexFloat32.`));
    // MultiUSRP は照合しない
    assert(errorsOf3(cfg3(okDev, `{ "C": { "type": "CyclicTX:ComplexInt16", "streamers": ["U:TX:0"] } }`)).length == 0);

    // HackRF を二つのコントローラ、または同じコントローラの二か所が参照する設定は断る
    string two(string st2) {
        return `{ "A": { "type": "CyclicRX:ComplexInt8", "streamers": ["H"] }, "C": { "type": "CyclicRX:ComplexInt8", "streamers": [` ~ st2 ~ `] } }`;
    }
    e = errorsOf3(cfg3(one(hrx), two(`"H"`)));
    assert(e.length == 1 && hasErr(e, `controllers.C.streamers[0]: 'H' is already used by controllers.A.streamers[0]; a HackRF has one streamer and can be used by only one controller.`), e.to!string);
    e = errorsOf3(cfg3(one(hrx), `{ "A": { "type": "CyclicRX:ComplexInt8", "streamers": ["H", "H"] } }`));
    assert(e.length == 1 && hasErr(e, `controllers.A.streamers[1]: 'H' is already used by controllers.A.streamers[0]`), e.to!string);
    // 別の HackRF は通る
    assert(errorsOf3(cfg3(`{ "H": { ` ~ hrx ~ ` }, "G": { ` ~ hrx ~ ` } }`, two(`"G"`))).length == 0);

    // 値の検査
    string dev(string extra) { return `{ "H": { ` ~ hrx ~ `, ` ~ extra ~ ` } }`; }
    string devRate(string rate) { return `{ "H": { "type": "HackRF", "mode": "RX", "serial": "x", "rate": ` ~ rate ~ `, "freq": 2.45e9 } }`; }
    assert(errorsOf3(cfg3(dev(`"bufferSize": 1, "bw": 1.75e6, "gain": 16`), `{}`)).length == 0);
    assert(errorsOf3(cfg3(devRate("134217727"), `{}`)).length == 0);
    assert(errorsOf3(cfg3(dev(`"gain": 4294967295`), `{}`)).length == 0);
    assert(hasErr(errorsOf3(cfg3(dev(`"bufferSize": 0`), `{}`)), `devices.H.bufferSize: must be 1 or more, got 0.`));
    foreach(bad; ["0", "0.5", "-1", "134217728", "1e30"])
        assert(hasErr(errorsOf3(cfg3(devRate(bad), `{}`)), `devices.H.rate: must be at least 1 and less than 134217728 (2^27) Hz`), bad);
    foreach(bad; ["0", "0.5", "-1e6", "4294967296", "1e30"])
        assert(hasErr(errorsOf3(cfg3(dev(`"bw": ` ~ bad), `{}`)), `devices.H.bw: must be at least 1 and less than 4294967296 Hz`), bad);
    assert(hasErr(errorsOf3(cfg3(dev(`"gain": 4294967296`), `{}`)), `devices.H.gain: must be at most 4294967295`));
    assert(hasErr(errorsOf3(cfg3(`{ "H": { "type": "HackRF", "mode": "RX", "serial": "", "rate": 10e6, "freq": 2.45e9 } }`, `{}`)), `devices.H.serial: must not be empty.`));
    // 型の誤りは、値の検査を足さない（表の検査の 1 件だけ）
    e = errorsOf3(cfg3(dev(`"bufferSize": "1"`), `{}`));
    assert(e.length == 1 && hasErr(e, `devices.H.bufferSize: must be a non-negative integer`), e.to!string);
}
