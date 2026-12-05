module stopflag;

/// 終了の合図．SIGINT/SIGTERM のハンドラと，TCP スレッドの終了時に立てる．
/// コントローラ（cyclicrx.d）も待ちの途中で見るので，app.d ではなくここに置く
shared bool stop_signal_called = false;

/// 立てたシグナルの番号（0 は，シグナルではなく TCP ループが終わったとき）．ハンドラは旗とこれだけを書く
shared int stop_signal_number = 0;
