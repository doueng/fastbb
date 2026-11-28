//! The network calls behind java.net and java.net.http (clj/net.clj): name
//! resolution and one HTTP/1.1 exchange on Zig's std.http.Client, TLS with
//! the system CA bundle. Each native is one blocking call; the classes
//! around them (redirects, authenticators, cookies, body handlers) are
//! Clojure. Network memory is the page allocator's, outside the value heap:
//! an I/O path, not a hot one, and every allocation is freed by the call
//! that made it except the client's CA bundle and connection pool.
const std = @import("std");
const value = @import("value.zig");
const err = @import("err.zig");
const coll = @import("coll.zig");
const num = @import("num.zig");
const str = @import("str.zig");
const lib_str = @import("lib_str.zig");
const limits = @import("limits.zig");
const Entry = @import("builtins.zig").Entry;
const Value = value.Value;
const E = err.Error;

const gpa = std.heap.page_allocator;

var client: ?std.http.Client = null;

fn arity(args: []Value, n: usize, name: []const u8) E!void {
    if (args.len != n) return err.throwf(.ArityException, "Wrong number of args ({d}) passed to: fastbb.impl/{s}", .{ args.len, name });
}

fn strArg(v: Value, what: []const u8) E![]const u8 {
    if (!v.is(.string)) return err.throwf(.IllegalArgumentException, "{s} must be a string", .{what});
    return str.bytesOf(v);
}

fn theClient() E!*std.http.Client {
    if (client == null) {
        client = .{ .allocator = gpa };
        // SSL_CERT_FILE names the bundle where the system's is elsewhere.
        if (std.posix.getenv("SSL_CERT_FILE")) |p| {
            client.?.ca_bundle.addCertsFromFilePathAbsolute(gpa, p) catch {};
            if (client.?.ca_bundle.map.count() > 0) client.?.next_https_rescan_certs = false;
        }
    }
    return &client.?;
}

/// A network error as the Java exception HttpClient throws for it.
fn netError(e: anyerror, host: []const u8) E {
    return switch (e) {
        error.ConnectionRefused, error.NetworkUnreachable, error.ConnectionTimedOut, error.HostUnreachable => err.throwf(.ConnectException, "", .{}),
        error.UnknownHostName, error.NameServerFailure, error.TemporaryNameServerFailure, error.HostLacksNetworkAddresses => err.throwf(.ConnectException, "", .{}),
        error.TlsInitializationFailed, error.TlsFailure, error.TlsAlert, error.TlsCertificateNotVerified, error.CertificateBundleLoadFailure => err.throwf(.SSLHandshakeException, "{s}: {s}", .{ host, @errorName(e) }),
        error.UnsupportedUriScheme => err.throwf(.IllegalArgumentException, "invalid URI scheme", .{}),
        error.UriMissingHost => err.throwf(.IllegalArgumentException, "unsupported URI", .{}),
        else => err.throwf(.IOException, "{s}", .{@errorName(e)}),
    };
}

