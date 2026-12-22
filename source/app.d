//
// Copyright 2010-2012,2014-2015 Ettus Research LLC
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <http://www.gnu.org/licenses/>.
//

// gdb --args ./multiusrp --tx-args="addr0=192.168.10.211,addr1=192.168.10.212" --rx-args="addr0=192.168.10.213,addr1=192.168.10.214" --tx-rate=1e6 --rx-rate=1e6 --tx-freq=2.45e9 --rx-freq=2.45e9 --tx-gain=10 --rx-gain=30 --clockref=external --timeref=external --timesync=true --tx-channels="0,1" --rx-channels="0,1" --port=8888

import std.complex;
import std.math;
import std.stdio;
import std.path;
import std.format;
import std.string;
import std.getopt;
import std.range;
import std.algorithm;
import std.conv;
import std.exception;
import std.meta;
import std.json;

import core.time;
import core.thread;
import core.atomic;
import core.memory;

import core.stdc.stdlib;
import core.atomic;

import tcp_iface;

import msgqueue;
import controller;
import controller.cyclicrx : rxMemoryLimit, parseMaxReceiveBytes;
import device;
import dispatcher;
import multithread;
import scope_guard;
import settingfile;
import stopflag;
import errlog;

import std.experimental.allocator;

import lock_free.rwqueue;


// async-signal-safe なことだけをする（printf や fflush は呼ばない）．表示は通常の経路で一度だけ出す
extern(C) void handleSigint(int sig) nothrow @nogc {
    atomicStore(stop_signal_number, sig);
    atomicStore(stop_signal_called, true);
}


int main(string[] args)
{
    try {
        run(args);
        return 0;
    }
    catch(ConfigError ex) {
        // 設定の不備は，場所と直し方の文面だけを出す（スタックトレースは出さない）
        stderr.writeln(ex.msg.startsWith("[EzSDR]") ? ex.msg : "[EzSDR] Invalid config: " ~ ex.msg);
        return 1;
    }
}


void run(string[] args)
{
    string config_json = null;
    int tcpPort = -1;   // 未指定の印．--port は 1〜65535 だけを受ける
    bool flagRetry = false;
    string[] modifySettings;

    // コマンドライン引数指定されたjsonファイルを読み込む
    auto helpInformation1 = getopt(
        args,
        std.getopt.config.passThrough,
        "config_json|c", "Read settings from a json file. If this argument is not specified, it is read from the standard input.", &config_json,
        "port", "TCP port (1-65535)", (string opt, string val) { tcpPort = parsePortOption(val); },
        "retry", "retry", &flagRetry,
    );

    JSONValue[string] settings;
    string source = config_json ? config_json : "stdin";
    if(config_json) {
        writeln("[EzSDR] Read config json from file: ", config_json);

        import std.file : read;
        settings = parseConfigText(cast(const(char)[])read(config_json), source);
    } else {
        writeln("[EzSDR] Read config json from stdin as follows:");
        settings = parseConfigText(stdin.byLine.join(), source);
    }

    settings = parseSettingFile(settings);
    writeln(settings);
    stdout.flush();

    bool hasUHDException = false;
    bool isUpdatedConfig = false;
    do {
        try {
            string[] warnings;
            const converted = convertSettingJSONToV3(settings, warnings);
            if(converted) {
                writeln("[EzSDR] Converted the v2 config to v3 as follows. Save it to migrate:");
                writeln(JSONValue(settings).toPrettyString(JSONOptions.doNotEscapeSlashes));
                foreach(w; warnings)
                    writeln(w);
                stdout.flush();
            }

            if(tcpPort != -1)
                settings["port"] = tcpPort;

            // 装置を開く前に，設定の不備をすべて集めて断る
            string[] checkWarnings;
            auto errs = validateSettingsV3(settings, checkWarnings);
            foreach(w; checkWarnings)
                writeln(w);
            stdout.flush();
            try parseMaxReceiveBytes(settings);
            catch(ConfigError ex) errs ~= ex.msg.idup;
            throwIfInvalid(errs, source, converted);

            // 検査は利用者が書いた形で行う．通ったあとで，LoopDRAM を同じ意味の UHD_RFNoC に書き下す（#27）
            string[] lowerWarnings;
            const lowered = lowerLoopDRAMToRFNoC(settings, lowerWarnings);
            if(lowered.length) {
                foreach(n; lowered)
                    writefln(`[EzSDR] devices.%s: "USRP_TX_LoopDRAM" now runs on the UHD_RFNoC device. Your config keeps working. Equivalent UHD_RFNoC config (save it to migrate):`, n);
                writeln(JSONValue(settings).toPrettyString(JSONOptions.doNotEscapeSlashes));
                foreach(w; lowerWarnings)
                    writeln(w);
                stdout.flush();
            }

            mainImpl!(Complex!float)(settings);
        }
        catch(RestartWithConfigData ex) {
            settings = parseJSON(ex.configJSON).object;
            isUpdatedConfig = true;
            source = "updated config";
            writeln("Restart with updated config JSON data...");
        }
    } while(isUpdatedConfig || (flagRetry && hasUHDException) );
}


