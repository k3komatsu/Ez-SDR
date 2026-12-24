module stopflag;

/// 終了の合図．SIGINT/SIGTERM のハンドラと，TCP スレッドの終了時に立てる．
/// コントローラ（cyclicrx.d）も待ちの途中で見るので，app.d ではなくここに置く
shared bool stop_signal_called = false;

/// 立てたシグナルの番号（0 は，シグナルではなく TCP ループが終わったとき）．ハンドラは旗とこれだけを書く
shared int stop_signal_number = 0;

/// 相手が接続を閉じたか（長い待ちを打ち切るため）．何も読まない．未読のデータがあっても閉じたことが分かる
bool peerClosed(int fd) @nogc nothrow
{
    import core.sys.posix.poll : poll, pollfd, POLLERR, POLLHUP;
    enum short POLLRDHUP = 0x2000;      // Linux．druntime に定義が無い
    auto p = pollfd(fd, POLLRDHUP);
    return poll(&p, 1, 0) > 0 && (p.revents & (POLLRDHUP | POLLHUP | POLLERR)) != 0;
}