/// (http-send* method url headers body) -> [status version headers body],
/// headers a flat vector of names and values as the server sent them,
/// body a byte[]. headers in are flat too; body is a byte[] or nil. No
/// redirects are followed and nothing is decompressed, as HttpClient does.
fn httpSend(args: []Value) E!Value {
    try arity(args, 4, "http-send*");
    const method_name = try strArg(args[0], "method");
    const url = try strArg(args[1], "url");
    const method = std.meta.stringToEnum(std.http.Method, method_name) orelse
        return err.throwf(.IllegalArgumentException, "invalid method: {s}", .{method_name});
    const uri = std.Uri.parse(url) catch return err.throwf(.IllegalArgumentException, "invalid URI: {s}", .{url});
    var host_buf: [std.Uri.host_name_max]u8 = undefined;
    const host = uri.getHost(&host_buf) catch "";

    var hdrs: [limits.http_headers_max]std.http.Header = undefined;
    var nh: usize = 0;
    var user_agent: std.http.Client.Request.Headers.Value = .{ .override = "Java-http-client/25.0.4" };
    var content_type: std.http.Client.Request.Headers.Value = .omit;
    var authorization: std.http.Client.Request.Headers.Value = .default;
    if (args[2] != .nil) {
        if (!args[2].is(.vector)) return err.throwf(.IllegalArgumentException, "headers must be a vector", .{});
        const len = coll.vecCount(args[2]);
        var i: u32 = 0;
        while (i + 1 < len) : (i += 2) {
            const n = try strArg(coll.vecNth(args[2], i), "header name");
            const v = try strArg(coll.vecNth(args[2], i + 1), "header value");
            if (std.ascii.eqlIgnoreCase(n, "user-agent")) {
                user_agent = .{ .override = v };
            } else if (std.ascii.eqlIgnoreCase(n, "content-type")) {
                content_type = .{ .override = v };
            } else if (std.ascii.eqlIgnoreCase(n, "authorization")) {
                authorization = .{ .override = v };
            } else {
                if (nh == hdrs.len) return err.throwf(.IllegalArgumentException, "too many headers (limits.http_headers_max)", .{});
                hdrs[nh] = .{ .name = n, .value = v };
                nh += 1;
            }
        }
    }
    // A method that carries a body sends an empty one rather than none.
    const body: ?[]const u8 = if (args[3] != .nil) try lib_str.bytesArg(args[3]) else if (method.requestHasBody()) "" else null;

    const c = try theClient();
    const conn = try connect(c, uri, host);
    var req = c.request(method, uri, .{
        .connection = conn,
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{
            .user_agent = user_agent,
            .accept_encoding = .omit,
            .content_type = content_type,
            .authorization = authorization,
        },
        .extra_headers = hdrs[0..nh],
    }) catch |e| return netError(e, host);
    defer req.deinit();
    // Nothing is decompressed, and no Accept-Encoding is sent of our own, as
    // HttpClient sends none; a response in any encoding the script asked
    // for comes back as its bytes, with its Content-Encoding, as Java's
    // does (babashka.http-client asks for gzip and inflates it itself).
    req.accept_encoding = @splat(true);

    if (body) |b| {
        req.transfer_encoding = .{ .content_length = b.len };
        var bw = req.sendBodyUnflushed(&.{}) catch |e| return netError(e, host);
        bw.writer.writeAll(b) catch |e| return netError(e, host);
        bw.end() catch |e| return netError(e, host);
        req.connection.?.flush() catch |e| return netError(e, host);
    } else {
        req.sendBodiless() catch |e| return netError(e, host);
    }

    var response = req.receiveHead(&.{}) catch |e| return netError(e, host);
    // The head's bytes die when the body is read: copy the headers first.
    var hv = coll.empty_vector;
    var it = response.head.iterateHeaders();
    var count: u32 = 0;
    while (it.next()) |h| : (count += 1) {
        if (count == limits.http_headers_max) break;
        hv = try coll.vecConj(hv, try str.fromBytes(h.name));
        hv = try coll.vecConj(hv, try str.fromBytes(h.value));
    }
    const status: i64 = @intFromEnum(response.head.status);
    const version: []const u8 = switch (response.head.version) {
        .@"HTTP/1.0" => "HTTP_1_0",
        .@"HTTP/1.1" => "HTTP_1_1",
    };

    var transfer: [64]u8 = undefined;
    const rd = response.reader(&transfer);
    const bytes = rd.allocRemaining(gpa, .limited(limits.http_body_max)) catch |e| switch (e) {
        error.ReadFailed => return netError(response.bodyErr() orelse error.ReadFailed, host),
        error.StreamTooLong => return err.throwf(.IOException, "response body over limits.http_body_max", .{}),
        else => return netError(e, host),
    };
    defer gpa.free(bytes);
    return coll.vectorFrom(&.{ try num.makeLong(status), try str.fromBytes(version), hv, try lib_str.byteArray(bytes) });
}

/// A connection to uri's host: IPv4 first, as Java prefers, since a host's
/// IPv6 address may be unreachable and a blocking connect to it hangs. TLS
/// verifies the certificate against the host name, not the address.
fn connect(c: *std.http.Client, uri: std.Uri, host: []const u8) E!*std.http.Client.Connection {
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return netError(error.UnsupportedUriScheme, host);
    const port: u16 = uri.port orelse switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
    if (host.len == 0) return netError(error.UriMissingHost, host);
    if (protocol == .tls and c.next_https_rescan_certs) {
        c.ca_bundle.rescan(gpa) catch return netError(error.CertificateBundleLoadFailure, host);
        c.next_https_rescan_certs = false;
    }
    const list = std.net.getAddressList(gpa, host, port) catch |e| return netError(e, host);
    defer list.deinit();
    var pick: ?std.net.Address = null;
    for (list.addrs) |a| if (a.any.family == std.posix.AF.INET) {
        pick = a;
        break;
    };
    if (pick == null and list.addrs.len > 0) pick = list.addrs[0];
    const addr = pick orelse return netError(error.HostLacksNetworkAddresses, host);
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    addr.format(&w) catch return netError(error.HostLacksNetworkAddresses, host);
    var ip = w.buffered();
    if (std.mem.lastIndexOfScalar(u8, ip, ':')) |i| ip = ip[0..i];
    if (ip.len > 1 and ip[0] == '[') ip = ip[1 .. ip.len - 1];
    return c.connectTcpOptions(.{ .host = ip, .port = port, .protocol = protocol, .proxied_host = host, .proxied_port = port }) catch |e| netError(e, host);
}