/// 終了の処理で，スレッドの FINISH を待つ期限．MultiUSRP の recv と send が戻るまでの最長（10 秒）より長くとる
enum threadFinishLimit = 15.seconds;


void mainImpl(C)(JSONValue[string] settings)
{
    // コントローラの setup が alignSize の検査に使うので，その前に入れる（#21）
    rxMemoryLimit = parseMaxReceiveBytes(settings);
    writefln("[EzSDR] maxReceiveBytes = %s", rxMemoryLimit);

    LocalRef!(shared(IDevice))[string] devs;
    IController[string] ctrls;

    JSONValue[] deviceList = getListOrAAFromJSON(settings["devices"]);
    JSONValue[] controllerList = getListOrAAFromJSON(settings["controllers"]);

    // 後片付けは装置を開く前に登録する．2 台目の setup が失敗したときも，開いた 1 台目を閉じる
    shared(IDevice)[] keepDevices;   // 後片付けで，スレッドが終わらなかった装置を入れる
    scope(exit) {
        foreach(tag, dev; devs) {
            if(keepDevices.canFind!(d => d is dev.get)) continue;
            (cast()dev.get).destruct();
        }

        devs = null;
    }

    // Deviceの構築
    foreach(JSONValue deviceSettings; deviceList) {
        auto tag = deviceSettings["name"].str;
        writefln("Create and setup the device '%s' with %s", tag, deviceSettings);

        auto newdev = newDevice(deviceSettings["type"].str);
        newdev.construct();

        newdev.setup(tag, deviceSettings.object);
        devs[tag] = cast(shared)newdev;
        std.stdio.stdout.flush();
    }

    // Controllerの構築
    foreach(JSONValue ctrlSettings; controllerList) {
        auto tag = ctrlSettings["name"].str;
        writefln("Create and setup the controller '%s'...", tag);

        auto newctrl = newController(ctrlSettings["type"].str);

        IStreamer[] streamers;
        foreach(JSONValue namejson; ctrlSettings["streamers"].array) {
            string name = namejson.str;
            auto namesplit = name.split(":");
            string devtag = namesplit[0];
            auto streamer = devs[devtag].makeStreamer(namesplit[1 .. $]);
            streamers ~= streamer;
        }

        newctrl.setup(tag, streamers, ctrlSettings.object);
        ctrls[tag] = newctrl;
        std.stdio.stdout.flush();
    }

    {
        import core.stdc.signal;

        // SIGINT と SIGTERM（docker stop）のハンドラを登録
        signal(SIGINT, &handleSigint);
        signal(SIGTERM, &handleSigint);
        writeln("Press Ctrl + C to stop the Ez-SDR server...");
    }


    // 構成は起動したあと変わらないので，GC を止める前に一度だけ作る
    auto describe = makeDescribeBody(deviceList, controllerList, devs, ctrls);

    writeln("START");

    GC.disable();
    scope(exit) {
        GC.enable();
    }

    auto event_dg = delegate(){
        scope(exit) {
            writeln("[eventIOLoop] END");
            atomicStore(stop_signal_called, true);
        }

        try {
            MessageDispatcher dispatcher = new MessageDispatcher(devs, ctrls);
            dispatcher.describeBody = describe;
            // イベントループを始める
            eventIOLoop!C(stop_signal_called, cast(ushort)settings["port"].integer, theAllocator, dispatcher);
        }
        catch(Exception ex){
            writeln(ex);
        }
    };

    foreach(tag, ctrl; ctrls) ctrl.spawnDeviceThreads();
    scope(exit){
        IController[] ctrlList;
        foreach(tag, ctrl; ctrls) ctrlList ~= ctrl;
        writef("Waiting for all device threads to finish...");
        keepDevices = shutdownControllers(ctrlList, threadFinishLimit);
        writeln(" done.");

        // 期限までに終わらなかったスレッドが使っている装置は，破棄しない（使用中の装置を壊さない）
        foreach(d; keepDevices) {
            auto msg = format("device thread did not finish within %s s; device '%s' is not destructed", threadFinishLimit.total!"seconds", d.name);
            errlog.report(errlog.ErrType.DEVICE_ERROR, "shutdown", msg);
            writeln("[EzSDR] ", msg);
        }
        stdout.flush();

        ctrls = null;
    }

    // run TCP/IP loop
    event_dg();
    if(immutable sig = atomicLoad(stop_signal_number))
        writefln("%s received. Stopping the server...", sig == 15 ? "SIGTERM" : "SIGINT");
    writefln("TCP/IP loop has ended.");
    writefln("Waiting for all threads to finish...");
    atomicStore(stop_signal_called, true);
}