/// (net-resolve* host) -> the host's addresses as strings, IPv4 first, or
/// UnknownHostException.
fn resolve(args: []Value) E!Value {
    try arity(args, 1, "net-resolve*");
    const host = try strArg(args[0], "host");
    const list = std.net.getAddressList(gpa, host, 0) catch
        return err.throwf(.UnknownHostException, "{s}: Name or service not known", .{host});
    defer list.deinit();
    var out = coll.empty_vector;
    inline for (.{ std.posix.AF.INET, std.posix.AF.INET6 }) |fam| {
        for (list.addrs) |a| {
            if (a.any.family != fam) continue;
            var buf: [64]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            a.format(&w) catch continue;
            var s = w.buffered();
            // Address.format writes the port; strip it, and IPv6's brackets.
            if (std.mem.lastIndexOfScalar(u8, s, ':')) |i| s = s[0..i];
            if (s.len > 1 and s[0] == '[') s = s[1 .. s.len - 1];
            out = try coll.vecConj(out, try str.fromBytes(s));
        }
    }
    return out;
}

/// (net-hostname*) -> this machine's name, from uname.
fn hostname(args: []Value) E!Value {
    try arity(args, 0, "net-hostname*");
    const u = std.posix.uname();
    return str.fromBytes(std.mem.sliceTo(&u.nodename, 0));
}

// ---------------------------------------------------------------- sockets
// java.net.Socket and ServerSocket, and the channels over them (clj/net.clj):
// a socket is its descriptor, a long.

const posix = std.posix;

fn fdArg(v: Value) E!posix.fd_t {
    const n = try num.toLong(v);
    if (n < 0 or n > std.math.maxInt(i32)) return err.throwf(.SocketException, "Socket is closed", .{});
    return @intCast(n);
}

fn msArg(v: Value) E!i32 {
    const n = try num.toLong(v);
    return if (n <= 0) -1 else @intCast(@min(n, std.math.maxInt(i32)));
}

/// Waits for fd to be ready for events; false on timeout (ms < 0 waits).
fn waitFd(fd: posix.fd_t, events: i16, ms: i32) E!bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const n = posix.poll(&fds, ms) catch return err.throwf(.SocketException, "poll failed", .{});
    return n > 0;
}

/// (sock-connect* host port timeout-ms) -> a connected descriptor, IPv4
/// first; ConnectException when refused, SocketTimeoutException past the
/// timeout (0 waits as long as the system does).
fn sockConnect(args: []Value) E!Value {
    try arity(args, 3, "sock-connect*");
    const host = try strArg(args[0], "host");
    const port_l = try num.toLong(args[1]);
    if (port_l < 0 or port_l > 65535) return err.throwf(.IllegalArgumentException, "port out of range:{d}", .{port_l});
    const ms = try msArg(args[2]);
    const list = std.net.getAddressList(gpa, host, @intCast(port_l)) catch
        return err.throwf(.UnknownHostException, "{s}", .{host});
    defer list.deinit();
    var order: [64]std.net.Address = undefined;
    var n: usize = 0;
    for (list.addrs) |a| if (a.any.family == posix.AF.INET and n < order.len) {
        order[n] = a;
        n += 1;
    };
    for (list.addrs) |a| if (a.any.family != posix.AF.INET and n < order.len) {
        order[n] = a;
        n += 1;
    };
    if (n == 0) return err.throwf(.UnknownHostException, "{s}", .{host});
    var refused = false;
    for (order[0..n]) |a| {
        const fd = posix.socket(a.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, posix.IPPROTO.TCP) catch continue;
        posix.connect(fd, &a.any, a.getOsSockLen()) catch |e| switch (e) {
            error.WouldBlock, error.ConnectionPending => {
                if (!(try waitFd(fd, posix.POLL.OUT, ms))) {
                    posix.close(fd);
                    return err.throwf(.SocketTimeoutException, "Connect timed out", .{});
                }
                posix.getsockoptError(fd) catch |e2| {
                    posix.close(fd);
                    if (e2 == error.ConnectionRefused) refused = true;
                    continue;
                };
            },
            error.ConnectionRefused => {
                posix.close(fd);
                refused = true;
                continue;
            },
            else => {
                posix.close(fd);
                continue;
            },
        };
        // Blocking from here: reads and writes wait, with timeouts by poll.
        const fl = posix.fcntl(fd, posix.F.GETFL, 0) catch 0;
        _ = posix.fcntl(fd, posix.F.SETFL, fl & ~@as(usize, 1 << @bitOffsetOf(posix.O, "NONBLOCK"))) catch {};
        return num.makeLong(fd);
    }
    if (refused) return err.throwf(.ConnectException, "Connection refused", .{});
    return err.throwf(.ConnectException, "Network is unreachable", .{});
}

/// (sock-read* fd max timeout-ms) -> up to max bytes as a byte[], nil at
/// end of stream; SocketTimeoutException when nothing came in time.
fn sockRead(args: []Value) E!Value {
    try arity(args, 3, "sock-read*");
    const fd = try fdArg(args[0]);
    const max: usize = @intCast(@max(1, @min(try num.toLong(args[1]), 1 << 20)));
    const ms = try msArg(args[2]);
    if (ms > 0 and !(try waitFd(fd, posix.POLL.IN, ms))) return err.throwf(.SocketTimeoutException, "Read timed out", .{});
    var buf: [1 << 16]u8 = undefined;
    const got = posix.read(fd, buf[0..@min(max, buf.len)]) catch |e| switch (e) {
        error.ConnectionResetByPeer => return err.throwf(.SocketException, "Connection reset", .{}),
        else => return err.throwf(.SocketException, "{s}", .{@errorName(e)}),
    };
    if (got == 0) return .nil;
    return lib_str.byteArray(buf[0..got]);
}

/// (sock-write* fd bytes) -> nil once all are written.
fn sockWrite(args: []Value) E!Value {
    try arity(args, 2, "sock-write*");
    const fd = try fdArg(args[0]);
    const bytes = try lib_str.bytesArg(args[1]);
    var off: usize = 0;
    var tries: u32 = 0;
    while (off < bytes.len and tries < 1 << 20) : (tries += 1) {
        off += posix.write(fd, bytes[off..]) catch |e| switch (e) {
            error.BrokenPipe => return err.throwf(.SocketException, "Broken pipe", .{}),
            error.ConnectionResetByPeer => return err.throwf(.SocketException, "Connection reset", .{}),
            else => return err.throwf(.SocketException, "{s}", .{@errorName(e)}),
        };
    }
    return .nil;
}

fn sockClose(args: []Value) E!Value {
    try arity(args, 1, "sock-close*");
    posix.close(try fdArg(args[0]));
    return .nil;
}

/// (sock-connect-unix* path) -> a descriptor connected to the Unix domain
/// socket at path, blocking; SocketException when nothing listens there.
fn sockConnectUnix(args: []Value) E!Value {
    try arity(args, 1, "sock-connect-unix*");
    const path = try strArg(args[0], "path");
    const addr = std.net.Address.initUnix(path) catch return err.throwf(.SocketException, "Unix domain path too long", .{});
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch
        return err.throwf(.SocketException, "socket failed", .{});
    errdefer posix.close(fd);
    posix.connect(fd, &addr.any, addr.getOsSockLen()) catch |e| return err.throwf(.SocketException, "{s}", .{switch (e) {
        error.FileNotFound => "No such file or directory",
        error.ConnectionRefused => "Connection refused",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        else => @errorName(e),
    }});
    return num.makeLong(fd);
}

/// (sock-listen* host port backlog) -> a listening descriptor, with
/// SO_REUSEADDR as Java's ServerSocket sets it.
fn sockListen(args: []Value) E!Value {
    try arity(args, 3, "sock-listen*");
    const host = try strArg(args[0], "host");
    const port_l = try num.toLong(args[1]);
    if (port_l < 0 or port_l > 65535) return err.throwf(.IllegalArgumentException, "Port value out of range: {d}", .{port_l});
    const addr = std.net.Address.parseIp(host, @intCast(port_l)) catch return err.throwf(.SocketException, "Unresolved address", .{});
    const fd = posix.socket(addr.any.family, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, posix.IPPROTO.TCP) catch
        return err.throwf(.SocketException, "socket failed", .{});
    errdefer posix.close(fd);
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1))) catch {};
    posix.bind(fd, &addr.any, addr.getOsSockLen()) catch |e| switch (e) {
        error.AddressInUse => return err.throwf(.BindException, "Address already in use", .{}),
        else => return err.throwf(.SocketException, "{s}", .{@errorName(e)}),
    };
    const backlog: u31 = @intCast(@max(1, @min(try num.toLong(args[2]), 4096)));
    posix.listen(fd, backlog) catch return err.throwf(.SocketException, "listen failed", .{});
    return num.makeLong(fd);
}

/// (sock-port* fd local?) -> the local or remote port.
fn sockPort(args: []Value) E!Value {
    try arity(args, 2, "sock-port*");
    const fd = try fdArg(args[0]);
    var sa: posix.sockaddr.storage = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
    const p: *posix.sockaddr = @ptrCast(&sa);
    if (args[1].truthy()) {
        posix.getsockname(fd, p, &len) catch return num.makeLong(-1);
    } else {
        posix.getpeername(fd, p, &len) catch return num.makeLong(-1);
    }
    const a = std.net.Address.initPosix(@alignCast(p));
    return num.makeLong(a.getPort());
}

/// (sock-accept* fd timeout-ms) -> a connected descriptor, or nil when
/// none came in time (timeout 0 waits).
fn sockAccept(args: []Value) E!Value {
    try arity(args, 2, "sock-accept*");
    const fd = try fdArg(args[0]);
    const ms = try msArg(args[1]);
    if (ms > 0 and !(try waitFd(fd, posix.POLL.IN, ms))) return .nil;
    const c = posix.accept(fd, null, null, posix.SOCK.CLOEXEC) catch |e| switch (e) {
        error.WouldBlock => return .nil,
        else => return err.throwf(.SocketException, "{s}", .{@errorName(e)}),
    };
    return num.makeLong(c);
}

/// (sock-ready* fd read? timeout-ms) -> whether fd is ready, for Selector.
fn sockReady(args: []Value) E!Value {
    try arity(args, 3, "sock-ready*");
    const fd = try fdArg(args[0]);
    const ms: i32 = @intCast(@max(-1, @min(try num.toLong(args[2]), std.math.maxInt(i32))));
    return Value.bool_(try waitFd(fd, if (args[1].truthy()) posix.POLL.IN else posix.POLL.OUT, ms));
}

/// (tls-handshake* host port) -> true once a TLS handshake with host
/// verified its certificate: SSLSocket.startHandshake. The connection
/// goes to the client's pool, as HttpClient's would.
fn tlsHandshake(args: []Value) E!Value {
    try arity(args, 2, "tls-handshake*");
    const host = try strArg(args[0], "host");
    const port = try num.toLong(args[1]);
    if (port < 0 or port > 65535) return err.throwf(.IllegalArgumentException, "port out of range:{d}", .{port});
    var buf: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "https://{s}:{d}/", .{ host, port }) catch return err.throwf(.IllegalArgumentException, "host too long", .{});
    const uri = std.Uri.parse(url) catch return err.throwf(.IllegalArgumentException, "invalid host: {s}", .{host});
    const c = try theClient();
    const conn = try connect(c, uri, host);
    c.connection_pool.release(conn);
    return .true;
}

pub const entries = [_]Entry{
    .{ .name = "tls-handshake*", .f = tlsHandshake, .internal = true },
    .{ .name = "sock-connect*", .f = sockConnect, .internal = true },
    .{ .name = "sock-read*", .f = sockRead, .internal = true },
    .{ .name = "sock-write*", .f = sockWrite, .internal = true },
    .{ .name = "sock-close*", .f = sockClose, .internal = true },
    .{ .name = "sock-listen*", .f = sockListen, .internal = true },
    .{ .name = "sock-connect-unix*", .f = sockConnectUnix, .internal = true },
    .{ .name = "sock-port*", .f = sockPort, .internal = true },
    .{ .name = "sock-accept*", .f = sockAccept, .internal = true },
    .{ .name = "sock-ready*", .f = sockReady, .internal = true },
    .{ .name = "http-send*", .f = httpSend, .internal = true },
    .{ .name = "net-resolve*", .f = resolve, .internal = true },
    .{ .name = "net-hostname*", .f = hostname, .internal = true },
};
